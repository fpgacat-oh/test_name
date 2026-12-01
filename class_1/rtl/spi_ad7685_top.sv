`timescale 1ns/1ps
module spi_ad7685_top #(
    parameter integer CLK_HZ      = 100_000_000, 
    parameter integer SCK_HZ      = 6_250_000  , 
    parameter integer TCONV_NS    = 1200       , 
    parameter integer SYNC_STAGES = 3          , 
    parameter integer FTW         = 429497     , 
    parameter integer AMP         = 30000      , 
    parameter integer RAMP_STEP   = 137        , 
    parameter integer N_BIT       = 16
    )
    (
    input  logic             clk         ,
    input  logic             rst_n       , 
    input  logic             start       ,
    input  logic [1:0]       src_sel     ,
    input  logic [N_BIT-1:0] code_in     ,
    output logic [N_BIT-1:0] data_out    ,
    output logic             data_valid  ,
    output logic             busy        ,
    output logic             cnv         ,
    output logic             sck         ,
    output logic             sdi         ,
    output logic             sdo         ,
    output logic [N_BIT-1:0] chip_code   
    );

    logic sdo_int;
spi_master_ad7685 #(
    .CLK_HZ          (CLK_HZ  ),
    .SCK_HZ          (SCK_HZ  ),
    .TCONV_NS        (TCONV_NS),
    .TCONV_MARGIN_NS (200     ),
    .N_BIT           (N_BIT   )
 )
u_spi(
    .clk        (clk       ),
    .rst_n      (rst_n     ),
    .start      (start     ),
    .sdo        (sdo_int   ),
    .cnv        (cnv       ),
    .sck        (sck       ),
    .sdi        (sdi       ),
    .data_out   (data_out  ),
    .data_valid (data_valid),
    .busy       (busy      )
    );

ad7685_chip #(
    .CLK_HZ      (CLK_HZ     ),
    .TCONV_NS    (TCONV_NS   ),
    .SYNC_STAGES (SYNC_STAGES),
    .FTW         (FTW        ),
    .AMP         (AMP        ),
    .RAMP_STEP   (RAMP_STEP  ),
    .N_BIT       (N_BIT      )
    )
    u_adc_chip(
        .clk      (clk      ),
        .rst_n    (rst_n    ),
        .cnv      (cnv      ),
        .sck      (sck      ),
        .sdi      (sdi      ),
        .sdo      (sdo_int  ),
        .code_in  (code_in  ),
        .src_sel  (src_sel  ),
        .busy     (         ),
        .code_out (chip_code)
        );


    assign sdo = sdo_int;

ila_spi ila_spi_inst(
    .clk    (clk       ), // input wire clk
    .probe0 (cnv       ), // input wire [0:0]  probe0
    .probe1 (sck       ), // input wire [0:0]  probe1
    .probe2 (sdi       ), // input wire [0:0]  probe2
    .probe3 (data_out  ), // input wire [15:0]  probe3
    .probe4 (data_valid)  // input wire [0:0]  probe4
    );
endmodule

