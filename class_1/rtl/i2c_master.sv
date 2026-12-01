`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  i2c_master.sv  --  可综合 I2C 主机 (字节级)
//
//  特性:
//    * 开漏三态输出 (scl/sda 都是 inout, 只能拉低或释放), 需外部上拉电阻
//    * 完整的 START / 重复 START / STOP 条件产生
//    * 写字节 (主机发 8 bit, 收从机 ACK) / 读字节 (收 8 bit, 主机发 ACK 或 NACK)
//    * SCL 高电平相位回读 SCL, 支持从机时钟拉伸 (Clock Stretching), 带超时
//    * SCL 频率参数化; clk 频率参数化
//    * 异步输入打 2 拍同步器
//
//  ---------------------------------------------------------------------------
//  相位划分 (每个 bit 单元 = 4 个相位, 每相位 DIV_SHORT 个 clk)
//  ---------------------------------------------------------------------------
//      ph0  ph1 | ph2  ph3
//      SCL 低    | SCL 高          <- 低 2 相位 / 高 2 相位, 50% 占空比
//      SDA 变化  | 采样点在 ph2 末 <- 高电平正中间采样, 避开两侧边沿
//
//  START / STOP 用 DIV_LONG = 2*DIV_SHORT, 4 个相位, 保证:
//      t_HD;STA = 2 * DIV_LONG = 1 个完整 SCL 周期 (100kHz 时 10us >= 4.0us)
//      t_SU;STA = 1 * DIV_LONG (100kHz 时  5us >= 4.7us 附近, 已满足 Fast/Std)
//      t_SU;STO = 1 * DIV_LONG (100kHz 时  5us >= 4.0us)
//
//  ---------------------------------------------------------------------------
//  命令接口 (在 req 上升沿一次性锁存所有控制位)
//  ---------------------------------------------------------------------------
//    req       : 单拍脉冲, 启动一次字节级操作
//    gen_start : 本次操作前先发 START (或重复 START)
//    gen_stop  : 本次操作后发 STOP
//    rd        : 0 = 写字节 (发 din, 收 ACK)   1 = 读字节 (收数据, 发 ack_out)
//    ack_out   : rd=1 时主机要发的应答位  0=ACK(拉低) 1=NACK(释放)
//    din       : 写字节的数据
//
//    dout      : rd=1 时读回的字节
//    ack_rx    : rd=0 时收到的应答  0=ACK 1=NACK
//    busy/done : 操作进行中 / 操作完成 (单拍)
//    err       : 时钟拉伸超时 (从机把 SCL 永久拉死)
//
//  ---------------------------------------------------------------------------
//  典型事务 (以 AT24C02 随机读为例, 上层 at24c02_ctrl 就是这么调的)
//  ---------------------------------------------------------------------------
//    req{gen_start=1,rd=0,din=0xA0}  // START + 器件地址+W
//    req{rd=0,din=0x55}              // 字地址
//    req{gen_start=1,rd=0,din=0xA1}  // 重复 START + 器件地址+R
//    req{rd=1,ack_out=0}             // 读 1 字节, 回 ACK
//    req{rd=1,ack_out=1,gen_stop=1}  // 再读 1 字节, 回 NACK, 然后 STOP
//=============================================================================
module i2c_master #(
    // ---------------- 时钟 / 速率 ----------------
    parameter integer CLK_HZ        = 100_000_000, // clk 频率
    parameter integer SCL_HZ        = 100_000    , // 目标 SCL 频率 (<=400k 常规)
    parameter integer DIV_MIN       = 4          , // 每相位最少 clk 数 (下限保护)
    // ---------------- 时钟拉伸超时 ----------------
    parameter integer STRETCH_TO_NS = 2_000_000    // 2ms 还拉不回来就报 err
    )
    (
    input  wire        logic        clk      ,
    input  wire        logic        rst_n    , // 低有效异步复位

    // ---------------- 命令接口 ----------------
    input  wire        logic        req      ,
    input  wire        logic        gen_start,
    input  wire        logic        gen_stop ,
    input  wire        logic        stop_only, // 只发 STOP (出错/放弃时的收尾)
    input  wire        logic        rd       ,
    input  wire        logic        ack_out  ,
    input  wire        logic [7:0]  din      ,

    // ---------------- 状态回读 ----------------
    output logic [7:0] dout                  ,
    output logic       ack_rx                , // 0 = 收到 ACK, 1 = NACK
    output logic       busy                  ,
    output logic       done                  ,
    output logic       err                   ,

    // ---------------- I2C 总线 (开漏, 需外部上拉) ----------------
    inout  wire        logic        scl      ,
    inout  wire        logic        sda
    );

    // =========================================================================
    //  参数推导
    // =========================================================================
    // 每个相位 = 1/4 个 SCL 周期 -> 每相位 clk 数
    localparam integer DIV_RAW   = CLK_HZ / (SCL_HZ * 4)                        ;
    localparam integer DIV_SHORT = (DIV_RAW < DIV_MIN) ? DIV_MIN : DIV_RAW      ;
    localparam integer DIV_LONG  = DIV_SHORT * 2                                ; // START/STOP 用

    localparam integer CNT_W     = $clog2(DIV_LONG + 1)                         ; // 相位计数器位宽

    localparam integer TO_RAW    = (CLK_HZ / 1_000_000) * (STRETCH_TO_NS / 1000);
    localparam integer TO_MAX    = (TO_RAW < 16) ? 16 : TO_RAW                  ;
    localparam integer TO_W      = $clog2(TO_MAX + 1)                           ;

    // =========================================================================
    //  输入同步 (异步总线 -> clk 域)
    // =========================================================================
    logic scl_s0, scl_s1, sda_s0, sda_s1;
    logic scl_i,  sda_i                 ;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scl_s0  <= 1'b1;  scl_s1 <= 1'b1;
            sda_s0  <= 1'b1;  sda_s1 <= 1'b1;
        end else begin
            scl_s0  <= scl;   scl_s1 <= scl_s0;
            sda_s0  <= sda;   sda_s1 <= sda_s0;
        end
    end
    assign scl_i = scl_s1;
    assign sda_i = sda_s1;

    // =========================================================================
    //  字节级状态机
    // =========================================================================
    typedef enum logic [2:0] {
        S_IDLE  = 3'd0,
        S_START = 3'd1,   // 产生 START / 重复 START
        S_SEND  = 3'd2,   // 发 8 bit + 读 ACK
        S_RECV  = 3'd3,   // 收 8 bit + 发 ACK/NACK
        S_STOP  = 3'd4    // 产生 STOP
    } state_t;

    state_t               state;
    logic       [1:0] ph                  ; // 相位 0..3
    logic [CNT_W-1:0] cnt                 ; // 相位内 clk 计数
    logic  [TO_W-1:0] to_cnt              ; // 拉伸超时计数
    logic       [3:0] bit_cnt             ; // 0..7 数据位, 8 = 应答位
    logic       [7:0] shreg               ;
    logic             op_rd               ;
    logic             ack_send            ;
    logic             stop_lat            ;
    logic             in_xfer             ; // 事务中 (已发 START 未发 STOP)

    // =========================================================================
    //  组合: 本相位 SCL/SDA 该不该拉低
    // =========================================================================
    logic             scl_low_c, sda_low_c;

    always_comb begin
        scl_low_c = 1'b0;
        sda_low_c = 1'b0;
        case (state)
        // ---- 空闲: 事务未结束时把 SCL 按住在低电平 ----
            S_IDLE: begin
                scl_low_c = in_xfer;
                sda_low_c = 1'b0;
            end
        // ---- START: ph0 SCL 低(给 SDA 释放时间) -> ph1 SCL 高
        //             -> ph2 SDA 拉低 (START 发生) -> ph3 保持 ----
            S_START: begin
                scl_low_c = (ph == 2'd0);
                sda_low_c = (ph >= 2'd2);
            end
        // ---- 发数据: ph0/ph1 SCL 低, ph2/ph3 SCL 高 ----
            S_SEND: begin
                scl_low_c = (ph < 2'd2);
                // 第 9 位 (bit_cnt=8) 是应答位: 主机必须释放 SDA 让从机驱动
                sda_low_c = (bit_cnt == 4'd8) ? 1'b0 : ~shreg[7];
            end
        // ---- 收数据: 数据位释放 SDA, 应答位由主机驱动 ----
            S_RECV: begin
                scl_low_c = (ph < 2'd2);
                sda_low_c = (bit_cnt == 4'd8) ? ~ack_send : 1'b0;
            end
        // ---- STOP: ph0 SCL 低且 SDA 拉低 -> ph1 SCL 高
        //            -> ph2 释放 SDA (STOP 发生) -> ph3 总线空闲 ----
            S_STOP: begin
                scl_low_c = (ph == 2'd0);
                sda_low_c = (ph < 2'd2);
            end
            default: ;
        endcase
    end

    // 开漏输出: 只可能是 0 或 高阻
    assign scl = scl_low_c ? 1'b0 : 1'bz;
    assign sda = sda_low_c ? 1'b0 : 1'bz;

    // =========================================================================
    //  相位计时
    // =========================================================================
    wire             is_slow = (state == S_START) || (state == S_STOP)       ;
    wire [CNT_W-1:0] div_tgt = is_slow ? CNT_W'(DIV_LONG) : CNT_W'(DIV_SHORT);

    // 时钟拉伸: 我们已释放 SCL 但线仍为低 -> 从机在按住总线
    wire             stretch = busy && (scl_low_c == 1'b0) && (scl_i == 1'b0);

    wire             tick    = busy && !stretch && (cnt == div_tgt - 1'b1)   ;

    // =========================================================================
    //  主状态机
    // =========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= S_IDLE;
            ph       <= 2'd0;
            cnt      <= '0;
            to_cnt   <= '0;
            bit_cnt  <= 4'd0;
            shreg    <= 8'h00;
            dout     <= 8'h00;
            op_rd    <= 1'b0;
            ack_send <= 1'b1;
            ack_rx   <= 1'b1;
            stop_lat <= 1'b0;
            in_xfer  <= 1'b0;
            busy     <= 1'b0;
            done     <= 1'b0;
            err      <= 1'b0;
        end else begin
            done    <= 1'b0;

            if (!busy) begin
                // ---------------------------------------------------------
                //  空闲: 等命令
                // ---------------------------------------------------------
                ph     <= 2'd0;
                cnt    <= '0;
                to_cnt <= '0;

                if (req) begin
                    busy     <= 1'b1;
                    err      <= 1'b0;
                    ack_rx   <= 1'b1;
                    shreg    <= din;
                    dout     <= 8'h00;
                    bit_cnt  <= 4'd0;
                    op_rd    <= rd;
                    ack_send <= ack_out;
                    stop_lat <= gen_stop;
                    if (gen_start) in_xfer <= 1'b1;
                    state <= stop_only ? S_STOP :
                             (gen_start ? S_START : (rd ? S_RECV : S_SEND));
                end
            end else begin
                // ---------------------------------------------------------
                //  相位推进 (被拉伸时冻结, 同时累加超时计数)
                // ---------------------------------------------------------
                if (stretch) begin
                    if (to_cnt == TO_W'(TO_MAX)) begin
                        busy    <= 1'b0;
                        err     <= 1'b1;
                        in_xfer <= 1'b0;
                        state   <= S_IDLE;
                    end else begin
                        to_cnt  <= to_cnt + 1'b1;
                    end
                end else if (cnt == div_tgt - 1'b1) begin
                    cnt    <= '0;
                    ph     <= ph + 2'd1; // 0->1->2->3->0 自动回绕
                    to_cnt <= '0;
                end else begin
                    cnt     <= cnt + 1'b1;
                end

                // ---------------------------------------------------------
                //  每相位结束时的状态推进
                // ---------------------------------------------------------
                if (tick) begin
                    case (state)
                    // ---------------- START 完成 ----------------
                        S_START: begin
                            if (ph == 2'd3) begin
                                bit_cnt <= 4'd0;
                                state   <= op_rd ? S_RECV : S_SEND;
                            end
                        end

                    // ---------------- 发 1 字节 + 读 ACK ----------------
                        S_SEND: begin
                            // 应答位在 SCL 高电平正中间采样
                            if (ph == 2'd2 && bit_cnt == 4'd8) begin
                                ack_rx <= sda_i;
                            end
                            if (ph == 2'd3) begin
                                shreg <= {shreg[6:0], 1'b0};
                                if (bit_cnt == 4'd8) begin
                                    if (stop_lat) begin
                                        state <= S_STOP;
                                    end else begin
                                        busy  <= 1'b0;
                                        done  <= 1'b1;
                                        state <= S_IDLE;
                                    end
                                end else begin
                                    bit_cnt <= bit_cnt + 1'b1;
                                end
                            end
                        end

                    // ---------------- 收 1 字节 + 发 ACK/NACK ----------------
                        S_RECV: begin
                            // 数据位在 SCL 高电平正中间采样
                            if (ph == 2'd2 && bit_cnt != 4'd8) begin
                                shreg <= {shreg[6:0], sda_i};
                            end
                            if (ph == 2'd3) begin
                                if (bit_cnt == 4'd8) begin
                                    dout <= shreg;
                                    if (stop_lat) begin
                                        state <= S_STOP;
                                    end else begin
                                        busy  <= 1'b0;
                                        done  <= 1'b1;
                                        state <= S_IDLE;
                                    end
                                end else begin
                                    bit_cnt <= bit_cnt + 1'b1;
                                end
                            end
                        end

                    // ---------------- STOP 完成 ----------------
                        S_STOP: begin
                            if (ph == 2'd3) begin
                                state   <= S_IDLE;
                                busy    <= 1'b0;
                                done    <= 1'b1;
                                in_xfer <= 1'b0;
                            end
                        end

                        default: ;
                    endcase
                end
            end
        end
    end

endmodule

`default_nettype wire
