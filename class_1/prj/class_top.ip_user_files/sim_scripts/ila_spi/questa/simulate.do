onbreak {quit -f}
onerror {quit -f}

vsim -lib xil_defaultlib ila_spi_opt

do {wave.do}

view wave
view structure
view signals

do {ila_spi.udo}

run -all

quit -force
