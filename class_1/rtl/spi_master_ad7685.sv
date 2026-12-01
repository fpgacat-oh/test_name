`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  spi_master_ad7685.sv  --  可综合 SPI 主机 (读取 AD7685 16-bit ADC)
//
//  与 ad7685_chip.sv 严格配套, 时序依据 AD7685 Data Sheet Rev.D
//  4-Wire CS Mode, No BUSY Indicator (Figure 38 / Figure 39)。
//
//  ---------------------------------------------------------------------------
//  一帧完整时序 (本模块自动产生, 不需要外部干预)
//  ---------------------------------------------------------------------------
//    (1) CNV 拉高 CNV_PULSE_NS  -> 启动一次转换, 同时芯片把 SDO 拉成高阻
//    (2) 等 tCONV + 余量        -> 转换完成, 结果锁存在芯片内部 (无流水线延迟)
//    (3) SDI 拉低               -> 选通; 芯片立即把 MSB D15 送到 SDO (不需要时钟)
//    (4) 15 个 SCK 脉冲         -> 芯片在每个 **下降沿** 更新下一位
//        主机在 SCK 低电平后半段采样 -> 依次得到 D14 ... D0
//    (5) SDI 拉高               -> 释放片选, SDO 回到高阻
//    (6) data_out 更新, data_valid 打一拍脉冲
//
//  ---------------------------------------------------------------------------
//  关键约束 (与芯片模型一致, 违反必读错位)
//  ---------------------------------------------------------------------------
//    * clk 频率必须 >= 8 x SCK 频率。本模块用 HALF_MIN 自动钳位 SCK 上限:
//        clk = 100 MHz 时 SCK 最高 6.25 MHz (HALF=8);
//        想跑 12.5 MHz 需要把 CLK_HZ 改成 200 MHz, 或接受 2 拍采样余量。
//    * 采样点固定在 SCK 低电平的 SAMPLE_AT 拍 (HALF-2), 既避开芯片
//      "同步器 2 拍 + 输出 1 拍" 的迟延, 又给下一次上升沿留 2 拍。
//    * 主机在下降沿之后 **不立即** 采样 —— 贴着下降沿采会读到上一位。
//
//  ---------------------------------------------------------------------------
//  start 语义
//  ---------------------------------------------------------------------------
//    start 是电平信号。保持为高 => 一帧接一帧连续读, data_out 持续刷新;
//    拉低 => 当前帧读完后停在 IDLE, SDO 保持高阻。这就是"数据持续发送"。
//
//  ---------------------------------------------------------------------------
//  资源: 1 个 16-bit 移位寄存器 + 1 个计数器 + 1 个小状态机, 极省
//  ---------------------------------------------------------------------------
//  例化:
//    spi_master_ad7685 #(
//        .CLK_HZ (100_000_000),
//        .SCK_HZ (6_250_000),
//        .TCONV_NS (1200)
//    ) u_spi (
//        .clk(clk), .rst_n(rst_n), .start(rd_en),
//        .sdo(adc_sdo),                       // <- 芯片 SDO
//        .cnv(adc_cnv), .sck(adc_sck), .sdi(adc_sdi),
//        .data_out(adc_code), .data_valid(adc_valid), .busy()
//    );
//=============================================================================
module spi_master_ad7685 #(
    // ---------------- 时钟 / 速率 ----------------
    parameter integer CLK_HZ          = 100_000_000, // 系统时钟频率
    parameter integer SCK_HZ          = 6_250_000  , // 目标 SCK 频率(会被钳位)
    // ---------------- 芯片时序参数 ----------------
    parameter integer CNV_PULSE_NS    = 40         , // CNV 高电平宽度(datasheet >=10ns)
    parameter integer TCONV_NS        = 1200       , // tCONV 转换时间
    parameter integer TCONV_MARGIN_NS = 200        , // 额外余量, 保证稳定
    // ---------------- 数据宽度 ----------------
    parameter integer N_BIT           = 16           // AD7685 固定 16 bit
    )
    (
    input  wire              logic             clk  ,
    input  wire              logic             rst_n, // 低有效异步复位
    input  wire              logic             start, // 电平: 高 = 连续读

    // ---------------- 芯片引脚 ----------------
    input  wire              logic             sdo  , // <- 芯片串行数据
    output logic             cnv                    , // -> CNV
    output logic             sck                    , // -> SCK
    output logic             sdi                    , // -> SDI (兼片选, 低有效)

    // ---------------- 读出结果 ----------------
    output logic [N_BIT-1:0] data_out               , // 最近一帧读到的 16-bit 码值
    output logic             data_valid             , // 单拍脉冲, 与 data_out 同拍有效
    output logic             busy                     // 高 = 一帧进行中
    );

    // =========================================================================
    //  时序换算 (全部是常量, 综合后不占资源)
    // =========================================================================
    localparam integer CPUS        = (CLK_HZ + 500_000) / 1_000_000                    ; // 每 us 的 clk 数

    // SCK 半周期(clk 数), 向上取整
    localparam integer HALF_RAW    = (CLK_HZ + (2*SCK_HZ) - 1) / (2*SCK_HZ)            ;
    // 下限 8: 保证采样点 >= 6 拍, 芯片(3 拍迟延)有足够时间推出新数据
    localparam integer HALF_MIN    = 8                                                 ;
    localparam integer HALF        = (HALF_RAW < HALF_MIN) ? HALF_MIN : HALF_RAW       ;

    // SCK 低电平内的采样点: 靠后采样, 但留 2 拍给上升沿
    localparam integer SAMPLE_AT   = HALF - 2                                          ;

    // CNV 高电平持续周期数
    localparam integer CNV_CYC_RAW = (CNV_PULSE_NS * CPUS + 999) / 1000                ;
    localparam integer CNV_CYC     = (CNV_CYC_RAW < 2) ? 2 : CNV_CYC_RAW               ;

    // 从 CNV 上升沿起, 到结果可用所需总 clk 数 (tCONV + 余量)
    localparam integer CONV_TOT    = ((TCONV_NS + TCONV_MARGIN_NS) * CPUS + 999) / 1000;
    // 扣掉已经花在 CNV 高电平上的部分
    localparam integer CONV_WAIT   = (CONV_TOT > CNV_CYC) ? (CONV_TOT - CNV_CYC) : 1   ;

    // 片选建立时间: 半个 SCK 周期, 足以跨过芯片的 3 级同步器
    localparam integer CS_SETUP    = HALF                                              ;

    // 计数器位宽
    localparam integer CNT_MAX     = (CONV_WAIT > HALF) ? CONV_WAIT : HALF             ;
    localparam integer CW          = $clog2(CNT_MAX + 1)                               ;
    localparam integer BW          = $clog2(N_BIT)                                     ;

    // =========================================================================
    //  状态编码
    // =========================================================================
    localparam logic [2:0]
        S_IDLE = 3'd0,      // 等 start
        S_CNV  = 3'd1,      // CNV 拉高
        S_CONV = 3'd2,      // 等 tCONV
        S_CS   = 3'd3,      // 拉低 SDI, 抓 MSB
        S_HI   = 3'd4,      // SCK 高电平
        S_LO   = 3'd5,      // SCK 低电平 + 采样
        S_END  = 3'd6;      // 释放片选, 出结果

    // =========================================================================
    //  状态机
    // =========================================================================
    logic       [2:0] state  ;
    logic    [CW-1:0] cnt    ;
    logic    [BW-1:0] bit_idx;
    logic [N_BIT-1:0] shreg  ; // 串行移入缓冲

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_IDLE;
            cnt        <= '0;
            bit_idx    <= '0;
            shreg      <= '0;
            cnv        <= 1'b0;
            sck        <= 1'b0;
            sdi        <= 1'b1;   // 空闲释放片选
            data_out   <= '0;
            data_valid <= 1'b0;
        end else begin
            data_valid <= 1'b0; // 默认清零, 只在 S_END 有效一拍

            case (state)
            // ------------------------------------------------------------
                S_IDLE: begin
                    cnv     <= 1'b0;
                    sck     <= 1'b0;
                    sdi     <= 1'b1;  // 片选释放, 芯片 SDO 高阻
                    cnt     <= '0;
                    bit_idx <= '0;
                    if (start) state <= S_CNV; // 电平触发 -> 连续读
                end
            // ------------------------------------------------------------
                S_CNV: begin
                    cnv <= 1'b1; // 启动转换
                    if (cnt == CNV_CYC - 1) begin
                        cnt   <= '0;
                        state <= S_CONV;
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end
            // ------------------------------------------------------------
                S_CONV: begin
                    cnv <= 1'b0; // 转换期间 CNV 回低
                    sck <= 1'b0;
                    if (cnt == CONV_WAIT - 1) begin
                        cnt   <= '0;
                        state <= S_CS;
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end
            // ------------------------------------------------------------
                S_CS: begin
                    sdi <= 1'b0; // 选通: 芯片随即把 MSB 送上 SDO
                    if (cnt == CS_SETUP - 1) begin
                        cnt <= '0;
                        // 第 1 位 = MSB, 不消耗时钟, 直接抓
                        shreg <= {shreg[N_BIT-2:0], sdo};
                        state <= S_HI;
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end
            // ------------------------------------------------------------
                S_HI: begin
                    sck <= 1'b1;
                    if (cnt == HALF - 1) begin
                        cnt   <= '0;
                        state <= S_LO;
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end
            // ------------------------------------------------------------
                S_LO: begin
                    sck <= 1'b0; // 下降沿: 芯片约 3 拍后更新下一位
                    // 低电平靠后采样, 此时 sdo 已稳定
                    if (cnt == SAMPLE_AT - 1) begin
                        shreg <= {shreg[N_BIT-2:0], sdo};
                    end
                    if (cnt == HALF - 1) begin
                        cnt <= '0;
                        if (bit_idx == N_BIT - 2) begin
                            state <= S_END; // D14..D0 共 15 位已采完
                        end else begin
                            bit_idx <= bit_idx + 1'b1;
                            state   <= S_HI;
                        end
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end
            // ------------------------------------------------------------
                S_END: begin
                    sck <= 1'b0;
                    sdi <= 1'b1; // 释放片选 -> SDO 高阻
                    if (cnt == CS_SETUP - 1) begin
                        cnt        <= '0;
                        data_out   <= shreg;  // 完整 16 bit (MSB first 已归位)
                        data_valid <= 1'b1;
                        state      <= S_IDLE;
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end
            // ------------------------------------------------------------
                default: begin
                    state <= S_IDLE;
                end
            endcase
        end
    end

    assign busy = (state != S_IDLE);

endmodule

`default_nettype wire
