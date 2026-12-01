
`timescale 1ns / 1ps
module uart_tx #(
    parameter        CLK_FREQ     = 50000000, // ʱ��Ƶ��
    parameter        BAUD_RATE    = 115200  , // ������
    parameter          DATA_WIDTH = 8       , // ����λ��
    parameter          STOP_WIDTH = 1       , // ֹͣλ�� 1��2
    parameter          CHACK_TYPE = 0         // 0 ��У�飻1 ��У�飻2 żУ�飻
    )
    (
    input                       clk         ,
    input                       reset       ,

    output reg                  uart_txd    , // ���ڷ���TX

    input                       uart_tx_en  , // ��������ʹ��
    input      [DATA_WIDTH-1:0] uart_tx_data, // ���͵�����
    output reg                  uart_tx_busy  // ���ڷ��ͱ�־
    );

  localparam BAUD_CNT_MAX      = CLK_FREQ  / BAUD_RATE; // ��λ֮ǰ�Ѿ��������,ֻ��Ҫ����һ��
  localparam BAUD_CNT_MAX_HALF = BAUD_CNT_MAX / 2     ; // ��λ֮ǰ�Ѿ��������,ֻ��Ҫ����һ��
  localparam FRAME_END_CNT     = (CHACK_TYPE == 0) ? (DATA_WIDTH + STOP_WIDTH) : (DATA_WIDTH + STOP_WIDTH + 1); // ֡����ʱ��bit_cnt

    reg           [DATA_WIDTH-1:0] uart_tx_data_d1;
    reg           [DATA_WIDTH-1:0] pending_data    ; // pending buffer data
    reg                            pending_valid   ; // pending buffer valid
    reg                            tx_flag        ;
    reg [$clog2(BAUD_CNT_MAX)-1:0] baud_cnt       ; // ʹ��$clog2�����Զ�������Сλ�����ú����ᱻ�ۺϳ���λ��·
    reg                      [3:0] bit_cnt        ;

/*--------------------------------------------------*\
        latch "uart_tx_data" signal
\*--------------------------------------------------*/
always @(posedge clk) begin
    if (reset) begin
        uart_tx_data_d1 <= '0;
        pending_data    <= '0;
        pending_valid   <= 1'b0;
    end else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == FRAME_END_CNT && pending_valid) begin
        uart_tx_data_d1 <= pending_data;
        pending_valid   <= 1'b0;
    end else if (baud_cnt == BAUD_CNT_MAX && bit_cnt <= DATA_WIDTH - 1) begin
        uart_tx_data_d1 <= uart_tx_data_d1 >> 1;
    end else if (uart_tx_en) begin
        if (~tx_flag)
            uart_tx_data_d1 <= uart_tx_data;
        else if (~pending_valid) begin
            pending_data  <= uart_tx_data;
            pending_valid <= 1'b1;
        end
    end
end

/*--------------------------------------------------*\
            cnt signals
\*--------------------------------------------------*/
always @(posedge clk) begin
    if (reset)
        baud_cnt <= 0;
    else if (~tx_flag || baud_cnt == BAUD_CNT_MAX)
        baud_cnt <= 0;
    else if (tx_flag)
        baud_cnt <= baud_cnt + 1'b1;
end

always @(posedge clk) begin
    if (reset)
        bit_cnt <= 4'd0;
    else if (~tx_flag)
        bit_cnt <= 4'd0;
    else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == FRAME_END_CNT && pending_valid)
        bit_cnt <= 4'd0;
    else if (baud_cnt == BAUD_CNT_MAX)
        bit_cnt <= bit_cnt + 1'b1;
    else
        bit_cnt <= bit_cnt;
end

/*--------------------------------------------------*\
          generate...if...
\*--------------------------------------------------*/
generate                          //������C����������������룬��CHACK_TYPEΪ0��ʱ��ֻ��ִ��80~96�У�
  if (CHACK_TYPE == 0) begin    //�������ִ��벻�ᱻִ�У������ᱻ�ۺϳɵ�·

    always @(posedge clk) begin
        if (reset)
            tx_flag <= 1'b0;
        else if (bit_cnt == DATA_WIDTH + STOP_WIDTH && baud_cnt == BAUD_CNT_MAX && ~pending_valid)
            tx_flag <= 1'b0;
        else if (uart_tx_en || pending_valid)
            tx_flag <= 1'b1;
    end

    always @(posedge clk) begin
        if (reset)
            uart_txd <= 1'b1;                          //����״̬
        else if (uart_tx_en && ~tx_flag)
            uart_txd <= 1'b0;
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == DATA_WIDTH + STOP_WIDTH && pending_valid)
            uart_txd <= 1'b0;                          //������ʼλ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt <= DATA_WIDTH - 1)
            uart_txd <= uart_tx_data_d1[0];         //��������λ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt >= DATA_WIDTH && bit_cnt <= DATA_WIDTH + STOP_WIDTH - 1)
            uart_txd <= 1'b1;                          //����ֹͣλ
    end

  end else if (CHACK_TYPE == 1) begin
    reg tx_chack;

    always @(posedge clk) begin
        if (reset)
            tx_chack <= 1'b0;
        else if (bit_cnt == DATA_WIDTH + 2)
            tx_chack <= 1'b0;
        else if (bit_cnt <= DATA_WIDTH - 1 && baud_cnt == BAUD_CNT_MAX_HALF)
            tx_chack <= tx_chack ^ uart_tx_data_d1[0];
    end

    always @(posedge clk) begin
        if (reset)
            tx_flag <= 1'b0;
        else if (bit_cnt == FRAME_END_CNT && baud_cnt == BAUD_CNT_MAX && ~pending_valid)
            tx_flag <= 1'b0;
        else if (uart_tx_en || pending_valid)
            tx_flag <= 1'b1;
    end

    always @(posedge clk) begin
        if (reset)
            uart_txd <= 1'b1;                          //����״̬
        else if (~tx_flag && uart_tx_en)
            uart_txd <= 1'b0;                          //������ʼλ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == FRAME_END_CNT && pending_valid)
            uart_txd <= 1'b0;                          // ��������ʼλ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt <= DATA_WIDTH - 1)
            uart_txd <= uart_tx_data_d1[0];          //��������λ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == DATA_WIDTH)
            uart_txd <= ~tx_chack;                    //����У��λ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt >= DATA_WIDTH + 1 && bit_cnt <= DATA_WIDTH + STOP_WIDTH)
            uart_txd <= 1'b1;                          //����ֹͣλ
    end

  end else if (CHACK_TYPE == 2) begin
    reg tx_chack;

    always @(posedge clk) begin
        if (reset)
            tx_chack <= 1'b0;
        else if (bit_cnt == DATA_WIDTH + 2)
            tx_chack <= 1'b0;
        else if (bit_cnt <= DATA_WIDTH - 1 && baud_cnt == BAUD_CNT_MAX_HALF)
            tx_chack <= tx_chack ^ uart_tx_data_d1[0];
    end

    always @(posedge clk) begin
        if (reset)
            tx_flag <= 1'b0;
        else if (bit_cnt == FRAME_END_CNT && baud_cnt == BAUD_CNT_MAX && ~pending_valid)
            tx_flag <= 1'b0;
        else if (uart_tx_en || pending_valid)
            tx_flag <= 1'b1;
    end

    always @(posedge clk) begin
        if (reset)
            uart_txd <= 1'b1;                          //����״̬
        else if (~tx_flag && uart_tx_en)
            uart_txd <= 1'b0;                          //������ʼλ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == FRAME_END_CNT && pending_valid)
            uart_txd <= 1'b0;                          // ��������ʼλ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt <= DATA_WIDTH - 1)
            uart_txd <= uart_tx_data_d1[0];          //��������λ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt == DATA_WIDTH)
            uart_txd <= tx_chack;                    //����У��λ
        else if (baud_cnt == BAUD_CNT_MAX && bit_cnt >= DATA_WIDTH + 1 && bit_cnt <= DATA_WIDTH + STOP_WIDTH )
            uart_txd <= 1'b1;                         //����ֹͣλ
    end
  end
endgenerate

// 组合输出：busy 与内部状态 tx_flag 同拍。
// 原实现用 always @(posedge clk) uart_tx_busy <= tx_flag 会晚一拍，
// 连续发送时上层用 ~busy 判断空闲会错过起始位插入时机，导致丢字节/错位。
assign uart_tx_busy = tx_flag;

endmodule
