`timescale 1ns/1ps
`default_nettype none
//=============================================================================
//  at24c02_top.sv  --  FPGA(I2C 主机 + 事务控制器) + AT24C02 芯片模型 一体顶层
//
//  用途:
//    (1) 仿真: 一条命令跑通 "I2C 写 -> 读回" 全链路, 无需外部激励
//    (2) 上板: 把 scl/sda 引到 FPGA 引脚, 接到真实 AT24C02 上。
//        此时把 SIM_PULLUP 设为 0 (板上必须已有 4.7k 上拉电阻)。
//
//  ---------------------------------------------------------------------------
//  数据通路
//  ---------------------------------------------------------------------------
//    用户命令 ---> at24c02_ctrl ---> i2c_master ---+--- scl/sda ---+--> at24c02_model
//                                                   (开漏 + 上拉)   |
//                    rd_data / rd_valid / done / err <----------------+
//
//  ⚠ 上拉电阻
//  ---------------------------------------------------------------------------
//    I2C 的两根线都是开漏, 必须有上拉才能出现高电平。
//    本模块内部用 Verilog 的 pullup 原语模拟上拉, 该段被
//    "synopsys translate_off / translate_on" 包住 —— 综合工具会整段忽略,
//    所以 RTL 部分 100% 可综合。
//    真实板子上 MUST 外接上拉电阻 (100kHz 用 4.7k), 仿真里的 pullup 只是替身。
//=============================================================================
module at24c02_top #(
    // ---------------- 时钟 / 速率 ----------------
    parameter integer     CLK_HZ        = 100_000_000,
    parameter integer     SCL_HZ        = 100_000    ,
    // ---------------- 器件 ----------------
    parameter logic [6:0] DEV_ADDR      = 7'h50      , // 1010_A2A1A0
    parameter integer     TWR_NS        = 5_000_000  , // AT24C02 写周期
    parameter integer     INIT_MODE     = 0          , // 芯片初值: 0 = mem[i]=i
    // ---------------- 轮询 ----------------
    parameter integer     POLL_DELAY_NS = 100_000    ,
    parameter integer     POLL_MAX      = 200
    )
    (
    input  wire        logic        clk      ,
    input  wire        logic        rst_n    ,

    // ---------------- 用户命令接口 ----------------
    input  wire        logic        start    ,
    input  wire        logic        op       , // 0 = 写, 1 = 读
    input  wire        logic [7:0]  word_addr,
    input  wire        logic [8:0]  len      ,
    input  wire        logic [7:0]  wr_data  ,
    input  wire        logic        wr_valid ,
    output logic       wr_ready              ,
    output logic [7:0] rd_data               ,
    output logic       rd_valid              ,
    output logic       busy                  ,
    output logic       done                  ,
    output logic       err                   ,

    // ---------------- 观测端口 ----------------
    input  wire        logic [7:0]  dbg_addr ,
    output logic [7:0] chip_mem_data         ,
    output logic       chip_wr_busy          ,
    output logic       chip_addr_ack         ,

    // ---------------- I2C 总线 (开漏) ----------------
    inout  wire        logic        scl      ,
    inout  wire        logic        sda
    );

    // =========================================================================
    //  事务控制器 (内含 i2c_master)
    // =========================================================================
    at24c02_ctrl #(
        .CLK_HZ        (CLK_HZ       ),
        .SCL_HZ        (SCL_HZ       ),
        .DEV_ADDR      (DEV_ADDR     ),
        .POLL_DELAY_NS (POLL_DELAY_NS),
        .POLL_MAX      (POLL_MAX     )
        )
        u_ctrl(
            .clk       (clk      ),
            .rst_n     (rst_n    ),
            .start     (start    ),
            .op        (op       ),
            .word_addr (word_addr),
            .len       (len      ),
            .wr_data   (wr_data  ),
            .wr_valid  (wr_valid ),
            .wr_ready  (wr_ready ),
            .rd_data   (rd_data  ),
            .rd_valid  (rd_valid ),
            .busy      (busy     ),
            .done      (done     ),
            .err       (err      ),
            .scl       (scl      ),
            .sda       (sda      )
            );

    // =========================================================================
    //  AT24C02 芯片模型 (从机)
    // =========================================================================
    at24c02_model #(
        .CLK_HZ     (CLK_HZ   ),
        .DEV_ADDR   (DEV_ADDR ),
        .PAGE_BYTES (8        ),
        .TWR_NS     (TWR_NS   ),
        .INIT_MODE  (INIT_MODE)
        )
        u_chip(
            .clk      (clk          ),
            .rst_n    (rst_n        ),
            .scl      (scl          ),
            .sda      (sda          ),
            .dbg_addr (dbg_addr     ),
            .dbg_data (chip_mem_data),
            .wr_busy  (chip_wr_busy ),
            .addr_ack (chip_addr_ack)
            );

    // =========================================================================
    //  仿真专用上拉 (整段被综合工具忽略; 上板必须外接电阻)
    // =========================================================================
    // synopsys translate_off
    pullup (scl);
    pullup (sda);
    // synopsys translate_on

endmodule

`default_nettype wire
