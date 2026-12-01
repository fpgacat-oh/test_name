`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  at24c02_model.sv  --  可综合 AT24C02 (2Kbit I2C EEPROM) 芯片模型
//
//  真实器件行为 (对照 Microchip AT24C02C 数据手册):
//    * 容量 256 x 8 bit, 分 32 页, 每页 8 字节
//    * 器件地址 = 7'b1010_A2A1A0, 参数 DEV_ADDR 给 (缺省 7'h50 -> 0xA0 写 / 0xA1 读)
//    * 支持: 字节写 / 页写(最多 8 字节) / 当前地址读 / 随机读 / 顺序读
//    * 写操作的地址在页内回绕 (第 9 个字节回到页首, 覆盖前面的)
//    * 读操作的地址指针全 8 位回绕 (0xFF -> 0x00)
//    * 收到 STOP 才真正写入存储体, 之后进入 tWR 写周期; 期间对所有命令回 NACK
//    * 从机不驱动 SCL (AT24C02 不做时钟拉伸, 用 ACK 轮询代替), 故 SCL 是纯输入
//
//  可综合性说明:
//    * 存储体 mem 被综合为 1 写口 / 1 读口 的 RAM (FPGA 上落成分布式 RAM)
//    * 页写缓冲 wr_buf = PAGE_BYTES 个寄存器 + 1 个有效位图, 回写时逐字节搬入
//    * 初始内容由 initial 块写入 (RAM 初始化, Vivado / Yosys 都支持)
//    * 无 #delay / 无 force / 无不可综合构造
//
//  ---------------------------------------------------------------------------
//  位推进约定 (全部同步于 clk, 不把 SCL 当时钟用)
//  ---------------------------------------------------------------------------
//    bit_idx 在 SCL 上升沿自增; 设低电平期的索引为 k, 则紧随其后的上升沿是第 k 个
//      fall#0 rise#0 fall#1 rise#1 ... fall#8 rise#8 fall#9(= 下一字节的 fall#0)
//      rise#k  (k=0..7)  采样第 (7-k) 位
//      rise#7            一个字节收完            -> rx_done
//      fall#8            进入应答位低电平期      -> 从机驱动 ACK / NACK
//      rise#8            采样主机应答            -> 决定顺序读是否继续
//      fall#9            下一字节开始            -> 发送方向在此装载数据并换位
//    SDA 只在 SCL 下降沿改变, 否则会在 SCL 高电平期误产生 START / STOP 条件。
//=============================================================================
module at24c02_model #(
    parameter integer     CLK_HZ     = 100_000_000, // 模型自身工作时钟
    parameter logic [6:0] DEV_ADDR   = 7'h50      , // 1010_A2A1A0
    parameter integer     PAGE_BYTES = 8          , // 页大小 (AT24C02 = 8)
    parameter integer     TWR_NS     = 5_000_000  , // 写周期 tWR (最大 5ms)
    parameter integer     INIT_MODE  = 0            // 0: mem[i]=i  1: 全0  2: 全FF
    )
    (
    input  wire        logic        clk     ,
    input  wire        logic        rst_n   ,

    // ---------------- I2C 总线 ----------------
    input  wire        logic        scl     , // 纯输入: 本器件不驱动 SCL
    inout  wire        logic        sda     ,

    // ---------------- 观测端口 (仅供 TB / ILA, 不参与协议) ----------------
    input  wire        logic [7:0]  dbg_addr,
    output logic [7:0] dbg_data             ,
    output logic       wr_busy              , // 1 = 处于写周期 tWR 内
    output logic       addr_ack               // 最近一次地址字节是否被应答
    );

    // =========================================================================
    //  参数推导
    // =========================================================================
    localparam integer PAGE_W  = $clog2(PAGE_BYTES)                    ;

    localparam integer TWR_RAW = (CLK_HZ / 1_000_000) * (TWR_NS / 1000);
    localparam integer TWR_CYC = (TWR_RAW < 16) ? 16 : TWR_RAW         ;
    localparam integer TWR_W   = $clog2(TWR_CYC + 1)                   ;

    // =========================================================================
    //  存储体
    // =========================================================================
    logic   [7:0] mem [0:255];

    integer       ii         ;
    initial begin
        for (ii = 0; ii < 256; ii = ii + 1) begin
            case (INIT_MODE)
                1      : mem[ii] = 8'h00;
                2      : mem[ii] = 8'hFF;
                default: mem[ii] = ii[7:0];
            endcase
        end
    end

    assign dbg_data = mem[dbg_addr];

    // =========================================================================
    //  所有内部寄存器 (集中声明, 避免跨 always 块重复驱动)
    // =========================================================================
    typedef enum logic [2:0] {
        S_IDLE    = 3'd0,   // 等 START
        S_ADDR    = 3'd1,   // 收器件地址 + R/W
        S_WORD    = 3'd2,   // 收字地址
        S_DATA_RX = 3'd3,   // 收数据字节 (写操作)
        S_DATA_TX = 3'd4    // 发数据字节 (读操作)
    } state_t;

    state_t state;

    logic            [3:0] bit_idx                       ; // 低位电平期索引 0..8
    logic            [7:0] shreg                         ; // 接收移位寄存器
    logic            [7:0] tx_shreg                      ; // 发送移位寄存器
    logic                  sda_low_r                     ; // SDA 驱动 (1 = 拉低), 只在 SCL 下降沿更新
    logic                  ack_level                     ; // 应答位上要驱动的电平 (1 = 拉低 = ACK)
    logic                  addr_ack_r                    ;
    logic            [7:0] ptr                           ; // 内部地址指针

    // ---- 页写缓冲 ----
    logic            [7:0] wr_buf        [0:PAGE_BYTES-1];
    logic [PAGE_BYTES-1:0] wr_mask                       ;
    logic            [7:0] wr_base                       ;
    logic     [PAGE_W-1:0] wr_idx                        ;

    // ---- 写回 + tWR ----
    logic                  wb_run                        ;
    logic       [PAGE_W:0] wb_cnt                        ;
    logic                  wr_busy_r                     ;
    logic      [TWR_W-1:0] wr_cnt                        ;

    logic                  rx_done                       ; // 8 位收完的脉冲
    logic                  ack_rx_done                   ; // 应答位采完的脉冲

    // =========================================================================
    //  输入同步 + 边沿检测
    // =========================================================================
    logic                  scl_s0, scl_s1, sda_s0, sda_s1;
    logic                  scl_i,  sda_i, scl_d, sda_d   ;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scl_s0 <= 1'b1;  scl_s1 <= 1'b1;  scl_d <= 1'b1;
            sda_s0 <= 1'b1;  sda_s1 <= 1'b1;  sda_d <= 1'b1;
        end else begin
            scl_s0 <= scl;   scl_s1 <= scl_s0;  scl_d <= scl_s1;
            sda_s0 <= sda;   sda_s1 <= sda_s0;  sda_d <= sda_s1;
        end
    end
    assign scl_i = scl_s1;
    assign sda_i = sda_s1;

    wire scl_rise   = scl_i & ~scl_d          ;
    wire scl_fall   = ~scl_i &  scl_d         ;
    wire sda_rise   = sda_i & ~sda_d          ;
    wire sda_fall   = ~sda_i &  sda_d         ;

    // I2C 起始 / 停止条件: SCL 高电平期间 SDA 跳变
    wire cond_start = scl_i & sda_fall        ;
    wire cond_stop  = scl_i & sda_rise        ;

    wire addr_match = (shreg[7:1] == DEV_ADDR);
    wire rw_bit     = shreg[0]                ;

    // =========================================================================
    //  事件脉冲: 都比对应的 SCL 沿晚一拍, 这样时序组合逻辑读到的是稳定值
    //    rx_done     : 8 位数据收完 (此刻 shreg 已含完整字节)
    //    ack_rx_done : 应答位采样完
    // =========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_done     <= 1'b0;
            ack_rx_done <= 1'b0;
        end else begin
            rx_done     <= scl_rise & (bit_idx == 4'd7);
            ack_rx_done <= scl_rise & (bit_idx == 4'd8);
        end
    end

    // =========================================================================
    //  位索引: 每个 SCL 上升沿 +1, 到 8 后回 0
    // =========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bit_idx <= 4'd0;
        end else if (cond_start) begin
            bit_idx <= 4'd0;
        end else if (scl_rise) begin
            bit_idx <= (bit_idx == 4'd8) ? 4'd0 : (bit_idx + 4'd1);
        end
    end

    // =========================================================================
    //  接收移位寄存器 (只在接收方向)
    // =========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            shreg <= 8'h00;
        end else if (scl_rise && (bit_idx <= 4'd7) && (state != S_DATA_TX)) begin
            shreg <= {shreg[6:0], sda_i};
        end
    end

    // =========================================================================
    //  字节级状态机 (唯一驱动 state / ptr / tx_shreg / sda_low_r / ack_level)
    // =========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_IDLE;
            ack_level  <= 1'b0;
            addr_ack_r <= 1'b0;
            ptr        <= 8'h00;
            tx_shreg   <= 8'h00;
            sda_low_r  <= 1'b0;
            wr_mask    <= '0;
            wr_idx     <= '0;
            wr_base    <= 8'h00;
        end else begin
            // -----------------------------------------------------------------
            //  (1) 起始条件: 回到"收地址"状态, 清页写事务
            // -----------------------------------------------------------------
            if (cond_start) begin
                state     <= S_ADDR;
                ack_level <= 1'b0;
                tx_shreg  <= 8'h00;
                sda_low_r <= 1'b0;
                wr_mask   <= '0;
                wr_idx    <= '0;
            end

            // -----------------------------------------------------------------
            //  (2) 8 位收完 (比 SCL 上升沿晚一拍, 此刻 shreg 已含完整字节)
            // -----------------------------------------------------------------
            if (rx_done) begin
                case (state)
                    S_ADDR: begin
                        addr_ack_r <= addr_match & ~wr_busy_r;
                        ack_level  <= addr_match & ~wr_busy_r;
                        if (addr_match & ~wr_busy_r) begin
                            state <= rw_bit ? S_DATA_TX : S_WORD;
                        end else begin
                            state <= S_IDLE;          // 不应答, 等 STOP
                        end
                    end
                    S_WORD: begin
                        ack_level <= 1'b1;
                        ptr       <= shreg;                        // 写模式先定位指针
                        wr_base   <= {shreg[7:PAGE_W], {PAGE_W{1'b0}}}; // 页对齐
                        wr_idx    <= shreg[PAGE_W-1:0];            // 页内起始偏移 = 字地址低 3 位
                        state     <= S_DATA_RX;
                    end
                    S_DATA_RX: begin
                        ack_level       <= 1'b1;
                        wr_buf[wr_idx]  <= shreg;                  // 存进页缓冲
                        wr_mask[wr_idx] <= 1'b1;
                        wr_idx          <= wr_idx + 1'b1;           // PAGE_W 位 -> 页内回绕
                        ptr             <= {wr_base[7:PAGE_W], (wr_idx + 1'b1)};
                        state           <= S_DATA_RX;               // 继续收
                    end
                    S_DATA_TX: begin
                        ack_level <= 1'b0;                         // 应答位由主机驱动
                    end
                    default: ;
                endcase
            end

            // -----------------------------------------------------------------
            //  (3) 应答位采样完 (rise#8): 读方向据此决定是否继续顺序读
            // -----------------------------------------------------------------
            if (ack_rx_done && (state == S_DATA_TX)) begin
                if (sda_i) state <= S_IDLE;        // 主机 NACK -> 结束
            end

            // -----------------------------------------------------------------
            //  (4) SDA 驱动: 只在 SCL 下降沿改变
            // -----------------------------------------------------------------
            if (scl_fall) begin
                if (bit_idx == 4'd8) begin
                    // ---- 进入应答位低电平期: 拉低 = ACK, 释放 = NACK ----
                    sda_low_r <= ack_level;
                end else if (bit_idx == 4'd0) begin
                    // ---- 新字节第一位 ----
                    if (state == S_DATA_TX) begin
                        tx_shreg  <= mem[ptr];             // 装载要发的字节
                        sda_low_r <= ~mem[ptr][7];         // 先发 MSB
                        ptr       <= ptr + 8'h01;          // 读指针全 8 位回绕
                    end else begin
                        sda_low_r <= 1'b0;                 // 接收方向: 释放
                    end
                end else if (state == S_DATA_TX) begin
                    // ---- 发送方向: 换到下一位 ----
                    tx_shreg  <= {tx_shreg[6:0], 1'b0};
                    sda_low_r <= ~tx_shreg[6];
                end
            end
        end
    end

    assign sda = sda_low_r ? 1'b0 : 1'bz;

    // =========================================================================
    //  存储体写口 (独立成普通 always @(posedge clk):
    //  1) 与上面 initial 初始化的组合符合 RAM 推断模板 (Vivado 会落成 RAM);
    //  2) 避开 SystemVerilog 对 always_ff 变量"不得由其它进程驱动"的严格检查)
    // =========================================================================
    always @(posedge clk) begin
        if (wb_run && wr_mask[wb_cnt[PAGE_W-1:0]]) begin
            mem[wr_base + {{(8-PAGE_W){1'b0}}, wb_cnt[PAGE_W-1:0]}]
            <= wr_buf[wb_cnt[PAGE_W-1:0]];
        end
    end

    // =========================================================================
    //  停止条件: 提交页写 + 启动 tWR 写周期
    // =========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wb_run    <= 1'b0;
            wb_cnt    <= '0;
            wr_busy_r <= 1'b0;
            wr_cnt    <= '0;
        end else begin
            // ---- 停止条件: 本事务确实写过数据才提交 ----
            if (cond_stop && (wr_mask != '0) && !wb_run && !wr_busy_r) begin
                wb_run <= 1'b1;
                wb_cnt <= '0;
            end

            // ---- 回写推进 (真正的 mem 写在上面那个 always 块里) ----
            if (wb_run) begin
                if (wb_cnt == PAGE_BYTES-1) begin
                    wb_run    <= 1'b0;
                    wr_busy_r <= 1'b1;            // 回写完毕, 进入 tWR
                    wr_cnt    <= TWR_W'(TWR_CYC);
                end else begin
                    wb_cnt <= wb_cnt + 1'b1;
                end
            end

            // ---- tWR 倒计时 ----
            if (wr_busy_r) begin
                if (wr_cnt == '0) wr_busy_r <= 1'b0;
                else              wr_cnt <= wr_cnt - 1'b1;
            end
        end
    end

    assign wr_busy  = wr_busy_r;
    assign addr_ack = addr_ack_r;

endmodule

`default_nettype wire
