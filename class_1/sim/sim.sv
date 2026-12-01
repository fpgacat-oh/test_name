`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer:
//
// Create Date: 2026/10/08 09:56:45
// Design Name:
// Module Name: sim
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

module sim(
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
endmodule
