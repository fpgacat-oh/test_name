`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  at24c02_ctrl.sv  --  AT24C02 读写事务控制器 (可综合)
//
//  把 i2c_master 的"字节级"接口封装成"一次完整事务"的用户接口:
//
//    start 一拍 + op/word_addr/len  ------------->  busy 抬高
//        写: 每个字节用 wr_ready/wr_valid 握手  ->  done 一拍
//        读: 每个字节在 rd_data 上给出, 配 rd_valid 一拍脉冲
//
//  ---------------------------------------------------------------------------
//  写事务 (op=0) 的完整波形
//  ---------------------------------------------------------------------------
//      S | 1010A2A1A0+W | A | 字地址 | A | D0 | A | D1 | A | ... | P
//      然后做 ACK 轮询: 反复 S|addr+W|(A or N)|P, 收到 A 才算写周期结束
//      (真实器件 tWR 最大 5ms, 期间对一切命令回 NACK)
//
//  读事务 (op=1) 的完整波形 (随机读 + 顺序读)
//  ---------------------------------------------------------------------------
//      S | addr+W | A | 字地址 | A | Sr | addr+R | A | D0 | A | D1 | N | P
//      最后一个字节主机发 NACK 并 STOP, 否则从机会一直吐数据
//
//  出错处理: 地址/数据 NACK 或轮询超时 -> err 抬高, 并且一定发 STOP 收尾,
//            不会把 SCL 永久按在低电平。
//=============================================================================
module at24c02_ctrl #(
    parameter integer     CLK_HZ        = 100_000_000,
    parameter integer     SCL_HZ        = 100_000    ,
    parameter logic [6:0] DEV_ADDR      = 7'h50      , // 1010_A2A1A0
    parameter integer     STRETCH_TO_NS = 2_000_000  , // SCL 拉伸超时
    parameter integer     POLL_DELAY_NS = 100_000    , // ACK 轮询间隔
    parameter integer     POLL_MAX      = 200          // 轮询次数上限
    )
    (
    input  wire        logic        clk      ,
    input  wire        logic        rst_n    ,

    // ---------------- 用户命令接口 ----------------
    input  wire        logic        start    , // 单拍脉冲
    input  wire        logic        op       , // 0 = 写, 1 = 读
    input  wire        logic [7:0]  word_addr, // 起始字地址
    input  wire        logic [8:0]  len      , // 字节数 (>= 1)

    // ---------------- 写数据流 ----------------
    input  wire        logic [7:0]  wr_data  ,
    input  wire        logic        wr_valid ,
    output logic       wr_ready              ,

    // ---------------- 读结果 ----------------
    output logic [7:0] rd_data               ,
    output logic       rd_valid              , // 每读到一个字节给一拍脉冲

    // ---------------- 状态 ----------------
    output logic       busy                  ,
    output logic       done                  , // 事务结束 (含轮询成功) 一拍
    output logic       err                   , // 事务失败

    // ---------------- I2C 总线 ----------------
    inout  wire        logic        scl      ,
    inout  wire        logic        sda
    );

    localparam logic [7:0] DEV_W    = {DEV_ADDR, 1'b0}                             ; // 写
    localparam logic [7:0] DEV_R    = {DEV_ADDR, 1'b1}                             ; // 读

    localparam integer POLL_DIV_RAW = (CLK_HZ / 1_000_000) * (POLL_DELAY_NS / 1000);
    localparam integer POLL_DIV     = (POLL_DIV_RAW < 4) ? 4 : POLL_DIV_RAW        ;
    localparam integer POLL_DW      = $clog2(POLL_DIV + 1)                         ;
    localparam integer POLL_CW      = $clog2(POLL_MAX + 2)                         ;

    // =========================================================================
    //  I2C 主机
    // =========================================================================
    logic       m_req, m_start, m_stop, m_stop_only, m_rd, m_ack_out;
    logic [7:0] m_din, m_dout                                       ;
    logic       m_ack_rx, m_busy, m_done, m_err                     ;

    i2c_master #(
        .CLK_HZ        (CLK_HZ       ),
        .SCL_HZ        (SCL_HZ       ),
        .STRETCH_TO_NS (STRETCH_TO_NS)
        )
        u_m(
            .clk       (clk        ),
            .rst_n     (rst_n      ),
            .req       (m_req      ),
            .gen_start (m_start    ),
            .gen_stop  (m_stop     ),
            .stop_only (m_stop_only),
            .rd        (m_rd       ),
            .ack_out   (m_ack_out  ),
            .din       (m_din      ),
            .dout      (m_dout     ),
            .ack_rx    (m_ack_rx   ),
            .busy      (m_busy     ),
            .done      (m_done     ),
            .err       (m_err      ),
            .scl       (scl        ),
            .sda       (sda        )
            );

    // =========================================================================
    //  事务状态机
    // =========================================================================
    typedef enum logic [3:0] {
        C_IDLE   = 4'd0,
        C_ADDRW  = 4'd1,   // S + 器件地址+W
        C_WORD   = 4'd2,   // 字地址
        C_WDATA  = 4'd3,   // 写数据 (可多个, 页内回绕)
        C_RSTART = 4'd4,   // 重复 START + 器件地址+R
        C_RDATA  = 4'd5,   // 读数据 (可多个)
        C_POLL   = 4'd6,   // ACK 轮询 (写周期探测)
        C_POLLW  = 4'd7,   // 轮询间隔
        C_ABORT  = 4'd8,   // 只发 STOP 收尾
        C_DONE   = 4'd9
    } cstate_t;

    cstate_t  st;
    logic               issued  ; // 本次 req 已发出, 等 done
    logic               op_r    ;
    logic         [7:0] addr_r  ;
    logic         [8:0] n_left  ;
    logic [POLL_DW-1:0] poll_dly;
    logic [POLL_CW-1:0] poll_cnt;

    assign busy     = (st != C_IDLE);
    assign wr_ready = (st == C_WDATA) && !issued && !m_busy;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st          <= C_IDLE;
            issued      <= 1'b0;
            op_r        <= 1'b0;
            addr_r      <= 8'h00;
            n_left      <= 9'd0;
            poll_dly    <= '0;
            poll_cnt    <= '0;
            rd_data     <= 8'h00;
            rd_valid    <= 1'b0;
            done        <= 1'b0;
            err         <= 1'b0;
            m_req       <= 1'b0;
            m_start     <= 1'b0;
            m_stop      <= 1'b0;
            m_stop_only <= 1'b0;
            m_rd        <= 1'b0;
            m_ack_out   <= 1'b1;
            m_din       <= 8'h00;
        end else begin
            // 默认: 撤掉 req 与脉冲
            m_req       <= 1'b0;
            m_start     <= 1'b0;
            m_stop      <= 1'b0;
            m_stop_only <= 1'b0;
            rd_valid    <= 1'b0;
            done        <= 1'b0;

            case (st)
            // ---------------------------------------------------------
            //  空闲: 等命令
            // ---------------------------------------------------------
                C_IDLE: begin
                    err    <= 1'b0;
                    issued <= 1'b0;
                    if (start) begin
                        op_r     <= op;
                        addr_r   <= word_addr;
                        n_left   <= len;
                        poll_cnt <= '0;
                        st       <= C_ADDRW;
                    end
                end

            // ---------------------------------------------------------
            //  S + 器件地址 + W
            // ---------------------------------------------------------
                C_ADDRW: begin
                    if (!issued) begin
                        if (!m_busy) begin
                            m_req   <= 1'b1;
                            m_rd    <= 1'b0;
                            m_start <= 1'b1;
                            m_stop  <= 1'b0;
                            m_din   <= DEV_W;
                            issued  <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued <= 1'b0;
                        if (m_ack_rx) begin
                            err <= 1'b1;    // 器件未应答
                            st  <= C_ABORT;
                        end else begin
                            st <= C_WORD;
                        end
                    end
                end

            // ---------------------------------------------------------
            //  字地址
            // ---------------------------------------------------------
                C_WORD: begin
                    if (!issued) begin
                        if (!m_busy) begin
                            m_req   <= 1'b1;
                            m_rd    <= 1'b0;
                            m_start <= 1'b0;
                            m_stop  <= 1'b0;
                            m_din   <= addr_r;
                            issued  <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued <= 1'b0;
                        if (m_ack_rx) begin
                            err <= 1'b1;
                            st  <= C_ABORT;
                        end else begin
                            st <= op_r ? C_RSTART : C_WDATA;
                        end
                    end
                end

            // ---------------------------------------------------------
            //  写数据 (n_left 个字节; 最后一个字节带 STOP)
            // ---------------------------------------------------------
                C_WDATA: begin
                    if (!issued) begin
                        if (wr_ready && wr_valid) begin
                            m_req   <= 1'b1;
                            m_rd    <= 1'b0;
                            m_start <= 1'b0;
                            m_stop  <= (n_left == 9'd1);
                            m_din   <= wr_data;
                            issued  <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued <= 1'b0;
                        if (m_ack_rx) begin
                            err <= 1'b1;
                            st  <= C_ABORT;
                        end else if (n_left == 9'd1) begin
                            st <= C_POLL; // 全部写完 -> 等 tWR 结束
                        end else begin
                            n_left <= n_left - 9'd1;
                        end
                    end
                end

            // ---------------------------------------------------------
            //  重复 START + 器件地址 + R
            // ---------------------------------------------------------
                C_RSTART: begin
                    if (!issued) begin
                        if (!m_busy) begin
                            m_req   <= 1'b1;
                            m_rd    <= 1'b0;
                            m_start <= 1'b1;
                            m_stop  <= 1'b0;
                            m_din   <= DEV_R;
                            issued  <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued <= 1'b0;
                        if (m_ack_rx) begin
                            err <= 1'b1;
                            st  <= C_ABORT;
                        end else begin
                            st <= C_RDATA;
                        end
                    end
                end

            // ---------------------------------------------------------
            //  读数据 (最后一个字节: NACK + STOP)
            // ---------------------------------------------------------
                C_RDATA: begin
                    if (!issued) begin
                        if (!m_busy) begin
                            m_req     <= 1'b1;
                            m_rd      <= 1'b1;
                            m_start   <= 1'b0;
                            m_stop    <= (n_left == 9'd1);
                            m_ack_out <= (n_left == 9'd1); // 1 = NACK
                            issued    <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued   <= 1'b0;
                        rd_data  <= m_dout;
                        rd_valid <= 1'b1;
                        if (n_left == 9'd1) st     <= C_DONE;
                        else                n_left <= n_left - 9'd1;
                    end
                end

            // ---------------------------------------------------------
            //  ACK 轮询: S + 器件地址 + W + STOP, 看是否被应答
            // ---------------------------------------------------------
                C_POLL: begin
                    if (!issued) begin
                        if (!m_busy) begin
                            m_req   <= 1'b1;
                            m_rd    <= 1'b0;
                            m_start <= 1'b1;
                            m_stop  <= 1'b1;
                            m_din   <= DEV_W;
                            issued  <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued <= 1'b0;
                        if (!m_ack_rx) begin
                            st <= C_DONE; // 从机已就绪
                        end else if (poll_cnt >= POLL_CW'(POLL_MAX)) begin
                            err <= 1'b1;   // 轮询超时
                            st  <= C_DONE;
                        end else begin
                            poll_cnt <= poll_cnt + 1'b1;
                            poll_dly <= POLL_DW'(POLL_DIV);
                            st       <= C_POLLW;
                        end
                    end
                end

                C_POLLW: begin
                    if (poll_dly == '0) st       <= C_POLL;
                    else                poll_dly <= poll_dly - 1'b1;
                end

            // ---------------------------------------------------------
            //  异常收尾: 一定发 STOP, 否则 SCL 会被永久按住
            // ---------------------------------------------------------
                C_ABORT: begin
                    if (!issued) begin
                        if (!m_busy) begin
                            m_req       <= 1'b1;
                            m_stop_only <= 1'b1;
                            issued      <= 1'b1;
                        end
                    end else if (m_done) begin
                        issued <= 1'b0;
                        st     <= C_DONE;
                    end
                end

            // ---------------------------------------------------------
                C_DONE: begin
                    done <= 1'b1;
                    st   <= C_IDLE;
                end

                default: st <= C_IDLE;
            endcase

            // 主机的拉伸超时也要能出来
            if (m_err && (st != C_IDLE)) begin
                err <= 1'b1;
                st  <= C_ABORT;
            end
        end
    end

endmodule

`default_nettype wire
