`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer:
//
// Create Date: 2026/10/20 10:19:56
// Design Name:
// Module Name: mux_select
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

module mux_select(

    input  logic        clk_100M      ,
    input  logic        reset_100M    , // h
    input  logic [15:0] dds_data      ,
    input  logic        dds_valid     ,
    input  logic [15:0] adc_data      ,
    input  logic        adc_valid     ,
    input  logic  [2:0] data_select   ,
    input  logic        test_mode     ,
    output logic [15:0] data_out      ,
    output logic        data_out_valid
    );

    //test mode
    always@(posedge clk_100M)begin
        if(test_mode)begin
            data_out       <= data_out+1'b1;
            data_out_valid <= 1'b1;
        end else begin
            case(data_select)
                3'b000:begin
                    data_out       <= dds_data;
                    data_out_valid <= dds_valid;
                end
                3'b001:begin
                    data_out       <= adc_data;
                    data_out_valid <= adc_valid;
                end
                default:begin
                    data_out       <= 16'd0;
                    data_out_valid <= 1'b0;
                end
            endcase
        end
    end
endmodule
