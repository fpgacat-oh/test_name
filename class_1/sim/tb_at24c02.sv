`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  tb_at24c02.sv  --  I2C(AT24C02) 读写全链路自检 testbench
//
//  ⚠ 运行期输出 (所有 $display / 断言名) 一律用英文:
//     ModelSim 控制台 + Windows 代码页 936 下中文会乱码。中文只放注释。
//
//  被测对象 (三个实例, 各管一类测试):
//    u_top   : at24c02_top  事务控制器 + 芯片, 走高层"一次读写事务"接口
//              (TWR 缩短为 200us 加速仿真, 协议语义不变)
//    u_raw   : i2c_master + at24c02_model 裸机, 走字节级接口
//              用于: 逐字节演示 / 器件地址不匹配 / tWR 内 NACK / 总线时序测量
//    u_real  : at24c02_top  TWR = 真实 5ms, 验证 ACK 轮询真的等到了写周期结束
//
//  测试清单:
//    T0  总线空闲电平 (开漏 + 上拉)
//    T1  裸机字节级: 单字节写 + 随机读 + 顺序读 (同时录波形)
//    T2  高层: 单字节写 -> 读回
//    T3  高层: 页写 8 字节 -> 读回
//    T4  高层: 页写跨页回绕 (从页内第 6 字节写 8 个, 应回绕覆盖页首)
//    T5  高层: 顺序读 12 字节 (跨页, 地址自动递增)
//    T6  高层: 读地址指针全 8 位回绕 (0xFE -> 0x00)
//    T7  器件地址不匹配 -> 从机 NACK, 控制器报 err 并正确收尾
//    T8  tWR 写周期内所有命令被 NACK; 写周期过后恢复 ACK
//    T9  真实 5ms tWR: ACK 轮询等到写周期结束才返回 done
//    T10 总线时序: SCL 周期/占空比 / START-STOP 配对
//=============================================================================
module tb_at24c02;

    // =========================================================================
    //  时钟 / 复位 / 通用
    // =========================================================================
    localparam real TCLK      = 10.0       ; // 100 MHz -> 10ns
    localparam integer CLK_HZ = 100_000_000;

    logic clk = 1'b0;
    always #(TCLK/2.0) clk = ~clk;

    logic   rst_n = 1'b0;

    integer errors = 0   ;
    integer k, i;

    task automatic chk(input bit cond, input string name);
        if (cond) $display("  [PASS] %0s", name);
        else begin $display("  [FAIL] %0s", name); errors = errors + 1; end
    endtask

    task automatic summary;
        $display("");
        if (errors == 0)
            $display("================= ALL TESTS PASSED =================");
        else
            $display("================= %0d FAILURE(S) =================", errors);
    endtask

    // watchdog: 防止时序 bug 导致仿真挂死
    initial begin
        #200ms;
        $display("  [FAIL] WATCHDOG TIMEOUT (>200ms)");
        errors = errors + 1;
        summary;
        $finish;
    end

    // =========================================================================
    //  DUT 1: 高层事务  (u_top)
    // =========================================================================
    logic       t_start, t_op                    ;
    logic [7:0] t_word_addr                      ;
    logic [8:0] t_len                            ;
    logic [7:0] t_wr_data                        ;
    logic       t_wr_valid, t_wr_ready           ;
    logic [7:0] t_rd_data                        ;
    logic       t_rd_valid, t_busy, t_done, t_err;
    logic [7:0] t_dbg_addr, t_chip_data          ;
    logic       t_chip_wr_busy, t_chip_addr_ack  ;
    wire        t_scl, t_sda                     ;

    // 写数据流 / 读结果缓冲
    logic [7:0] g_wbuf                    [0:255];
    logic [7:0] g_rbuf                    [0:255];
    integer g_widx = 0, g_wlen = 0, g_ridx = 0;

    assign t_wr_data  = g_wbuf[g_widx];
    assign t_wr_valid = (g_widx < g_wlen);

    always @(posedge clk) if (rst_n && t_wr_ready && t_wr_valid) g_widx <= g_widx + 1;
    always @(posedge clk) if (rst_n && t_rd_valid) begin
            g_rbuf[g_ridx] <= t_rd_data;
        g_ridx <= g_ridx + 1;
    end

    at24c02_top #(
        .CLK_HZ        (CLK_HZ ),
        .SCL_HZ        (100_000),
        .DEV_ADDR      (7'h50  ),
        .TWR_NS        (200_000), // 200us (真实 5ms, 这里为加速仿真)
        .INIT_MODE     (0      ),
        .POLL_DELAY_NS (20_000 ),
        .POLL_MAX      (100    )
        )
        u_top(
            .clk           (clk            ),
            .rst_n         (rst_n          ),
            .start         (t_start        ),
            .op            (t_op           ),
            .word_addr     (t_word_addr    ),
            .len           (t_len          ),
            .wr_data       (t_wr_data      ),
            .wr_valid      (t_wr_valid     ),
            .wr_ready      (t_wr_ready     ),
            .rd_data       (t_rd_data      ),
            .rd_valid      (t_rd_valid     ),
            .busy          (t_busy         ),
            .done          (t_done         ),
            .err           (t_err          ),
            .dbg_addr      (t_dbg_addr     ),
            .chip_mem_data (t_chip_data    ),
            .chip_wr_busy  (t_chip_wr_busy ),
            .chip_addr_ack (t_chip_addr_ack),
            .scl           (t_scl          ),
            .sda           (t_sda          )
            );

    // =========================================================================
    //  DUT 2: 裸机字节级 (u_raw = i2c_master + at24c02_model)
    // =========================================================================
    logic       r_req, r_start, r_stop, r_stop_only, r_rd, r_ack_out;
    logic [7:0] r_din, r_dout                                       ;
    logic       r_ack_rx, r_busy, r_done, r_err                     ;
    wire        r_scl, r_sda                                        ;

    logic [7:0] r_dbg_addr, r_chip_data                             ;
    logic       r_chip_wr_busy, r_chip_addr_ack                     ;

    // 裸机总线必须自己加上拉 (顶层内部的上拉只覆盖 u_top 那两根线)
    pullup (r_scl);
    pullup (r_sda);

    i2c_master #(
        .CLK_HZ        (CLK_HZ   ),
        .SCL_HZ        (100_000  ),
        .STRETCH_TO_NS (2_000_000)
        )
        u_raw(
            .clk       (clk        ),
            .rst_n     (rst_n      ),
            .req       (r_req      ),
            .gen_start (r_start    ),
            .gen_stop  (r_stop     ),
            .stop_only (r_stop_only),
            .rd        (r_rd       ),
            .ack_out   (r_ack_out  ),
            .din       (r_din      ),
            .dout      (r_dout     ),
            .ack_rx    (r_ack_rx   ),
            .busy      (r_busy     ),
            .done      (r_done     ),
            .err       (r_err      ),
            .scl       (r_scl      ),
            .sda       (r_sda      )
            );

    at24c02_model #(
        .CLK_HZ    (CLK_HZ ),
        .DEV_ADDR  (7'h50  ),
        .TWR_NS    (300_000), // 300us
        .INIT_MODE (0      )
        )
        u_raw_chip(
            .clk      (clk            ),
            .rst_n    (rst_n          ),
            .scl      (r_scl          ),
            .sda      (r_sda          ),
            .dbg_addr (r_dbg_addr     ),
            .dbg_data (r_chip_data    ),
            .wr_busy  (r_chip_wr_busy ),
            .addr_ack (r_chip_addr_ack)
            );

    // =========================================================================
    //  DUT 3: 真实 5ms tWR  (u_real)
    // =========================================================================
    logic       rl_start, rl_op                      ;
    logic [7:0] rl_word_addr                         ;
    logic [8:0] rl_len                               ;
    logic [7:0] rl_wr_data                           ;
    logic       rl_wr_valid, rl_wr_ready             ;
    logic [7:0] rl_rd_data                           ;
    logic       rl_rd_valid, rl_busy, rl_done, rl_err;
    logic [7:0] rl_dbg_addr, rl_chip_data            ;
    logic       rl_chip_wr_busy, rl_chip_addr_ack    ;
    wire        rl_scl, rl_sda                       ;

    assign rl_wr_valid = 1'b1;  // 只写 1 个字节, 数据恒有效即可
    assign rl_wr_data  = 8'h77;

    at24c02_top #(
        .CLK_HZ        (CLK_HZ   ),
        .SCL_HZ        (100_000  ),
        .DEV_ADDR      (7'h50    ),
        .TWR_NS        (5_000_000), // 真实 AT24C02 写周期
        .INIT_MODE     (0        ),
        .POLL_DELAY_NS (500_000  ),
        .POLL_MAX      (30       )
        )
        u_real(
            .clk           (clk             ),
            .rst_n         (rst_n           ),
            .start         (rl_start        ),
            .op            (rl_op           ),
            .word_addr     (rl_word_addr    ),
            .len           (rl_len          ),
            .wr_data       (rl_wr_data      ),
            .wr_valid      (rl_wr_valid     ),
            .wr_ready      (rl_wr_ready     ),
            .rd_data       (rl_rd_data      ),
            .rd_valid      (rl_rd_valid     ),
            .busy          (rl_busy         ),
            .done          (rl_done         ),
            .err           (rl_err          ),
            .dbg_addr      (rl_dbg_addr     ),
            .chip_mem_data (rl_chip_data    ),
            .chip_wr_busy  (rl_chip_wr_busy ),
            .chip_addr_ack (rl_chip_addr_ack),
            .scl           (rl_scl          ),
            .sda           (rl_sda          )
            );

    // =========================================================================
    //  总线监视: SCL 周期 / 高低电平 / START-STOP 计数 (测 u_top 的总线)
    // =========================================================================
    real    t_prev_rise = 0.0;
    real    t_rise      = 0.0;
    integer n_rise = 0;

    real    per_min = 1.0e9, per_max = 0.0;
    real    hi_min  = 1.0e9, hi_max  = 0.0;
    real    per_val, hi_val;

    integer n_start_cnt = 0, n_stop_cnt = 0;
    integer n_xact      = 0                ; // 成功完成的高层事务数 (每个必然以一个 STOP 收尾)

    always @(posedge t_scl) begin
        if (n_rise > 0) begin
            // $realtime 的单位 = timescale 时间单位 = 1ns, 所以这里是 ns
            per_val = $realtime - t_prev_rise;
            if (per_val > 9000.0 && per_val < 12000.0) begin   // 只收 9~12us 的真实 SCL 周期
                if (per_val < per_min) per_min = per_val;
                if (per_val > per_max) per_max = per_val;
            end
        end
        t_prev_rise = $realtime;
        t_rise      = $realtime;
        n_rise      = n_rise + 1;
    end

    always @(negedge t_scl) begin
        hi_val = $realtime - t_rise;                           // ns
        if (hi_val > 3000.0 && hi_val < 9000.0) begin          // 只收 3~9us 的真实高电平期
            if (hi_val < hi_min) hi_min = hi_val;
            if (hi_val > hi_max) hi_max = hi_val;
        end
    end

    // SCL 高电平期间 SDA 跳变 = START / STOP
    always @(negedge t_sda) if (t_scl === 1'b1) n_start_cnt = n_start_cnt + 1;
    always @(posedge t_sda) if (t_scl === 1'b1) n_stop_cnt  = n_stop_cnt  + 1;

    // =========================================================================
    //  参考模型: 影子存储体 (TB 自己维护的"应该是什么")
    // =========================================================================
    logic [7:0] shadow [0:255];
    initial for (i = 0; i < 256; i = i + 1) shadow[i] = i[7:0];

    // 共享总线的"错误地址控制器": 找 7'h51, 而芯片是 7'h50 -> 必然 NACK
    logic       b_start, b_op                                ;
    logic [7:0] b_word_addr                                  ;
    logic [8:0] b_len                                        ;
    logic       b_wr_ready, b_rd_valid, b_busy, b_done, b_err;
    logic [7:0] b_rd_data                                    ;

    at24c02_ctrl #(
        .CLK_HZ        (CLK_HZ ),
        .SCL_HZ        (100_000),
        .DEV_ADDR      (7'h51  ), // <-- 故意错
        .POLL_DELAY_NS (20_000 ),
        .POLL_MAX      (100    )
        )
        u_bad_ctrl(
            .clk       (clk        ),
            .rst_n     (rst_n      ),
            .start     (b_start    ),
            .op        (b_op       ),
            .word_addr (b_word_addr),
            .len       (b_len      ),
            .wr_data   (8'h00      ),
            .wr_valid  (1'b0       ),
            .wr_ready  (b_wr_ready ),
            .rd_data   (b_rd_data  ),
            .rd_valid  (b_rd_valid ),
            .busy      (b_busy     ),
            .done      (b_done     ),
            .err       (b_err      ),
            .scl       (r_scl      ), // 共享 u_raw 的总线 (u_raw 空闲时是纯高阻)
            .sda       (r_sda      )
            );

    // =========================================================================
    //  任务: 高层事务
    // =========================================================================
    task automatic top_xact(input bit is_rd, input bit [7:0] addr, input int n, output bit ok);
        begin
            g_wlen      = is_rd ? 0 : n;
            g_widx      = 0;
            g_ridx      = 0;
            t_word_addr = addr;
            t_op        = is_rd;
            t_len       = n[8:0];
            @(negedge clk);
            t_start = 1'b1;
            @(negedge clk);
            t_start = 1'b0;
            while (!t_done) @(negedge clk);
            ok = ~t_err;
            if (ok) n_xact = n_xact + 1;
            @(negedge clk);
        end
    endtask

    // =========================================================================
    //  任务: 裸机字节级操作
    // =========================================================================
    task automatic raw_op(
        input  bit       gs,       // gen_start
        input  bit       is_rd,    // 1 = 读字节
        input  bit       gst,      // gen_stop
        input  bit [7:0] d,
        input  bit       ackbit,   // 读字节时主机发的应答: 0=ACK 1=NACK
        output bit       nack,     // 写字节时收到的应答: 0=ACK 1=NACK
        output bit [7:0] val
    );
        begin
            @(negedge clk);
            r_req       = 1'b1;
            r_start     = gs;
            r_rd        = is_rd;
            r_stop      = gst;
            r_stop_only = 1'b0;
            r_ack_out   = ackbit;
            r_din       = d;
            @(negedge clk);
            r_req = 1'b0;
            while (!r_done) @(negedge clk);
            nack = r_ack_rx;
            val  = r_dout;
            @(negedge clk);
        end
    endtask

    // =========================================================================
    //  任务: 裸机 "只发 STOP"  (出错/放弃时收尾)
    // =========================================================================
    task automatic raw_stop;
        begin
            @(negedge clk);
            r_req       = 1'b1;
            r_stop_only = 1'b1;
            @(negedge clk);
            r_req       = 1'b0;
            r_stop_only = 1'b0;
            while (!r_done) @(negedge clk);
            @(negedge clk);
        end
    endtask

    // =========================================================================
    //  任务: 裸机 "随机读 N 字节" (S+W, 字地址, Sr+R, 读 N 个)
    // =========================================================================
    logic [7:0] got_rd [0:255];

    task automatic raw_rand_read(input bit [7:0] addr, input int n);
        bit       nk;
        bit [7:0] v;
        begin
            raw_op(1'b1, 1'b0, 1'b0, 8'hA0, 1'b1, nk, v);   // S + addr+W
            raw_op(1'b0, 1'b0, 1'b0, addr, 1'b1, nk, v);    // 字地址
            raw_op(1'b1, 1'b0, 1'b0, 8'hA1, 1'b1, nk, v);   // Sr + addr+R
            for (k = 0; k < n; k = k + 1) begin
                raw_op(1'b0, 1'b1, (k == n-1), 8'h00, (k == n-1), nk, v);
                got_rd[k] = v;
            end
        end
    endtask

    // 读裸机芯片内部存储体 (经 dbg 端口, 先调 raw_dbg_set)
    logic [7:0] raw_dbg_val;

    task automatic raw_dbg_set(input bit [7:0] a);
        begin
            r_dbg_addr = a;
            @(negedge clk);
            raw_dbg_val = r_chip_data;
        end
    endtask

    // =========================================================================
    //  测试序列
    // =========================================================================
    bit       tb_nk;
    bit [7:0] tb_val;
    bit       ok;
    logic all_ok;

    initial begin
        // ---- init ----
        t_start = 0; t_op = 0; t_word_addr = 0; t_len = 0; t_dbg_addr = 0;
        r_req = 0; r_start = 0; r_stop = 0; r_stop_only = 0; r_rd = 0;
        r_ack_out = 1; r_din = 0; r_dbg_addr = 0;
        rl_start = 0; rl_op = 0; rl_word_addr = 0; rl_len = 0; rl_dbg_addr = 0;
        b_start = 0; b_op = 0; b_word_addr = 0; b_len = 0;
        g_wlen = 0; g_widx = 0; g_ridx = 0;

        $dumpfile("i2c_bus.vcd");
        $dumpvars(0, tb_at24c02.u_raw);
        $dumpvars(0, tb_at24c02.u_raw_chip);
        $dumpoff;

        rst_n = 1'b0;
        repeat (20) @(negedge clk);
        rst_n = 1'b1;
        repeat (20) @(negedge clk);

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T0  bus idle level (open-drain + pull-up) ===");
        chk(t_scl === 1'b1 && t_sda === 1'b1,
            "T0.1 u_top : SCL/SDA both HIGH when idle (pull-up works)");
        chk(r_scl === 1'b1 && r_sda === 1'b1,
            "T0.2 u_raw : SCL/SDA both HIGH when idle");

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T1  raw byte-level: byte write + random read + seq read (VCD on) ===");
        $dumpon;
        raw_op(1'b1, 1'b0, 1'b0, 8'hA0, 1'b1, tb_nk, tb_val);
        chk(tb_nk == 1'b0, "T1.1 START + device addr 0xA0 -> slave ACK");
        raw_op(1'b0, 1'b0, 1'b0, 8'h30, 1'b1, tb_nk, tb_val);
        chk(tb_nk == 1'b0, "T1.2 word address 0x30 -> slave ACK");
        raw_op(1'b0, 1'b0, 1'b1, 8'hA5, 1'b1, tb_nk, tb_val);
        chk(tb_nk == 1'b0, "T1.3 data 0xA5 -> slave ACK, then STOP");

        #400us;                                  // > tWR (300us)
        raw_rand_read(8'h30, 1);
        chk(got_rd[0] == 8'hA5, "T1.4 random read at 0x30 gives 0xA5");

        raw_rand_read(8'h30, 3);
        chk(got_rd[0] == 8'hA5, "T1.5 sequential read byte#0 = 0xA5");
        raw_dbg_set(8'h31);
        chk(got_rd[1] == raw_dbg_val, "T1.6 sequential read byte#1 == chip mem[0x31] (auto +1)");
        raw_dbg_set(8'h32);
        chk(got_rd[2] == raw_dbg_val, "T1.7 sequential read byte#2 == chip mem[0x32]");
        $dumpoff;

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T2  top level: single byte write -> read back ===");
        g_wbuf[0] = 8'h5A;
        top_xact(1'b0, 8'h10, 1, ok);
        chk(ok, "T2.1 write transaction done, err = 0");
        shadow[8'h10] = 8'h5A;
        t_dbg_addr = 8'h10; @(negedge clk);
        chk(t_chip_data == 8'h5A, "T2.2 chip internal mem[0x10] == 0x5A");
        top_xact(1'b1, 8'h10, 1, ok);
        chk(ok, "T2.3 read transaction done, err = 0");
        chk(g_rbuf[0] == 8'h5A, "T2.4 read back 0x5A");
        chk(g_ridx == 1, "T2.5 exactly 1 rd_valid pulse issued");

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T3  top level: page write 8 bytes (0x20..0x27) -> read back ===");
        for (i = 0; i < 8; i = i + 1) begin
            g_wbuf[i]       = i[7:0] + 8'hA0;
            shadow[8'h20+i] = g_wbuf[i];
        end
        top_xact(1'b0, 8'h20, 8, ok);
        chk(ok, "T3.1 page write transaction done");
        top_xact(1'b1, 8'h20, 8, ok);
        chk(ok, "T3.2 full page read transaction done");
        all_ok = 1'b1;
        for (i = 0; i < 8; i = i + 1) if (g_rbuf[i] !== shadow[8'h20+i]) all_ok = 1'b0;
        chk(all_ok, "T3.3 all 8 bytes read back correctly");

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T4  top level: page write wraps inside page (start at 0x25) ===");
        //  real AT24C02: in-page offset starts from word addr low 3 bits, 8th byte wraps to page head
        //  B0..B7 land on 0x25,0x26,0x27,0x20,0x21,0x22,0x23,0x24
        for (i = 0; i < 8; i = i + 1) begin
            g_wbuf[i]                     = i[7:0] + 8'hB0;
            shadow[8'h20 + ((5 + i) % 8)] = g_wbuf[i];
        end
        top_xact(1'b0, 8'h25, 8, ok);
        chk(ok, "T4.1 wrapped page write transaction done");
        top_xact(1'b1, 8'h20, 8, ok);
        chk(ok, "T4.2 read back the whole page");
        all_ok = 1'b1;
        for (i = 0; i < 8; i = i + 1) if (g_rbuf[i] !== shadow[8'h20+i]) all_ok = 1'b0;
        chk(all_ok, "T4.3 page wrap positions all correct (B0 at 0x25, B3 back to 0x20)");
        t_dbg_addr = 8'h25; @(negedge clk);
        chk(t_chip_data == 8'hB0, "T4.4 chip mem[0x25] == B0 (wrap start)");
        t_dbg_addr = 8'h20; @(negedge clk);
        chk(t_chip_data == 8'hB3, "T4.5 chip mem[0x20] == B3 (wrap end)");

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T5  top level: sequential read 12 bytes from 0x20 (cross page) ===");
        top_xact(1'b1, 8'h20, 12, ok);
        chk(ok, "T5.1 sequential read transaction done");
        all_ok = 1'b1;
        for (i = 0; i < 12; i = i + 1) if (g_rbuf[i] !== shadow[8'h20+i]) all_ok = 1'b0;
        chk(all_ok, "T5.2 12 bytes all match the reference model");
        $display("       read = %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h",
                 g_rbuf[0], g_rbuf[1], g_rbuf[2], g_rbuf[3],
                 g_rbuf[4], g_rbuf[5], g_rbuf[6], g_rbuf[7],
                 g_rbuf[8], g_rbuf[9], g_rbuf[10], g_rbuf[11]);
        $display("       exp  = %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h",
                 shadow[8'h20], shadow[8'h21], shadow[8'h22], shadow[8'h23],
                 shadow[8'h24], shadow[8'h25], shadow[8'h26], shadow[8'h27],
                 shadow[8'h28], shadow[8'h29], shadow[8'h2A], shadow[8'h2B]);

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T6  top level: read address pointer wraps 0xFF -> 0x00 ===");
        g_wbuf[0] = 8'hAA; top_xact(1'b0, 8'hFE, 1, ok); shadow[8'hFE] = 8'hAA;
        chk(ok, "T6.1 write 0xFE = 0xAA");
        g_wbuf[0] = 8'hBB; top_xact(1'b0, 8'hFF, 1, ok); shadow[8'hFF] = 8'hBB;
        chk(ok, "T6.2 write 0xFF = 0xBB");
        g_wbuf[0] = 8'hCC; top_xact(1'b0, 8'h00, 1, ok); shadow[8'h00] = 8'hCC;
        chk(ok, "T6.3 write 0x00 = 0xCC");
        g_wbuf[0] = 8'hDD; top_xact(1'b0, 8'h01, 1, ok); shadow[8'h01] = 8'hDD;
        chk(ok, "T6.4 write 0x01 = 0xDD");
        top_xact(1'b1, 8'hFE, 4, ok);
        chk(ok, "T6.5 sequential read 4 bytes from 0xFE");
        all_ok = 1'b1;
        for (i = 0; i < 4; i = i + 1) if (g_rbuf[i] !== shadow[8'hFE + i[7:0]]) all_ok = 1'b0;
        chk(all_ok, "T6.6 read back AA BB CC DD (wraps at 0xFF, not at page boundary)");
        $display("       read = %02h %02h %02h %02h",
                 g_rbuf[0], g_rbuf[1], g_rbuf[2], g_rbuf[3]);

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T7  device address mismatch -> NACK + controller err ===");
        raw_op(1'b1, 1'b0, 1'b0, 8'hA2, 1'b1, tb_nk, tb_val);   // 0xA2 = 7'h51
        chk(tb_nk == 1'b1, "T7.1 raw master: wrong device addr 0xA2 is NACKed");
        raw_stop;
        chk(r_scl === 1'b1, "T7.2 STOP issued after error, bus released");

        b_word_addr = 8'h00; b_len = 9'd1; b_op = 1'b1;
        @(negedge clk); b_start = 1'b1;
        @(negedge clk); b_start = 1'b0;
        while (!b_done) @(negedge clk);
        chk(b_err == 1'b1, "T7.3 controller looking for 0x51 reports err");
        @(negedge clk);
        chk(b_busy == 1'b0 && r_scl === 1'b1, "T7.4 controller returns to IDLE, bus released");

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T8  during tWR every command is NACKed ===");
        raw_op(1'b1, 1'b0, 1'b0, 8'hA0, 1'b1, tb_nk, tb_val);
        raw_op(1'b0, 1'b0, 1'b0, 8'h40, 1'b1, tb_nk, tb_val);
        raw_op(1'b0, 1'b0, 1'b1, 8'h11, 1'b1, tb_nk, tb_val);   // write done -> tWR(300us)
        #2us;
        chk(r_chip_wr_busy == 1'b1, "T8.1 chip enters tWR (wr_busy = 1)");
        raw_op(1'b1, 1'b0, 1'b0, 8'hA0, 1'b1, tb_nk, tb_val);
        chk(tb_nk == 1'b1, "T8.2 device addr is NACKed inside tWR");
        raw_op(1'b0, 1'b0, 1'b1, 8'h00, 1'b1, tb_nk, tb_val);   // STOP
        #400us;                                                  // wait tWR over
        chk(r_chip_wr_busy == 1'b0, "T8.3 wr_busy cleared after tWR");
        raw_op(1'b1, 1'b0, 1'b0, 8'hA0, 1'b1, tb_nk, tb_val);
        chk(tb_nk == 1'b0, "T8.4 device addr ACKed again after tWR");
        raw_op(1'b0, 1'b0, 1'b0, 8'h40, 1'b1, tb_nk, tb_val);
        raw_op(1'b1, 1'b0, 1'b0, 8'hA1, 1'b1, tb_nk, tb_val);
        raw_op(1'b0, 1'b1, 1'b1, 8'h00, 1'b1, tb_nk, tb_val);
        chk(tb_val == 8'h11, "T8.5 data written before tWR reads back correctly");

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T9  real 5ms tWR: ACK polling waits for the write cycle ===");
        begin
            real t_w0, t_w1;
            rl_word_addr = 8'h70; rl_len = 9'd1;
            rl_op = 1'b0;                     // write
            @(negedge clk); rl_start = 1'b1;
            @(negedge clk); rl_start = 1'b0;
            t_w0 = $realtime;
            while (!rl_done) @(negedge clk);
            t_w1 = $realtime;
            chk(rl_err == 1'b0, "T9.1 write + polling succeeded, no err");
            $display("       write transaction took %.1f us (real tWR = 5000 us)",
                     (t_w1 - t_w0)/1000.0);
            chk(((t_w1 - t_w0) > 5000000.0) && ((t_w1 - t_w0) < 8000000.0),
                "T9.2 elapsed 5.0~8.0 ms, so it really waited for tWR");
            rl_dbg_addr = 8'h70; @(negedge clk);
            chk(rl_chip_data == 8'h77, "T9.3 chip mem[0x70] == 0x77");

            rl_op = 1'b1;                     // read back
            @(negedge clk); rl_start = 1'b1;
            @(negedge clk); rl_start = 1'b0;
            while (!rl_done) @(negedge clk);
            chk(rl_err == 1'b0, "T9.4 read back transaction succeeded");
            @(negedge clk);
            chk(rl_rd_data == 8'h77, "T9.5 read back 0x77");
        end

        // ---------------------------------------------------------------------
        $display("");
        $display("=== T10 bus timing (u_top, target 100kHz) ===");
        $display("       SCL period : %.3f ~ %.3f us  (expect 10.0 us)", per_min/1000.0, per_max/1000.0);
        $display("       SCL high   : %.3f ~ %.3f us  (expect  5.0 us)", hi_min/1000.0, hi_max/1000.0);
        chk((per_min > 9500.0) && (per_max < 10800.0),
            "T10.1 SCL period 9.5~10.8 us  (100kHz, +-8%)");
        chk((hi_min > 4500.0) && (hi_max < 6000.0),
            "T10.2 SCL high 4.5~6.0 us (~50% duty)");
        chk(n_rise > 300, "T10.3 enough SCL clock pulses generated");
        $display("       START = %0d, STOP = %0d, completed transactions = %0d",
                 n_start_cnt, n_stop_cnt, n_xact);
        $display("       note: a read has 2 STARTs (START + repeated START), so START > STOP is normal");
        chk(n_stop_cnt >= n_xact,
            "T10.4 every completed transaction ends with a STOP (no dangling transaction)");
        chk(t_scl === 1'b1 && t_sda === 1'b1,
            "T10.5 bus is idle (both HIGH) after all transactions");

        // ---------------------------------------------------------------------
        $display("");
        summary;
        $finish;
    end

endmodule
