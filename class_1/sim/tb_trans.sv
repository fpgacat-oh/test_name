`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer:
//
// Create Date: 2026/10/19 15:42:32
// Design Name:
// Module Name: tb_trans
// Project Name:
// Target Devices:
// Tool Versions:
// Description:
//
// Dependencies:
//
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
//
//////////////////////////////////////////////////////////////////////////////////

module tb_trans(
    );

    logic clk_50M = 0;
    logic clk_125M  ;
    logic reset_125M;
    logic reset_100M;

    always #10 clk_50M=~clk_50M;
        clk_reset U0(
            .clk_50M    (clk_50M   ),
            .clk_125M   (clk_125M  ),
            .clk_100M   (clk_100M  ),
            .reset_125M (reset_125M),
            .reset_100M (reset_100M)
            );

    // ---------------- 时钟 ----------------
    parameter integer CLK_HZ      = 100_000_000; // clk 频率, 建议 >= 8 x SCK
    // ---------------- SPI 速率 ----------------
    parameter integer SCK_HZ      = 6_250_000  ; // clk=100MHz 时上限 12.5MHz
    // ---------------- 芯片时序 ----------------
    parameter integer TCONV_NS    = 1200       ; // tCONV; 0 = 立即出数据(纯回环)
    parameter integer SYNC_STAGES = 3          ; // 输入同步器级数, 最小 3
    // ---------------- 数据源 ----------------
    parameter integer FTW         = 429497     ; // 正弦频率控制字
    parameter integer AMP         = 30000      ; // 正弦幅度
    parameter integer RAMP_STEP   = 137        ; // 斜坡每拍增量
    // ---------------- 数据宽度 ----------------
    parameter integer N_BIT       = 16         ;

    logic [15:0] chip_code ;
    logic [15:0] data_out  ;
    logic        data_valid;
    logic        busy      ;
    spi_ad7685_top #(
        // ---------------- 时钟 ----------------
        .CLK_HZ      (CLK_HZ     ), // clk 频率, 建议 >= 8 x SCK
        .SCK_HZ      (SCK_HZ     ), // clk=100MHz 时上限 12.5MHz
        .TCONV_NS    (TCONV_NS   ), // tCONV; 0 = 立即出数据(纯回环)
        .SYNC_STAGES (SYNC_STAGES), // 输入同步器级数, 最小 3
        .FTW         (FTW        ), // 正弦频率控制字
        .AMP         (AMP        ), // 正弦幅度
        .RAMP_STEP   (RAMP_STEP  ), // 斜坡每拍增量
        .N_BIT       (N_BIT      )
        )
        U1(
            .clk        (clk_100M   ),
            .rst_n      (~reset_100M), // 低有效异步复位
            .start      (1'b1       ), // 高 = 连续读
            .src_sel    (0          ), // 0=正弦 1=斜坡 2=静态
            .code_in    (0          ), // src_sel=2 时的静态码值
            .data_out   (data_out   ), // 最近一帧回读值
            .data_valid (data_valid ), // 单拍脉冲
            .busy       (busy       ), // 一帧进行中
            .cnv        (cnv        ), //检测信号
            .sck        (sck        ), //检测信号
            .sdi        (sdi        ), //检测信号
            .sdo        (sdo        ), //检测信号
            .chip_code  (chip_code  )  // 芯片端"最后一次转换结果"
            );

            logic       write_en    ;
            logic [7:0] data2PC     ;
            logic       data2PC_vld ;
            logic       uart_tx_busy;
    initial begin
    write_en = 1'b0;
    #10000;
    write_en = 1'b1;
    end
    trans_pc U2(
        .clk_100M       (clk_100M     ),
        .reset          (reset_100M   ),
        .data_in        (data_out     ),
        .data_in_valid  (data_valid   ),
        .data_out       (data2PC      ),
        .data_out_valid (data2PC_vld  ),
        .write_en       (write_en     ),
        .uart_ready     (~uart_tx_busy)
        );

          parameter CNT_MAX    = 10_0000_0000;
          parameter CLK_FREQ   = 100000000   ;
          parameter BAUD_RATE  = 115200      ;
          parameter DATA_WIDTH = 8           ;
          parameter STOP_WIDTH = 1           ;
          parameter CHACK_TYPE = 0           ;

    logic                  uart_txd    ;
    logic [DATA_WIDTH-1:0] uart_tx_data;
    logic [DATA_WIDTH-1:0] uart_rx_data;
    logic                  uart_rx_en  ;
    logic                  uart_tx_en  ;
    uart_dma #(
        .CLK_FREQ   (CLK_FREQ  ),
        .BAUD_RATE  (BAUD_RATE ),
        .DATA_WIDTH (DATA_WIDTH),
        .STOP_WIDTH (STOP_WIDTH),
        .CHACK_TYPE (CHACK_TYPE)
        )
        U3(
            .clk          (clk_100M    ),
            .reset        (reset_100M  ),
            .uart_rxd     (            ),
            .uart_txd     (uart_txd    ),
            .uart_rx_en   (            ),
            .uart_rx_data (            ),
            .uart_tx_en   (data2PC_vld ),
            .uart_tx_data (data2PC     ),
            .uart_tx_busy (uart_tx_busy)
            );
endmodule
