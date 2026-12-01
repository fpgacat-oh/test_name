
module led(

    input      clk_100M,
    input      reset   ,

    output reg io_out
    );

    reg [31:0] cnt;
always@(posedge clk_100M)begin
    if(reset==1'b1)begin
        cnt <= 0;
    end else if(cnt==32'd10000000-1)begin
        cnt <= 0;
    end else
        cnt <= cnt+1'b1;
end

always@(posedge clk_100M)begin
    if(reset==1'b1)begin
        io_out <= 0;
    end else if(cnt==32'd10000000-1)begin
        io_out <= ~io_out;
    end else
        io_out <= io_out;
end
endmodule
