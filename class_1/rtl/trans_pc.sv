module trans_pc(

    input  logic        clk_100M      ,
    input  logic        reset         ,
    input  logic [15:0] data_in       ,
    input  logic        data_in_valid ,
    output logic  [7:0] data_out      ,
    output logic        data_out_valid,
    input  logic        write_en      ,
    input  logic        uart_ready
    );

    //写ram
    localparam DEEP_IN   = 1024              ;
    localparam WIDTH_IN  = 16                ;
    localparam WIDTH_OUT = 8                 ;
    localparam MULTIPLE  = WIDTH_IN/WIDTH_OUT;
    typedef enum logic [4:0]
    {
    IDLE  = 5'b00001,
    WRITE = 5'b00010,
    READ  = 5'b00100,
    DONE  = 5'b01000
    }state_t;

state_t state_c,state_n;

    logic        idle2write  ;
    logic        write2read  ;
    logic        read2done   ;
    logic        done2idle   ;
    logic  [9:0] r_block_addr;
    logic        r_offset    ;
    logic        wea         ;
    logic [10:0] wr_cnt      ;
    reg   [10:0] r_addr      ;
    logic [15:0] delay_cnt   ;
    logic        rd_busy     ; 
    logic        out_valid   ; 
    logic  [7:0] out_data    ;
    logic        rev_done    ; 
    logic  [7:0] ram_doutb   ; 
    always_ff @(posedge clk_100M) begin
        if(reset) begin
            state_c <= IDLE;
        end else begin
            state_c <= state_n;
        end
    end

always_comb begin
    case(state_c)
        IDLE: begin
            if(idle2write) begin
                state_n = WRITE;
            end else begin
                state_n = state_c;
            end
        end
        WRITE:begin
            if(write2read)begin
                state_n = READ;
            end else begin
                state_n = state_c;
            end
        end
        READ: begin
            if(read2done)begin
                state_n = DONE;
            end else begin
                state_n = state_c;
            end
        end
        DONE: begin
            if(done2idle)begin
                state_n = IDLE;
            end else begin
                state_n = state_c;
            end
        end
    endcase
end

    logic [0:0] write_en_0;
    logic [0:0] write_en_r;
    always@(posedge clk_100M)begin
        write_en_0 <= write_en;
    end
    assign write_en_r = (~write_en_0)&&(write_en);

    assign idle2write = state_c==IDLE &&(write_en_r);
    assign write2read = state_c==WRITE &&(wea && wr_cnt==DEEP_IN-1);
    assign read2done  = (state_c == READ) && rev_done && ~rd_busy && ~out_valid;
    assign done2idle  = state_c==DONE &&(delay_cnt>=16'd39);

    assign wea        = data_in_valid &
                        ((state_c == WRITE) || ((state_c == IDLE) && idle2write));

    always_ff @(posedge clk_100M) begin
        if (reset) wr_cnt <= '0;
        else if (wea) begin                   
            if (wr_cnt == DEEP_IN-1) wr_cnt <= '0;
            else                     wr_cnt <= wr_cnt + 1'b1;
        end else if (state_c == IDLE) wr_cnt <= '0;
    end

    logic out_take ;
    logic slot_free;
    logic last_byte;
    logic rd_issue ;

    assign r_addr    = {r_block_addr, r_offset};                                
    assign out_take  = out_valid & uart_ready;  
    assign slot_free = ~out_valid | out_take;                                   
    assign last_byte = (r_block_addr == DEEP_IN-1) && (r_offset == MULTIPLE-1);
    assign rd_issue  = (state_c == READ) && slot_free && ~rd_busy && ~rev_done;

    always @(posedge clk_100M) begin
        if (reset) begin
            r_block_addr <= 10'd0;
            r_offset     <= 1'b0;
            rd_busy      <= 1'b0;
            out_valid    <= 1'b0;
            out_data     <= 8'd0;
            rev_done     <= 1'b0;
        end else if (state_c != READ) begin
            r_block_addr <= 10'd0;          
            r_offset     <= 1'b0;
            rd_busy      <= 1'b0;
            out_valid    <= 1'b0;
            rev_done     <= 1'b0;
        end else begin
            rd_busy <= rd_issue;            

            if (rd_busy) begin             
                out_data  <= ram_doutb;
                out_valid <= 1'b1;
            end else if (out_take) begin    
                out_valid <= 1'b0;
            end

            if (rd_issue) begin             
                if (last_byte) begin
                    rev_done <= 1'b1;       
                end else if (r_offset == MULTIPLE-1) begin
                    r_offset     <= 1'b0;
                    r_block_addr <= r_block_addr + 1'b1;
                end else begin
                    r_offset <= ~r_offset;
                end
            end
        end
    end

    assign data_out       = out_data;
    assign data_out_valid = out_valid;

    always@(posedge clk_100M)begin
        if(reset)begin
            delay_cnt <= 16'd0;
        end else if(state_c == DONE)begin
            delay_cnt <= delay_cnt + 1'b1;
        end else begin
            delay_cnt <= 16'd0;
        end
    end


    logic interrupt;
    always@(posedge clk_100M)begin
        if(reset)begin
            interrupt <= 1'b0;
        end else begin
            interrupt <= (state_c == READ) && read2done;
        end
    end

    ram2pc ram2pc_inst(
        .clka  (clk_100M           ), // input wire clka
        .wea   (wea                ), // input wire [0 : 0] wea
        .addra ({wr_cnt[9:0], 1'b0}), // input wire [10 : 0] addra
        .dina  (data_in            ), // input wire [15 : 0] dina
        .douta (                   ), // output wire [7 : 0] douta
        .clkb  (clk_100M           ), // input wire clkb
        .web   (1'b0               ), // input wire [0 : 0] web
        .addrb (r_addr             ), // input wire [10 : 0] addrb
        .dinb  (                   ), // input wire [15 : 0] dinb
        .doutb (ram_doutb          )  // output wire [7 : 0] doutb
        );

endmodule
