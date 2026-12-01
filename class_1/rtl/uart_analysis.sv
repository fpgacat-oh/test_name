`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer:
//
// Create Date: 2026/10/08 14:34:14
// Design Name:
// Module Name: uart_analysis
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
//uart:FF 55 00 00 00 01 00 00 00 01 02(验证)
module uart_analysis(

    input  logic        clk_100M    ,
    input  logic        reset_100M  ,
    input  logic        uart_en     ,
    input  logic  [7:0] uart_data   ,
    output logic        dds_en      ,
    output logic        led_en      ,
    output logic        uart_send   ,
    output logic        spi_trans_en,
    output logic [31:0] data_select ,
    output logic        test_mode
    );

    logic [15:0] shift_uart;
always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        shift_uart <= 16'd0;
    end else if(uart_en)
        shift_uart <= {shift_uart[7:0],uart_data};
end

    logic       flag    ;
    logic [3:0] addr_cnt;
always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        flag <= 0;
    end else if(shift_uart==16'hff55)begin
        flag <= 1;
    end else if (addr_cnt==9)begin
        flag <= 0;
    end else begin
        flag <= flag;
    end
end

always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        addr_cnt <= 4'd0;
    end else if(flag==0)begin
        addr_cnt <= 4'd0;
    end else if(flag==1 && uart_en==1)begin
        addr_cnt <= addr_cnt+1'b1;
    end
end

    logic [71:0] shift_data;
always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        shift_data <= 0;
    end else if(flag==1 && uart_en==1)begin
        shift_data <= {shift_data[63:0],uart_data};
    end
end
    logic [31:0] locked_addr;
always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        locked_addr <= 0;
    end else if(addr_cnt==9)begin
        locked_addr <= shift_data[71:40];
    end else
        locked_addr <= locked_addr;
end

    logic [31:0] locked_data;
always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        locked_data <= 0;
    end else if(addr_cnt==9)begin
        locked_data <= shift_data[39:8];
    end else
        locked_data <= locked_data;
end

    logic [7:0] check_data;
always@(posedge clk_100M)begin
    if(reset_100M==1)begin
        check_data <= 0;
    end else if(addr_cnt==9)begin
        check_data <= shift_data[7:0];
    end else
        check_data <= check_data;
end

    logic [31:0] output_data;
always@(*)begin
    case(locked_addr)
        default:;
        32'h0: dds_en       = locked_data[0];
        32'h1: led_en       = locked_data[0];
        32'h2: uart_send    = locked_data[0];
        32'h3: spi_trans_en = locked_data[0];
        32'h4: data_select  = locked_data;
        32'h5: test_mode    = locked_data[0];
    endcase
end

ila_0 U_ILA(
    .clk    (clk_100M                         ), // input wire clk
    .probe0 (shift_uart                       ), // input wire [15:0]  probe0
    .probe1 ({flag,addr_cnt,uart_en,uart_data}), // input wire [4:0]  probe1
    .probe2 (shift_data                       ), // input wire [71:0]  probe2
    .probe3 (locked_addr                      ), // input wire [31:0]  probe3
    .probe4 (locked_data                      ), // input wire [31:0]  probe4
    .probe5 (check_data                       ), // input wire [7:0]  probe5
    .probe6 (dds_en                           ), // input wire [0:0]  probe6
    .probe7 (led_en                           ), // input wire [0:0]  probe7
    .probe8 (uart_send                        )  // input wire [0:0]  probe8
    );
endmodule
