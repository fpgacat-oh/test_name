// 标题：顶层模块
// 创作人：硅基猫
//    /\_/\
//   ( o.o )
module top(

    input  logic       clk_50M ,
    output logic [3:0] led_out ,
    input  logic       uart_rxd,
    output logic       uart_txd
  );

  // ---------------- 参数 ----------------//
  parameter CNT_MAX             = 10_0000_0000;
  parameter CLK_FREQ            = 100000000   ;
  parameter BAUD_RATE           = 115200      ;
  parameter DATA_WIDTH          = 8           ;
  parameter STOP_WIDTH          = 1           ;
  parameter CHACK_TYPE          = 0           ;
  parameter integer CLK_HZ      = 100_000_000 ; // clk 频率, 建议 >= 8 x SCK
  // ---------------- SPI 速率 ----------------
  parameter integer SCK_HZ      = 6_250_000   ; // clk=100MHz 时上限 12.5MHz
  // ---------------- 芯片时序 ----------------
  parameter integer TCONV_NS    = 1200        ; // tCONV; 0 = 立即出数据(纯回环)
  parameter integer SYNC_STAGES = 3           ; // 输入同步器级数, 最小 3
  // ---------------- 数据源 ----------------
  parameter integer FTW         = 429497      ; // 正弦频率控制字
  parameter integer AMP         = 30000       ; // 正弦幅度
  parameter integer RAMP_STEP   = 137         ; // 斜坡每拍增量
  // ---------------- 数据宽度 ----------------
  parameter integer N_BIT       = 16          ;

  // ---------------- 信号 ----------------
  logic                  clk_125M    ;
  logic                  clk_100M    ;
  logic                  reset_125M  ;
  logic                  reset_100M  ;
  logic                  dds_en      ;
  logic                  led_en      ;
  logic                  uart_send_en;
  logic [DATA_WIDTH-1:0] uart_tx_data;
  logic [DATA_WIDTH-1:0] uart_rx_data;
  logic                  uart_rx_en  ;
  logic                  uart_tx_en  ;
  logic                  uart_tx_busy;
  // ---------------- 时钟 ----------------
  logic           [15:0] chip_code   ;
  logic           [15:0] data_out    ;
  logic                  data_valid  ;
  logic                  busy        ;
  logic            [7:0] data2PC     ;
  logic                  data2PC_vld ;
  logic                  spi_trans_en;
  logic           [31:0] data_select ;
  logic                  test_mode   ;
  clk_reset U0(
              .clk_50M    (clk_50M   ),
              .clk_125M   (clk_125M  ),
              .clk_100M   (clk_100M  ),
              .reset_125M (reset_125M),
              .reset_100M (reset_100M)
            );

  led_flow #(
             .CNT_MAX (CNT_MAX)
           )
           U1(
             .clk   (clk_100M  ),
             .reset (reset_100M),
             .en    (led_en    ),
             .led   (led_out   )
           );

  uart_dma #(
             .CLK_FREQ   (CLK_FREQ  ),
             .BAUD_RATE  (BAUD_RATE ),
             .DATA_WIDTH (DATA_WIDTH),
             .STOP_WIDTH (STOP_WIDTH),
             .CHACK_TYPE (CHACK_TYPE)
           )
           U2(
             .clk          (clk_100M    ),
             .reset        (reset_100M  ),
             .uart_rxd     (uart_rxd    ),
             .uart_txd     (uart_txd    ),
             .uart_rx_en   (uart_rx_en  ),
             .uart_rx_data (uart_rx_data),
             .uart_tx_en   (uart_tx_en  ),
             .uart_tx_data (uart_tx_data),
             .uart_tx_busy (uart_tx_busy)
           );

  uart_analysis U3(
                  .clk_100M     (clk_100M    ),
                  .reset_100M   (reset_100M  ),
                  .uart_en      (uart_rx_en  ),
                  .uart_data    (uart_rx_data),
                  .dds_en       (dds_en      ),
                  .led_en       (led_en      ),
                  .uart_send    (uart_send_en),
                  .spi_trans_en (spi_trans_en),
                  .data_select  (data_select ),
                  .test_mode    (test_mode   )
                );

  spi_ad7685_top #(
                   .CLK_HZ      (CLK_HZ     ), // clk 频率, 建议 >= 8 x SCK
                   .SCK_HZ      (SCK_HZ     ), // clk=100MHz 时上限 12.5MHz
                   .TCONV_NS    (TCONV_NS   ), // tCONV; 0 = 立即出数据(纯回环)
                   .SYNC_STAGES (SYNC_STAGES), // 输入同步器级数, 最小 3
                   .FTW         (FTW        ), // 正弦频率控制字
                   .AMP         (AMP        ), // 正弦幅度
                   .RAMP_STEP   (RAMP_STEP  ), // 斜坡每拍增量
                   .N_BIT       (N_BIT      )
                 )
                 U4(
                   .clk        (clk_100M    ),
                   .rst_n      (~reset_100M ), // 低有效异步复位
                   .start      (spi_trans_en), // 高 = 连续读
                   .src_sel    (0           ), // 0=正弦 1=斜坡 2=静态
                   .code_in    (0           ), // src_sel=2 时的静态码值
                   .data_out   (data_out    ), // 最近一帧回读值
                   .data_valid (data_valid  ), // 单拍脉冲
                   .busy       (busy        ), // 一帧进行中
                   .cnv        (cnv         ), //检测信号
                   .sck        (sck         ), //检测信号
                   .sdi        (sdi         ), //检测信号
                   .sdo        (sdo         ), //检测信号
                   .chip_code  (chip_code   )  // 芯片端"最后一次转换结果"
                 );

  mux_select U5(
               .clk_100M       (clk_100M   ),
               .reset_100M     (reset_100M ), // h
               .dds_data       (           ),
               .dds_valid      (           ),
               .adc_data       (data_out   ),
               .adc_valid      (data_valid ),
               .data_select    (data_select),
               .test_mode      (test_mode  ),
               .data_out       (data2pc    ),
               .data_out_valid (data2pc_vld)
             );

  trans_pc U6(
             .clk_100M       (clk_100M     ),
             .reset          (reset_100M   ),
             .data_in        (data2pc      ),
             .data_in_valid  (data2pc_vld  ),
             .data_out       (uart_tx_data ),
             .data_out_valid (uart_tx_en   ),
             .write_en       (uart_send_en ),
             .uart_ready     (~uart_tx_busy)
           );

endmodule
