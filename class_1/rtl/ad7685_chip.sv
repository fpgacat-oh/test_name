`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  ad7685_chip.sv  --  可综合的 AD7685 芯片侧模型 (SPI 从机)
//
//  用途: 在 FPGA 上/仿真里替代真实 AD7685 芯片。只实现"芯片"的行为 ——
//        CNV / SCK / SDI 是输入, SDO 是输出, 数据由内部数据源持续产生。
//        SPI 主机(片选、时钟、采样)由你自己编写。
//
//  ---------------------------------------------------------------------------
//  协议: 4-Wire CS Mode, No BUSY Indicator (AD7685 Rev.D Figure 38/39)
//  ---------------------------------------------------------------------------
//    * SDI 兼作片选(低有效); CNV 上升沿启动一次转换
//    * CNV 上升沿同时把 SDO 拉成高阻
//    * tCONV 后数据可用(无流水线延迟), 转换结果 = 该时刻数据源的瞬时值
//    * SDI 拉低 -> SDO 输出 MSB D15 (经同步器迟延, 天然 >= tEN 15ns)
//    * 后续位由 SCK **下降沿** 移出   <-- 主机须在低电平里采样
//    * 第 16 个 SCK 下降沿, 或 SDI 拉高, 或 CNV 拉高 -> SDO 回高阻
//    * 输出 16-bit straight binary, MSB first
//
//  ---------------------------------------------------------------------------
//  ⚠ 上板/综合的硬性约束 (重要!)
//  ---------------------------------------------------------------------------
//   1. 【时钟比】CNV/SCK/SDI 都用 clk 过采样。要求 clk 频率 >= 8 x SCK 频率。
//      clk=100MHz 时 SCK <= 12.5MHz。若需要 25MHz SCK, clk 必须 >= 200MHz。
//      原因: 2 级同步器 + 边沿检测 + 输出寄存器共约 3 个 clk 迟延, 必须远小于
//      SCK 半周期, 否则 SDO 会在主机采样之后才更新 -> 读错位。
//   2. 【SDO 更新迟延】SCK 下降沿到 SDO 变化约 3 个 clk (同步器 2 + 输出 1)。
//      主机请勿贴着下降沿采样, 建议在 SCK 低电平后半段采。
//   3. 【tCONV】用计数器实现, 实测值 = TCONV_NS + 同步器迟延。设 TCONV_NS=0
//      可做纯回环(立即出数据), 但那样主机就不需要等 tCONV 了。
//   4. 【复位】真芯片没有复位脚, 这里为可综合逻辑加了 rst_n (低有效异步复位)。
//   5. SDO 用三态: 未选中时为高阻。若你的顶层要把 SDO 引到 FPGA 引脚, 直接连
//      即可; 若不想用三态, 可改用 sdo_oe / sdo_bit 内部信号自己拼。
//
//  ---------------------------------------------------------------------------
//  数据源 (src_sel, 可运行时切换; 悬空 => 正弦)
//  ---------------------------------------------------------------------------
//    2'd0 / 悬空 : 正弦 DDS  ->  code = 32768 + AMP*sin(2*pi*FTW*n/2^PHASE_W)
//    2'd1        : 锯齿/斜坡 ->  code = 自由计数器, 每拍 +RAMP_STEP
//    2'd2        : 静态码值 ->  code = code_in (直接给你想要的数)
//    数据源自由运行, 每来一次 CNV 就采一次, 因此"数据持续发送"。
//    上板正弦频率: f = FTW * CLK_HZ / 2^PHASE_W   例: 429497*100e6/2^32 = 10.00 kHz
//
//  ---------------------------------------------------------------------------
//  用法 (顶层例化)
//  ---------------------------------------------------------------------------
//    ad7685_chip #(
//        .CLK_HZ   (100_000_000),
//        .TCONV_NS (1200),          // 转换时间; 0 = 立即完成
//        .FTW      (429497),        // 正弦频率控制字
//        .AMP      (30000)          // 正弦幅度
//    ) u_adc_chip (
//        .clk(adc_clk), .rst_n(rst_n),
//        .cnv(adc_cnv), .sck(adc_sck), .sdi(adc_sdi), .sdo(adc_sdo),
//        .code_in(16'h0000), .src_sel(2'd0),
//        .busy(), .code_out()
//    );
//=============================================================================
module ad7685_chip #(
    // ---------------- 时序 ----------------
    parameter integer CLK_HZ      = 100_000_000, // clk 频率, 用于 ns->周期 换算
    parameter integer TCONV_NS    = 1200       , // tCONV 转换时间(ns); 0 = 立即完成
    parameter integer SYNC_STAGES = 3          , // 输入同步器级数, 最小 3
    // ---------------- 数据源 ----------------
    parameter integer PHASE_W     = 32         , // 相位累加器位宽
    parameter integer FTW         = 429497     , // 频率控制字
    parameter integer TABLE_N     = 64         , // 正弦表点数(2 的幂)
    parameter integer AMP         = 30000      , // 正弦幅度(<= 32767)
    parameter integer RAMP_STEP   = 137        , // 斜坡源每拍增量
    // ---------------- 数据宽度 ----------------
    parameter integer N_BIT       = 16           // AD7685 固定 16 bit
    )
    (
    input  wire              logic            clk     , // 系统时钟(过采样用), 必须 >= 8 x SCK
    input  wire              logic            rst_n   , // 低有效异步复位

    // ---------------- 芯片引脚 (接你的 SPI 主机) ----------------
    input  wire              logic            cnv     , // <- CNV  转换启动
    input  wire              logic            sck     , // <- SCK  串行时钟
    input  wire              logic            sdi     , // <- SDI  兼片选, 低有效
    output wire              logic            sdo     , // -> SDO  串行数据(三态)

    // ---------------- 数据源控制 ----------------
    input  wire              logic [N_BIT-1:0] code_in, // src_sel=2 时输出的静态码值
    input  wire              logic [1:0]      src_sel , // 0/悬空=正弦 1=斜坡 2=静态

    // ---------------- 观测 (可不接) ----------------
    output logic             busy                     , // 高 = 转换进行中
    output logic [N_BIT-1:0] code_out                   // 最近一次转换结果
    );

    // =========================================================================
    //  常量
    // =========================================================================
    localparam integer NS                                 = (SYNC_STAGES < 3) ? 3 : SYNC_STAGES                   ;
    localparam integer MID                                = 1 << (N_BIT - 1)                                      ; // 中值 32768
    localparam integer IDXW                               = $clog2(TABLE_N)                                       ; // 正弦表索引位宽
    localparam integer BCW                                = $clog2(N_BIT)                                         ; // 位计数器位宽

    localparam logic [BCW-1:0] BIT_LAST                   = BCW'(N_BIT - 1)                                       ; // 最后一个位序号

    // ns -> 时钟周期 (向上取整, 要求 CLK_HZ 是 1MHz 的整数倍)
    localparam integer CPUS                               = (CLK_HZ + 500_000) / 1_000_000                        ;
    localparam integer CONV_CYC                           = (TCONV_NS <= 0) ? 0 : ((TCONV_NS * CPUS + 999) / 1000);
    localparam integer CW                                 = (CONV_CYC > 0) ? $clog2(CONV_CYC + 1) : 1             ;

    // =========================================================================
    //  正弦查找表 (16-bit signed Q1.15), 64 点
    //  可直接综合为分布式 ROM / LUT
    // =========================================================================
    localparam logic signed [15:0] SINE_ROM [0:TABLE_N-1] = '{
                                                            0,  3212,  6393,  9512, 12539, 15446, 18204, 20787,
                                                            23170, 25329, 27245, 28898, 30273, 31356, 32137, 32609,
                                                            32767, 32609, 32137, 31356, 30273, 28898, 27245, 25329,
                                                            23170, 20787, 18204, 15446, 12539,  9512,  6393,  3212,
                                                            0, -3212, -6393, -9512,-12539,-15446,-18204,-20787,
                                                            -23170,-25329,-27245,-28898,-30273,-31356,-32137,-32609,
                                                            -32767,-32609,-32137,-31356,-30273,-28898,-27245,-25329,
                                                            -23170,-20787,-18204,-15446,-12539, -9512, -6393, -3212 };

    // =========================================================================
    //  输入同步 (CNV / SCK / SDI 相对 clk 都是异步信号)
    // =========================================================================
    logic [NS-1:0] cnv_s;
    logic [NS-1:0] sck_s;
    logic [NS-1:0] sdi_s;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cnv_s <= '0;
            sck_s <= '0;
            sdi_s <= {NS{1'b1}}; // SDI 空闲高, 保证 CNV 沿选中 CS 模式
        end else begin
            cnv_s <= {cnv_s[NS-2:0], cnv};
            sck_s <= {sck_s[NS-2:0], sck};
            sdi_s <= {sdi_s[NS-2:0], sdi};
        end
    end

    // 边沿检测: 注意移位方向 —— sdi_s[NS-1] 是**最旧**的一位(延迟最长),
    //           sdi_s[0] 是**最新**的一位。因此:
    //           上升沿 = 旧值 0 且 新值 1  => ~x[NS-1] & x[NS-2]
    //           下降沿 = 旧值 1 且 新值 0  =>  x[NS-1] & ~x[NS-2]
    // 用已经稳定的两级比较, 不额外占触发器, 也避开可能亚稳的 stage0
    wire cnv_rise = ~cnv_s[NS-1] &  cnv_s[NS-2];
    wire sck_fall = sck_s[NS-1] & ~sck_s[NS-2] ;
    wire sdi_rise = ~sdi_s[NS-1] &  sdi_s[NS-2];
    wire sdi_fall = sdi_s[NS-1] & ~sdi_s[NS-2] ;

    // =========================================================================
    //  数据源 (自由运行, 每次 CNV 采一次)
    // =========================================================================
    // ---- 正弦 DDS ----
    logic [PHASE_W-1:0] phase;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) phase <= '0;
        else        phase <= phase + PHASE_W'(FTW);
    end

    logic signed      [15:0] sin_rom  ;
    logic signed      [31:0] sin_mul  ;
    logic signed      [31:0] sin_sc   ;
    logic signed      [16:0] sine_wide;
    logic [N_BIT-1:0] sine_code       ;

    assign sin_rom   = SINE_ROM[phase[PHASE_W-1 -: IDXW]];
    assign sin_mul   = sin_rom * AMP;                      // 32-bit 有符号乘积
    assign sin_sc    = sin_mul >>> 15;                     // 算术右移, 保持符号 (不可用位选择!)
    assign sine_wide = 17'sd32768 + sin_sc[16:0];          // 加中值 -> straight binary
    assign sine_code = sine_wide[15:0];

    // ---- 斜坡 / 锯齿 ----
    logic [N_BIT-1:0] ramp;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) ramp <= '0;
        else        ramp <= ramp + N_BIT'(RAMP_STEP);
    end

    // ---- 运行时可切换 ----
    logic [N_BIT-1:0] src_val;
    always_comb begin
        case (src_sel)
            2'd1   : src_val = ramp;      // 锯齿
            2'd2   : src_val = code_in;   // 静态码值
            default: src_val = sine_code; // 2'd0 或悬空 -> 正弦
        endcase
    end

    // =========================================================================
    //  转换控制: CNV 上升沿采样, 等 tCONV 后结果可用
    // =========================================================================
    logic [N_BIT-1:0] dout_next; // CNV 沿采到的值(转换中)
    logic [N_BIT-1:0] dout_reg ; // 已转换完成的值(SDO 输出的就是它)
    logic    [CW-1:0] conv_cnt ;
    logic             conv_busy;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dout_next <= '0;
            dout_reg  <= '0;
            conv_cnt  <= '0;
            conv_busy <= 1'b0;
        end else if (cnv_rise) begin
            dout_next <= src_val;
            if (CONV_CYC == 0) begin
                dout_reg  <= src_val; // 纯回环模式: 立即出数据
                conv_busy <= 1'b0;
            end else begin
                conv_cnt  <= CW'(CONV_CYC);
                conv_busy <= 1'b1;
            end
        end else if (conv_busy) begin
            if (conv_cnt <= 1) begin
                conv_busy <= 1'b0;
                dout_reg  <= dout_next;
            end else begin
                conv_cnt <= conv_cnt - 1'b1;
            end
        end
    end

    assign busy     = conv_busy;
    assign code_out = dout_reg;

    // =========================================================================
    //  SPI 从机: SDO 移位输出 (数据在 SCK 下降沿更新)
    // =========================================================================
    logic [N_BIT-1:0] shreg  ; // 本次读出的快照(读期间不受新转换影响)
    logic   [BCW-1:0] bit_cnt;
    logic             sdo_oe ;
    logic             sdo_bit;
    logic             reading;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            shreg   <= '0;
            bit_cnt <= '0;
            sdo_oe  <= 1'b0;
            sdo_bit <= 1'b0;
            reading <= 1'b0;
        end else if (cnv_rise) begin
            // CNV 上升沿强制 SDO 高阻
            sdo_oe  <= 1'b0;
            reading <= 1'b0;
        end else if (sdi_fall) begin
            // 片选有效: 锁存结果并输出 MSB (无时钟移出)
            shreg   <= dout_reg;
            sdo_bit <= dout_reg[N_BIT-1];
            sdo_oe  <= 1'b1;
            reading <= 1'b1;
            bit_cnt <= '0;
        end else if (sdi_rise) begin
            // 片选释放 -> SDO 高阻
            sdo_oe  <= 1'b0;
            reading <= 1'b0;
        end else if (reading && sck_fall) begin
            if (bit_cnt == BIT_LAST) begin
                sdo_oe  <= 1'b0; // 第 16 个下降沿 -> 高阻
                reading <= 1'b0;
            end else begin
                bit_cnt <= bit_cnt + 1'b1;
                sdo_bit <= shreg[N_BIT-2 - bit_cnt];
            end
        end
    end

    // 三态输出: 未选中/转换中 为高阻, 与真芯片一致
    assign sdo = sdo_oe ? sdo_bit : 1'bz;

endmodule

`default_nettype wire
