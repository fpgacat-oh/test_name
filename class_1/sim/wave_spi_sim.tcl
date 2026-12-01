#=============================================================================
#  wave_spi_sim.tcl  --  Vivado Simulator 波形布局 (SPI 读 AD7685)
#
#  用法: launch_simulation 之后, 在 Tcl Console 里执行
#          source D:/code/design/led_trans/sim/wave_spi_sim.tcl
#
#  ---------------------------------------------------------------------------
#  ★ 输出 data 是哪个信号?
#  ---------------------------------------------------------------------------
#     data_out[15:0]   <-- 就是它。每帧(约 3970ns)更新一次的回读码值。
#     data_valid         每帧一个 clk 脉冲, 就是"采到一个新点"的标志。
#     chip_code[15:0]    芯片侧自己算出来的值, 应和 data_out 逐帧相等。
#
#     TB 顶层三个实例: u_sine / u_scan / u_slow
#     ★ u_sine 从复位起 start 恒为高、src_sel 恒为 0
#       ==> 它的 data_out 从仿真开始到结束就是「连续循环的正弦」
#
#  ---------------------------------------------------------------------------
#  ⚠ 看波形必须做的两件事
#  ---------------------------------------------------------------------------
#     1) 时间轴缩放到 >= 120us。data_out 是"每帧更新", 一帧 3970ns,
#        正弦 10kHz -> 每周期只有 25 个点, 一个完整周期要 ~100us。
#        只缩放几十 ns / 几 us 看到的只会是阶梯或近似直流。
#     2) 右键 data_out -> Waveform Style -> Analog, 才会画出曲线;
#        默认按 hex 显示就是一排方波。
#
#  ---------------------------------------------------------------------------
#  ⚠ data_out 与 dout_reg 相差 2720 ns, 这是正常的
#  ---------------------------------------------------------------------------
#     dout_reg  在 CNV 后 tCONV 结束时就更新 (帧内 ~1.24us 处)
#     data_out  要等 SPI 把 16 bit 全部移完才更新 (帧内 ~3.96us 处)
#     两者数值逐个完全相同, 只是 data_out 整体滞后 2720 ns。
#     叠加波形时不要误以为其中一个错了。
#
#  ---------------------------------------------------------------------------
#  ⚠ 旧路径已失效
#  ---------------------------------------------------------------------------
#     早期 TB 用 generate 循环例化, 路径是 /tb_spi_ad7685/g_dut[0].u_top/...
#     现已改成显式实例 u_sine / u_scan / u_slow, 请勿再用 g_dut。
#=============================================================================

restart

# ---- u_sine : 正弦源, 全程连续读 (★ 重点看这一组) ----
add_wave -radix unsigned /tb_spi_ad7685/u_sine/data_out
add_wave               /tb_spi_ad7685/u_sine/data_valid
add_wave               /tb_spi_ad7685/u_sine/busy
add_wave -radix unsigned /tb_spi_ad7685/u_sine/chip_code
add_wave               /tb_spi_ad7685/u_sine/clk
add_wave               /tb_spi_ad7685/u_sine/rst_n
add_wave               /tb_spi_ad7685/u_sine/start
add_wave               /tb_spi_ad7685/u_sine/src_sel
add_wave               /tb_spi_ad7685/u_sine/code_in

# ---- u_sine 的 SPI 引脚 (看协议时序) ----
add_wave               /tb_spi_ad7685/u_sine/cnv
add_wave               /tb_spi_ad7685/u_sine/sck
add_wave               /tb_spi_ad7685/u_sine/sdi
add_wave               /tb_spi_ad7685/u_sine/sdo

# ---- u_sine 内部: 芯片侧数据源 (对照用) ----
add_wave -radix unsigned /tb_spi_ad7685/u_sine/u_adc_chip/dout_reg
add_wave -radix unsigned /tb_spi_ad7685/u_sine/u_adc_chip/sine_code
add_wave               /tb_spi_ad7685/u_sine/u_adc_chip/reading
add_wave               /tb_spi_ad7685/u_sine/u_adc_chip/sdo_oe

# ---- 另外两个 DUT (T2/T4/T5 测试用, 可折叠) ----
add_wave -radix unsigned /tb_spi_ad7685/u_scan/data_out
add_wave               /tb_spi_ad7685/u_scan/data_valid
add_wave -radix unsigned /tb_spi_ad7685/u_slow/data_out
add_wave               /tb_spi_ad7685/u_slow/data_valid

run all
