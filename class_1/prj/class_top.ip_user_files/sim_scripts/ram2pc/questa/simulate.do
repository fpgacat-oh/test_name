onbreak {quit -f}
onerror {quit -f}

vsim -lib xil_defaultlib ram2pc_opt

do {wave.do}

view wave
view structure
view signals

do {ram2pc.udo}

run -all

quit -force
