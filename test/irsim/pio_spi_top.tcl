# Chip-level smoke test, ported from test/integration/tb_pio_spi_top.sv.
#
# 1. Load test_autopull_autopush_loopback over SPI. The program copies each TX
#    FIFO word into the RX FIFO, so every frame returns the previous frame's
#    word, and the first returns 0.
# 2. Load test_set_and_wrap. GPIO 4 (uio 0) becomes the only output on the uio
#    pins and toggles every cycle.
#
# Differences from the SystemVerilog test: SPI mode 0 only (the Tiny Tapeout
# wrapper ties CPOL and CPHA to 0), fixed data words instead of random ones,
# and only pins are checked, so the FIFO-level checks are left out.
source chip.tcl

# 1. Loopback
load_program loopback.hex
set previous 0
foreach word {0x1234 0xABCD 0x0000 0xFFFF 0x8001 0x5A5A} {
    check "loopback: reply to [hex4 $word]" [hex4 [spi_word $word]] [hex4 $previous]
    cycles 40
    set previous $word
}
check "loopback: flush frame returns the last word" [hex4 [spi_word 0]] [hex4 $previous]
check "loopback: no fault" [bit uo_out_3] 0

# 2. Square wave on GPIO 4
load_program set_and_wrap.hex
cycles 20
check "set_and_wrap: uio_oe (only GPIO 4 driven)" [bus uio_oe 8] 1
set toggles 0
set previous [bit uio_out_0]
for {set i 0} {$i < 10} {incr i} {
    cycles 1
    set now [bit uio_out_0]
    if {$previous ne "X" && $now eq (1 - $previous)} {incr toggles}
    set previous $now
}
check "set_and_wrap: GPIO 4 toggles every cycle (of 10)" $toggles 10
check "set_and_wrap: no fault" [bit uo_out_3] 0

finish
