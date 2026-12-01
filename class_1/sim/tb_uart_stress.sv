`timescale 1ns / 1ps
// ============================================================================
//  UART TX -> RX 直连回环压力测试（loop-back stress test）
//
//  目的：
//    1) TX 连续、背靠背发送大量数据（不同数据模式）
//    2) txd 与 rxd 直连，RX 接收
//    3) 逐字节比对，确认 RX 收到的数据与 TX 发送的数据完全一致
//    4) 统计 RX 的 uart_rx_en 脉冲数，确认无多收/漏收
//
//  驱动方式（规范握手）：
//    - 等 busy==0（空闲）后，在下一个上升沿给出单拍 uart_tx_en 脉冲
//    - 该写法和 uart_tx 的 "~tx_flag && uart_tx_en 锁存" 语义匹配
//
//  数据模式：
//    PAT_INC    0x00,0x01,...,0xFF   256 字节（覆盖全部字节值）
//    PAT_ZERO   全 0x00               64 字节
//    PAT_ONES   全 0xFF               64 字节
//    PAT_TOGGLE 0x55/0xAA 交替       128 字节（每比特翻转，最大跳变率）
//    PAT_PRBS   PRBS-8 伪随机        256 字节
//    PAT_RAND   $random 随机         128 字节
// ============================================================================
module tb_uart_stress;

  localparam CLK_FREQ   = 100_000_000;   // 与工程 tb_trans 一致
  localparam BAUD_RATE  = 115200;
  localparam DATA_WIDTH = 8;
  localparam STOP_WIDTH = 1;
  localparam CHACK_TYPE = 0;

  // ---------------- clock / reset ----------------
  logic clk = 1'b0;
  always #5 clk = ~clk;                     // 100 MHz, 10 ns

  logic reset;
  logic txd;                                // TX 输出，直连 RX 输入
  logic tx_en;
  logic [7:0] tx_data;
  logic busy;
  logic rx_en;
  logic [7:0] rx_data;

  // ---------------- DUT : TX 直连 RX ----------------
  uart_tx #(
      .CLK_FREQ   (CLK_FREQ  ),
      .BAUD_RATE  (BAUD_RATE ),
      .DATA_WIDTH (DATA_WIDTH),
      .STOP_WIDTH (STOP_WIDTH),
      .CHACK_TYPE (CHACK_TYPE)
  ) u_tx (
      .clk          (clk     ),
      .reset        (reset   ),
      .uart_txd     (txd     ),
      .uart_tx_en   (tx_en   ),
      .uart_tx_data (tx_data ),
      .uart_tx_busy (busy    )
  );

  uart_rx #(
      .CLK_FREQ   (CLK_FREQ  ),
      .BAUD_RATE  (BAUD_RATE ),
      .DATA_WIDTH (DATA_WIDTH),
      .STOP_WIDTH (STOP_WIDTH),
      .CHACK_TYPE (CHACK_TYPE)
  ) u_rx (
      .clk          (clk     ),
      .reset        (reset   ),
      .uart_rxd     (txd     ),
      .uart_rx_en   (rx_en   ),
      .uart_rx_data (rx_data )
  );

  // ---------------- 参考队列 / 接收队列 ----------------
  logic [7:0] ref_q[$];                     // TX 应发送的字节
  logic [7:0] rx_q[$];                      // RX 实际收到的字节
  int  total_sent  = 0;
  int  total_err   = 0;
  int  rx_en_pulse = 0;                     // uart_rx_en 上升沿计数
  logic rx_en_d    = 0;
  int  rx_en_overlap = 0;                   // 检查 rx_en 是否连拍（不应发生）

  // ---------------- 接收采集：每个 rx_en 有效沿取一次数据 ----------------
  always @(posedge clk) begin
    rx_en_d <= rx_en;
    if (!reset && rx_en === 1'b1) begin
      if (rx_en_d === 1'b1) rx_en_overlap++;   // 连续两拍都有效 = 异常
      rx_q.push_back(rx_data);
      rx_en_pulse++;
    end
  end

  // ---------------- 规范握手：发送单字节 ----------------
  task send_byte(input [7:0] d);
    begin
      @(posedge clk iff (busy === 1'b0));   // 等空闲
      tx_data <= d;
      tx_en   <= 1'b1;                      // 单拍使能脉冲
      @(posedge clk);
      tx_en   <= 1'b0;
    end
  endtask

  // ---------------- 发送一组数据，并压入参考队列 ----------------
  task send_pattern(input int n, input int mode, input string name);
    logic [7:0] d;
    logic [7:0] lfsr;
    begin
      lfsr = 8'h5A;
      $display("--- 发送模式: %s (%0d 字节) ---", name, n);
      for (int i = 0; i < n; i++) begin
        case (mode)
          0: d = i[7:0];                                   // 递增 0..255
          1: d = 8'h00;                                    // 全 0
          2: d = 8'hFF;                                    // 全 1
          3: d = (i[0]) ? 8'h55 : 8'hAA;                   // 0x55/0xAA 交替
          4: begin                                         // PRBS-8 (x^8+x^6+x^5+x^4+1)
               d = lfsr;
               lfsr = {lfsr[6:0], lfsr[7]^lfsr[5]^lfsr[4]^lfsr[3]};
             end
          default: d = $unsigned($random) & 8'hFF;         // 随机
        endcase
        ref_q.push_back(d);
        send_byte(d);
      end
    end
  endtask

  // ---------------- 主流程 ----------------
  initial begin
    reset   = 1'b1;
    tx_en   = 1'b0;
    tx_data = 8'd0;
    repeat (30) @(posedge clk);
    reset = 1'b0;
    repeat (10) @(posedge clk);             // 给 RX 同步器稳定时间

    $display("================ UART loop-back stress test start ================");

    send_pattern(256, 0, "递增 0x00..0xFF");
    send_pattern(64,  1, "全 0x00");
    send_pattern(64,  2, "全 0xFF");
    send_pattern(128, 3, "0x55/0xAA 交替");
    send_pattern(256, 4, "PRBS-8");
    send_pattern(128, 5, "随机");

    total_sent = ref_q.size();

    // 等待所有字节被 RX 收齐（最后一帧还需约 10 bit 时间）
    repeat (20000) @(posedge clk);

    // ---------------- 逐字节比对 ----------------
    total_err = 0;
    for (int i = 0; i < total_sent; i++) begin
      if (i >= rx_q.size()) begin
        total_err++;
        if (total_err <= 20)
          $display("[ERR] byte %0d 丢失 (未收到)", i);
      end else if (rx_q[i] !== ref_q[i]) begin
        total_err++;
        if (total_err <= 20)
          $display("[ERR] byte %0d: 发送=%02h 接收=%02h", i, ref_q[i], rx_q[i]);
      end
    end
    if (rx_q.size() > total_sent)
      $display("[WARN] 多收了 %0d 个字节", rx_q.size() - total_sent);

    $display("================ STRESS TEST SUMMARY ================");
    $display("发送字节数      : %0d", total_sent);
    $display("接收字节数      : %0d", rx_q.size());
    $display("rx_en 脉冲数    : %0d", rx_en_pulse);
    $display("rx_en 连拍异常  : %0d", rx_en_overlap);
    $display("比对错误数      : %0d", total_err);
    if (total_err == 0 && rx_q.size() == total_sent && rx_en_pulse == total_sent)
      $display("结果            : PASS  (收发一致)");
    else
      $display("结果            : FAIL");
    $display("===================================================");
    $finish;
  end

endmodule
