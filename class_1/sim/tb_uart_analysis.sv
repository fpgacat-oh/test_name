`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name : tb_uart_analysis
// Description : uart_analysis 模块功能仿真测试平台
//
//               激励字节流: FF 55 00 00 00 01 00 00 00 01 02
//
//               覆盖用例:
//                 TEST 1  正确帧头 FF 55 被识别, flag 置 1
//                 TEST 2  帧头之后再进数据, flag 保持锁存
//                 TEST 3  复位有效时 flag 被清零
//                 TEST 4  反序数据 55 FF 不误触发
//
//               说明: DUT 采用同步复位(复位信号在时钟沿采样),
//                     所有激励均在 negedge 驱动, 保证时序干净。
//
//               仿真命令(ModelSim):
//                 vlib work
//                 vlog -sv uart_analysis.sv tb_uart_analysis.sv
//                 vsim -c -do "run -all; quit -f" work.tb_uart_analysis
//////////////////////////////////////////////////////////////////////////////////

module tb_uart_analysis;

    //=========================================================
    // 信号声明
    //=========================================================
    logic         clk_100M         ;
    logic         reset_100M       ;
    logic         uart_en          ;
    logic   [7:0] uart_data        ;
    logic         led_en           ;

    // 待发送的字节流
    logic   [7:0] test_bytes [0:10];

    // flag 的延迟一拍, 用于上升沿检测
    logic         flag_d           ;

    integer       i                ;
    integer       err_cnt          ;

    //=========================================================
    // 100MHz 时钟, 周期 10ns
    //=========================================================
    initial clk_100M = 1'b0;
    always #5 clk_100M = ~clk_100M;

    //=========================================================
    // DUT 例化
    //=========================================================
        uart_analysis u_dut(
            .clk_100M   (clk_100M  ),
            .reset_100M (reset_100M),
            .uart_en    (uart_en   ),
            .uart_data  (uart_data ),
            .led_en     (led_en    )
            );

    //=========================================================
    // 激励任务
    //=========================================================

    // 复位: 高有效, 保持 5 个时钟
    task automatic do_reset();
        reset_100M = 1'b1;
        uart_en    = 1'b0;
        uart_data  = 8'h00;
        repeat (5) @(posedge clk_100M);
        reset_100M = 1'b0;
        @(posedge clk_100M);
    endtask

    // 发送一个字节: uart_en 拉高 1 个时钟周期
    // (模拟 UART 收完一个字节后给出的使能脉冲)
    task automatic send_byte(input logic [7:0] data);
        @(negedge clk_100M);
        uart_data = data;
        uart_en   = 1'b1;
        @(negedge clk_100M);
        uart_en   = 1'b0;
        @(negedge clk_100M);
    endtask

    //=========================================================
    // 监测 / 检查
    //=========================================================

    // 每收到一个字节打印一次内部状态
    // 使用 $strobe, 保证打印的是非阻塞赋值更新后的值
    always @(posedge clk_100M) begin
        if (!reset_100M && uart_en)
            $strobe("[%0t] rx: uart_data=0x%02h -> shift_uart=0x%04h, flag=%b",
        $time, uart_data, u_dut.shift_uart, u_dut.flag);
    end

    // flag 上升沿检测, 只在置起的那一拍提示一次
    always @(posedge clk_100M) begin
        if (reset_100M) flag_d <= 1'b0;
        else            flag_d <= u_dut.flag;
    end

    always @(posedge clk_100M) begin
        if (!reset_100M && u_dut.flag && !flag_d)
            $display("      >>> flag rising edge: header FF 55 detected <<<");
    end

    // 检查子任务: 打印 PASS/FAIL 并累计错误
    task automatic check(input bit cond, input string msg);
        if (cond) begin
            $display("  [PASS] %s", msg);
        end else begin
            $display("  [FAIL] %s", msg);
            err_cnt = err_cnt + 1;
        end
    endtask

    //=========================================================
    // 主激励
    //=========================================================
    initial begin
        // 波形转储 (ModelSim / iverilog 均可识别)
        $dumpfile("tb_uart_analysis.vcd");
        $dumpvars(0, tb_uart_analysis);

        // 字节流初始化
        test_bytes[0]  = 8'hFF;  test_bytes[1]  = 8'h55;
        test_bytes[2]  = 8'h00;  test_bytes[3]  = 8'h00;
        test_bytes[4]  = 8'h00;  test_bytes[5]  = 8'h01;
        test_bytes[6]  = 8'h00;  test_bytes[7]  = 8'h00;
        test_bytes[8]  = 8'h00;  test_bytes[9]  = 8'h01;
        test_bytes[10] = 8'h02;

        err_cnt = 0;

        $display("==================================================");
        $display(" tb_uart_analysis  start");
        $display("==================================================");

        //--------------------------------------------------
        // TEST 1: 正常帧头识别
        //--------------------------------------------------
        $display("");
        $display("--- TEST 1: detect header FF 55 ---");
        do_reset();
        for (i = 0; i < 11; i = i + 1)
            send_byte(test_bytes[i]);
        repeat (3) @(posedge clk_100M);
        check(u_dut.flag === 1'b1, "flag == 1 after FF 55");

        //--------------------------------------------------
        // TEST 2: flag 锁存, 后续数据不改变它
        //--------------------------------------------------
        $display("");
        $display("--- TEST 2: flag is latched ---");
        send_byte(8'hA5);
        send_byte(8'h3C);
        repeat (2) @(posedge clk_100M);
        check(u_dut.flag === 1'b1, "flag stays 1 after more bytes");

        //--------------------------------------------------
        // TEST 3: 复位清零
        //--------------------------------------------------
        $display("");
        $display("--- TEST 3: reset clears flag ---");
        do_reset();
        repeat (2) @(posedge clk_100M);
        check(u_dut.flag === 1'b0, "flag == 0 after reset");
        check(u_dut.shift_uart === 16'h0000, "shift_uart == 0000 after reset");

        //--------------------------------------------------
        // TEST 4: 反序 / 干扰数据不误触发
        //--------------------------------------------------
        $display("");
        $display("--- TEST 4: no false trigger (55 FF, random) ---");
        send_byte(8'h55);
        send_byte(8'hFF);
        send_byte(8'h12);
        send_byte(8'h34);
        repeat (3) @(posedge clk_100M);
        check(u_dut.flag === 1'b0, "flag stays 0 for non-header data");

        //--------------------------------------------------
        // 汇总
        //--------------------------------------------------
        $display("");
        $display("==================================================");
        if (err_cnt == 0)
            $display(" RESULT: ALL PASS");
        else
            $display(" RESULT: %0d CHECK(S) FAILED", err_cnt);

        if (led_en === 1'bz || led_en === 1'bx) begin
            $display(" NOTE: port led_en = %b -> undriven.", led_en);
            $display("       'flag' is not connected to any DUT output.");
        end
        $display("==================================================");

        $finish;
    end

    //=========================================================
    // 超时保护
    //=========================================================
    initial begin
        #100000;
        $display("ERROR: simulation timeout (100us)");
        $finish;
    end

endmodule
