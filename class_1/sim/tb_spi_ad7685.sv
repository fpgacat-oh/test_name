`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  tb_spi_ad7685.sv  --  SPI 读 AD7685 全链路自检 testbench
//
//  ---------------------------------------------------------------------------
//  三个 DUT 分工   <-- 想看正弦, 直接看 u_sine
//  ---------------------------------------------------------------------------
//    u_sine  [0] 正弦专用: start 复位后**一直为高**, src_sel 恒为 0
//        ==> 它的 data_out 从仿真开始到结束就是「连续循环的正弦」
//            波形里看 u_sine/data_out, 或 tb 顶层的 dout[0]
//    u_scan  [1] 码值扫描 + 斜坡  -- T1 / T2 / T3 / T5
//    u_slow  [2] 慢速 SCK 1.5625 MHz 静态回读 -- T4
//
//  ---------------------------------------------------------------------------
//  ⚠「data_out 看着不像正弦」先读这一段
//  ---------------------------------------------------------------------------
//    data_out **每帧只更新一次**, 不是每个时钟都在变。
//    一帧 = CNV(40ns) + tCONV(1.2us) + 15 个 SCK + 收尾 ≈ 3970 ns,
//    也就是采样率约 252 kHz。正弦只有 10 kHz, 于是:
//         每周期约 25 个采样点, 一个完整正弦要 ~100 us 才画得出来。
//    在波形窗口里若只缩放到几十 ns / 几 us, 看到的只会是阶梯或近似直流 ——
//    **必须把时间轴缩放到 >= 120 us, 才能看到完整正弦。**
//
//  ---------------------------------------------------------------------------
//  验证内容
//  ---------------------------------------------------------------------------
//    T1  SPI 空闲时 SDO 为高阻
//    T2  16 个覆盖性码值图案回读 (SCK 6.25 MHz)
//    T3  一帧结束后 SDO 回到高阻
//    T4  慢速 SCK = 1.5625 MHz 回读
//    T5  斜坡源读回值一帧比一帧大, 且步长恒定
//    T6  正弦源: 控制台打印 ASCII 波形 + 实测频率/幅度/均值, 并写 spi_sine_out.txt
//
//  运行: run_spi_read.bat
//=============================================================================
module tb_spi_ad7685;

    // =========================================================================
    //  时钟 / 复位
    // =========================================================================
    logic clk   = 1'b0;
    logic rst_n = 1'b0;
    always #5 clk = ~clk;                       // 100 MHz

    localparam integer CLK_HZ = 100_000_000;
    localparam integer TCONV  = 1200       ; // 与芯片模型默认值一致
    localparam integer NSMP   = 96         ; // 正弦采集帧数 (96 帧 ≈ 3.8 个周期)

    // =========================================================================
    //  三个 DUT
    //    [0] SCK  6.25 MHz  正弦源    (全程连续读 -> data_out 就是循环正弦)
    //    [1] SCK  6.25 MHz  码值扫描 / 斜坡
    //    [2] SCK 1.5625 MHz 静态      (验证慢速档)
    // =========================================================================
    logic        start [0:2];
    logic  [1:0] ssel  [0:2];
    logic [15:0] code  [0:2];
    logic [15:0] dout  [0:2];
    logic [15:0] chipc [0:2];
    logic        dval  [0:2];
    logic        busy  [0:2];
    logic        cnv   [0:2];
    logic        sck   [0:2];
    logic        sdi   [0:2];
    logic        sdo   [0:2];

    // 注意: 这里刻意**不用 generate 循环**。
    //       ModelSim 的 $dumpvars 不能引用带索引的 generate 实例名
    //       (会报 "Index was omitted for the generate loop"),
    //       用普通实例名才能真正做到"只 dump 指定层次"。
    spi_ad7685_top #(
        .CLK_HZ (CLK_HZ), .SCK_HZ (6_250_000), .TCONV_NS (TCONV), .RAMP_STEP (137)
        )
        u_sine(
            .clk     (clk), .rst_n(rst_n), .start(start[0]), .src_sel(ssel[0]),
            .code_in (code[0]), .data_out(dout[0]), .data_valid(dval[0]      ),
            .busy    (busy[0]), .cnv(cnv[0]), .sck(sck[0]), .sdi(sdi[0]      ),
            .sdo     (sdo[0]), .chip_code(chipc[0]                           )
            );

    spi_ad7685_top #(
        .CLK_HZ    (CLK_HZ), .SCK_HZ (6_250_000), .TCONV_NS (TCONV),
        .RAMP_STEP (1                                             ) // 斜坡步进 1, 一帧内不绕回 65536
        )
        u_scan(
            .clk     (clk), .rst_n(rst_n), .start(start[1]), .src_sel(ssel[1]),
            .code_in (code[1]), .data_out(dout[1]), .data_valid(dval[1]      ),
            .busy    (busy[1]), .cnv(cnv[1]), .sck(sck[1]), .sdi(sdi[1]      ),
            .sdo     (sdo[1]), .chip_code(chipc[1]                           )
            );

    spi_ad7685_top #(
        .CLK_HZ (CLK_HZ), .SCK_HZ (1_562_500), .TCONV_NS (TCONV), .RAMP_STEP (137)
        )
        u_slow(
            .clk     (clk), .rst_n(rst_n), .start(start[2]), .src_sel(ssel[2]),
            .code_in (code[2]), .data_out(dout[2]), .data_valid(dval[2]      ),
            .busy    (busy[2]), .cnv(cnv[2]), .sck(sck[2]), .sdi(sdi[2]      ),
            .sdo     (sdo[2]), .chip_code(chipc[2]                           )
            );

    // =========================================================================
    //  检查工具
    // =========================================================================
    integer errors = 0;
    integer i, k, fd, j;

    task automatic chk(input bit cond, input string name);
        if (cond) $display("  [PASS] %s", name);
        else begin
            $display("  [FAIL] %s", name);
            errors = errors + 1;
        end
    endtask

    // 把 0~65535 画成 48 列 ASCII 柱状图
    task automatic ascii_row(input integer idx, input integer v);
        integer cols;
        begin
            cols = (v * 48) / 65536;
            $write("  %3d %6d |", idx, v);
            for (j = 0; j < cols; j = j + 1) $write(" ");
            $write("*\n");
        end
    endtask

    // =========================================================================
    //  主激励
    // =========================================================================
    logic   [15:0] pat              [0:15];
    logic   [15:0] sbuf         [0:NSMP-1];
    integer        prev, cur, dlt, exp_dlt;
    bit          mono_ok, dlt_ok;

    real         t0, t1, tframe_ns;
    real         sine_per_ns, f_est;
    integer vmin, vmax, vsum, vmean          ;
    integer ncross, per_sum, prev_zc, per_avg;

    initial begin
        $dumpfile("spi_read.vcd");
        // 只 dump 需要的层次: 3 个 DUT 的 32-bit 相位累加器每个时钟都在跳,
        // 全量 dump 会让 VCD 直接涨到几十 MB。
        $dumpvars(0, tb_spi_ad7685.u_sine);
        $dumpvars(0, tb_spi_ad7685.u_scan);
        $dumpvars(0, tb_spi_ad7685.u_slow);
        $dumpvars(1, tb_spi_ad7685);      // tb 顶层只 dump 本层信号

        // ---- 覆盖性码值图案: 含全 0/全 1/最高最低位同时为 1/交替/边界 ----
        pat[0]=16'h0000; pat[1]=16'hFFFF; pat[2]=16'h8001; pat[3]=16'h7FFE;
        pat[4]=16'hAAAA; pat[5]=16'h5555; pat[6]=16'h3C5A; pat[7]=16'hA55A;
        pat[8]=16'h0001; pat[9]=16'h8000; pat[10]=16'h00FF; pat[11]=16'hFF00;
        pat[12]=16'h1234; pat[13]=16'hEDCB; pat[14]=16'h4000; pat[15]=16'hBFFF;

        for (i = 0; i < 3; i = i + 1) begin
            start[i] = 1'b0;
            ssel[i]  = 2'd2;               // 默认静态源
            code[i]  = 16'h0000;
        end

        // >>> DUT0: 正弦源 + 立刻开读, 全程不停 <<<
        ssel[0]  = 2'd0;
        start[0] = 1'b1;

        rst_n = 1'b0;
        repeat (20) @(posedge clk);
        rst_n = 1'b1;
        repeat (10) @(posedge clk);

        // -----------------------------------------------------------------
        $display("");
        $display("=== T1  idle: SDO must be high-Z ===");
        chk(sdo[1] === 1'bz, "T1 idle sdo[1] is high-Z");
        chk(!busy[1],       "T1 idle busy[1] is low");
        chk(cnv[1] === 1'b0 && sck[1] === 1'b0, "T1 idle cnv/sck are low");
        chk(sdi[1] === 1'b1, "T1 idle sdi (chip select) is deasserted");

        // -----------------------------------------------------------------
        $display("");
        $display("=== T2  16 code patterns readback @ SCK 6.25 MHz ===");
        for (k = 0; k < 16; k = k + 1) begin
            code[1]  = pat[k];
            repeat (5) @(posedge clk);
            start[1] = 1'b1;
            @(posedge dval[1]);
            chk(dout[1] === pat[k],
                $sformatf("T2 code=0x%04h read=0x%04h", pat[k], dout[1]));
            start[1] = 1'b0;
            repeat (5) @(posedge clk);
        end

        // -----------------------------------------------------------------
        $display("");
        $display("=== T3  SDO returns to high-Z after a frame ===");
        repeat (40) @(posedge clk);
        chk(sdo[1] === 1'bz, "T3 sdo[1] back to high-Z after frame");
        chk(!busy[1],        "T3 busy[1] cleared");

        // -----------------------------------------------------------------
        $display("");
        $display("=== T4  slow rate SCK = 1.5625 MHz ===");
        for (k = 0; k < 4; k = k + 1) begin
            code[2]  = pat[k];
            repeat (5) @(posedge clk);
            start[2] = 1'b1;
            @(posedge dval[2]);
            chk(dout[2] === pat[k],
                $sformatf("T4 code=0x%04h read=0x%04h", pat[k], dout[2]));
            start[2] = 1'b0;
            repeat (5) @(posedge clk);
        end

        // -----------------------------------------------------------------
        $display("");
        $display("=== T5  ramp source (RAMP_STEP=1): readback must keep increasing ===");
        ssel[1]  = 2'd1;                   // 切到斜坡源
        repeat (5) @(posedge clk);
        start[1] = 1'b1;
        prev     = -1;
        exp_dlt  = -1;
        mono_ok  = 1'b1;
        dlt_ok   = 1'b1;
        for (k = 0; k < 12; k = k + 1) begin
            @(posedge dval[1]);
            cur = int'(dout[1]);
            if (k > 0) begin
                dlt = cur - prev;
                if (cur <= prev) mono_ok = 1'b0;
                if (exp_dlt < 0) exp_dlt = dlt;
                else if (dlt != exp_dlt) dlt_ok = 1'b0;
                $display("  ramp frame%0d = %0d   (step %0d)", k, cur, dlt);
            end else begin
                $display("  ramp frame%0d = %0d", k, cur);
            end
            prev = cur;
        end
        start[1] = 1'b0;
        ssel[1]  = 2'd2;
        chk(mono_ok, "T5 ramp readback strictly increases every frame");
        chk(dlt_ok,  "T5 frame-to-frame step is constant (steady cadence)");

        // -----------------------------------------------------------------
        //  T6: 正弦 —— 这是重点, 控制台直接画出波形
        // -----------------------------------------------------------------
        $display("");
        $display("=== T6  SINE source: data_out is a continuously cycling sine ===");
        $display("  DUT0 (u_sine) 从复位起就一直连续读, 下面是它最近 %0d 帧的 data_out:", NSMP);
        $display("");
        $display("   #    code   |0                                              65535");
        $display("  ---------------------------------------------------------------");

        fd = $fopen("spi_sine_out.txt", "w");
        if (fd == 0) begin
            $display("  [FAIL] cannot open spi_sine_out.txt");
            errors = errors + 1;
        end

        for (k = 0; k < NSMP; k = k + 1) begin
            @(posedge dval[0]);
            if (k == 0)      t0 = $realtime;
            if (k == NSMP-1) t1 = $realtime;
            sbuf[k] = dout[0];
            if (fd != 0) $fwrite(fd, "%0d\n", dout[0]);
            if (k < 56) ascii_row(k, int'(dout[0]));    // 画 56 行 ≈ 2.2 个周期
        end
        if (fd != 0) $fclose(fd);

        // ---- 统计 ----
        vmin = 65535; vmax = 0; vsum = 0;
        for (k = 0; k < NSMP; k = k + 1) begin
            if (int'(sbuf[k]) < vmin) vmin = int'(sbuf[k]);
            if (int'(sbuf[k]) > vmax) vmax = int'(sbuf[k]);
            vsum = vsum + int'(sbuf[k]);
        end
        vmean = vsum / NSMP;

        // 上升过零点 -> 周期
        ncross = 0; per_sum = 0; prev_zc = -1;
        for (k = 1; k < NSMP; k = k + 1) begin
            if (int'(sbuf[k-1]) < 32768 && int'(sbuf[k]) >= 32768) begin
                if (prev_zc >= 0) begin
                    per_sum = per_sum + (k - prev_zc);
                    ncross  = ncross + 1;
                end
                prev_zc = k;
            end
        end
        per_avg     = (ncross > 0) ? (per_sum / ncross) : 0;
        tframe_ns   = (t1 - t0) / (NSMP - 1);                    // 每帧间隔 (ns)
        sine_per_ns = per_avg * tframe_ns;                       // 正弦周期 (ns)
        f_est       = (sine_per_ns > 0.0) ? (1.0e9 / sine_per_ns) : 0.0;

        $display("  ---------------------------------------------------------------");
        $display("  采样 : 每帧 %.0f ns  -> 采样率 %.1f kHz", tframe_ns, 1.0e6 / tframe_ns);
        $display("  正弦 : 周期 %.1f us (%.1f 个采样点/周期), 频率 %.1f Hz (理论 10000.0)",
                 sine_per_ns / 1000.0, sine_per_ns / tframe_ns, f_est);
        $display("         最小 %0d / 最大 %0d / 均值 %0d   (理论 2768 / 62768 / 32768)",
                 vmin, vmax, vmean);
        $display("");
        $display("  >>> 在波形窗口看 u_sine/data_out (或 dout[0]) 时, 请把时间轴缩放到");
        $display("      >= %.0f us, 否则只会看到阶梯状。", (sine_per_ns / 1000.0) * 1.5);

        chk((vmax - vmin) > 55000,              "T6 sine spans near full scale");
        chk(vmean > 31000 && vmean < 34500,     "T6 sine sits at mid-scale 32768");
        chk(ncross >= 3,                        "T6 sine cycles repeatedly (>=3 rising crossings)");
        chk(f_est > 9000.0 && f_est < 11000.0,  "T6 sine frequency ~10 kHz");

        // -----------------------------------------------------------------
        $display("");
        $display("=========================================");
        if (errors == 0) $display("  ALL TESTS PASSED");
        else             $display("  %0d ERROR(S)", errors);
        $display("=========================================");
        $display("");
        $finish;
    end

    // 看门狗
    initial begin
        #20_000_000;
        $display("*** TIMEOUT: simulation did not finish ***");
        $finish;
    end
  parameter CNT_MAX    = 10_0000_0000;
  parameter CLK_FREQ   = 100000000   ;
  parameter BAUD_RATE  = 115200      ;
  parameter DATA_WIDTH = 8           ;
  parameter STOP_WIDTH = 1           ;
  parameter CHACK_TYPE = 0           ;
    logic            [7:0] data_out      ;
    logic                  data_out_valid;
    logic                  write_en      ;
    logic                  uart_txd      ;
    logic [DATA_WIDTH-1:0] uart_tx_data  ;
    logic [DATA_WIDTH-1:0] uart_rx_data  ;
    logic                  uart_rx_en    ;
    logic                  uart_tx_en    ;
    logic                  uart_tx_busy  ;
    uart_dma #(
        .CLK_FREQ   (CLK_FREQ  ),
        .BAUD_RATE  (BAUD_RATE ),
        .DATA_WIDTH (DATA_WIDTH),
        .STOP_WIDTH (STOP_WIDTH),
        .CHACK_TYPE (CHACK_TYPE)
        )
        U3(
            .clk          (clk           ),
            .reset        (~rst_n        ),
            .uart_rxd     (              ),
            .uart_txd     (uart_txd      ),
            .uart_rx_en   (              ),
            .uart_rx_data (              ),
            .uart_tx_en   (data_out_valid),
            .uart_tx_data (data_out      ),
            .uart_tx_busy (uart_tx_busy  )
            );

    initial begin
    write_en = 1'b0;
    #1000;
    write_en = 1'b1;
    end
    trans_pc trans_pc_inst(
        .clk_100M       (clk           ),
        .reset          (~rst_n        ),
        .data_in        (dout[0]       ),
        .data_in_valid  (dval[0]       ),
        .data_out       (data_out      ),
        .data_out_valid (data_out_valid),
        .write_en       (write_en      ),
        .uart_ready     (~uart_tx_busy )
        );

endmodule

`default_nettype wire
