
module clk_reset(

    input  logic clk_50M   ,
    output logic clk_125M  ,
    output logic clk_100M  ,
    output logic reset_125M,
    output logic reset_100M
    );
    
    logic clk_50M_ibuf;
    IBUF i_clk_50M_ibuf (.I(clk_50M), .O(clk_50M_ibuf));

    logic [15:0] delay    ;
    logic        locked   ;
    logic        reset_50M;
always@(posedge clk_50M_ibuf)begin
    if(locked==0)begin
        delay <= 0;
    end else if(delay<300)begin
        delay <= delay+1'b1;
    end else
        delay <= delay;
end

always @(posedge clk_50M_ibuf )begin
    if(delay<300)begin
        reset_50M <= 1;
    end else
        reset_50M <= 0;
end
    logic reset_125M_temp0;
    logic reset_125M_temp1;
    logic reset_100M_temp0;
    logic reset_100M_temp1;
always @(posedge clk_125M )begin
    reset_125M_temp0 <= reset_50M;
    reset_125M_temp1 <= reset_125M_temp0;
    reset_125M       <= reset_125M_temp1;
end

always @(posedge clk_100M )begin
    reset_100M_temp0 <= reset_50M;
    reset_100M_temp1 <= reset_100M_temp0;
    reset_100M       <= reset_100M_temp1;
end
clk_wiz_0 U0
(
.clk_out1(clk_125M),
.clk_out2(clk_100M),
.locked(locked),
.clk_in1(clk_50M_ibuf)
);
endmodule
