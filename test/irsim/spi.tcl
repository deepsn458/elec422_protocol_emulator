# SPI controller test, ported from test/top/tb_spi.sv. Program: spi.hex
# (test/top/assembly/spi.pio): mode 0, 8 bits, MSB first.
#
# Device link pins: MISO = GPIO 4 (uio 0, input), MOSI = GPIO 5 (uio 1),
# SCK = GPIO 6 (uio 2), CS_N = GPIO 7 (uio 3).
# Host TX word: {1, byte, 7'b0}; 0x0000 is a no-op. RX word: {0xFF, byte}.
#
# Differences from the SystemVerilog test: only pins are checked (no PC, FIFO
# or stall probes), SPI mode 0 on the host link only, and no fractional
# divisor in the bus timing checks. The peripheral is a Tcl model.
source chip.tcl

set pattern  {0x55 0x00 0xFF 0x01 0x80 0xA5 0x3C 0xC3}
set response {0x96 0x69 0xF0 0x0F 0x00 0x81 0x33 0xCC}

# --- Peripheral model and bus monitor (runs every cycle) --------------------

proc periph_reset {} {
    global P
    array set P {
        cs 1 sck 0 mosi 0 bits 0 rx 0 tx 0 reply 0 loopback 0
        frames {} errors 0 sck_idle_err 0 last_edge 0 sel_at 0 div 0
    }
    drive uio_in_0 0
}

proc pin {n idle} {
    if {[bit uio_oe_$n] eq "1"} {return [bit uio_out_$n]}
    return $idle
}

proc bus_error {msg} {
    global P cycle
    if {$P(errors) < 5} {puts "BUS   cycle $cycle: $msg"}
    incr P(errors)
}

proc spi_periph {} {
    global P cycle
    set cs [pin 3 1]
    set sck [pin 2 0]
    set mosi [pin 1 0]
    if {"X" in [list $cs $sck $mosi]} {
        bus_error "unknown level: CS_N=$cs SCK=$sck MOSI=$mosi"
        return
    }
    set d $P(div)
    if {$P(cs) && !$cs} {                         ;# chip select
        if {$sck} {bus_error "SCK high at chip select"}
        set P(bits) 0
        set P(rx) 0
        set P(tx) $P(reply)
        set P(sel_at) $cycle
        set P(last_edge) $cycle
    }
    if {!$cs && !$P(sck) && $sck} {               ;# rising edge: sample MOSI
        if {$d} {
            set want [expr {$P(bits) == 0 ? 5 * $d : 3 * $d}]
            if {$cycle - $P(last_edge) != $want} {
                bus_error "SCK low for [expr {$cycle - $P(last_edge)}] clocks, expected $want"
            }
        }
        set P(rx) [expr {(($P(rx) << 1) | $mosi) & 0xFF}]
        incr P(bits)
        set P(last_edge) $cycle
    }
    if {!$cs && $P(sck) && !$sck} {               ;# falling edge: next MISO bit
        if {$d && $cycle - $P(last_edge) != 3 * $d} {
            bus_error "SCK high for [expr {$cycle - $P(last_edge)}] clocks, expected [expr {3 * $d}]"
        }
        set P(tx) [expr {($P(tx) << 1) & 0xFF}]
        set P(last_edge) $cycle
    }
    if {!$cs && $P(sck) && $sck && $mosi != $P(mosi)} {
        bus_error "MOSI changed while SCK was high"
    }
    if {!$P(cs) && $cs} {                         ;# deselect
        if {$P(bits) != 8} {bus_error "$P(bits) bits in a chip select"}
        if {$sck} {bus_error "SCK high at chip deselect"}
        if {$d && $cycle - $P(last_edge) != 2 * $d} {
            bus_error "CS_N rose [expr {$cycle - $P(last_edge)}] clocks after SCK fell, expected [expr {2 * $d}]"
        }
        lappend P(frames) $P(rx)
    }
    if {$cs && $sck} {incr P(sck_idle_err)}
    set miso [expr {$P(loopback) ? $mosi : ($cs ? 0 : ($P(tx) >> 7) & 1)}]
    drive uio_in_0 $miso
    set P(cs) $cs
    set P(sck) $sck
    set P(mosi) $mosi
}
lappend hooks spi_periph

# --- Host -------------------------------------------------------------------

proc cmd {b} {expr {0x8000 | ($b << 7)}}
proc rx_word {b} {expr {0xFF00 | $b}}

# Load spi.hex at clock divisor div (integer), and check the idle bus.
proc start {div} {
    global P
    periph_reset
    load_program spi.hex [expr {$div << 8}]
    set P(div) $div
    cycles 100
}

# Send the bytes in txb, at most win in flight, polling with no-ops, and
# return the RX words. replies, if given, is the peripheral's reply to each
# byte (win 1 only). hold: after the last byte, send no frames for this many
# cycles, then run the check_hold proc.
proc run {what txb win {replies {}} {hold 0}} {
    global P
    set sent 0
    set rxw {}
    set guard 0
    while {[llength $rxw] < [llength $txb]} {
        if {$hold && $sent == [llength $txb]} {
            cycles $hold
            check_hold $what [llength $rxw]
            set hold 0
        }
        if {$sent < [llength $txb] && $sent - [llength $rxw] < $win} {
            if {[llength $replies]} {set P(reply) [lindex $replies $sent]}
            set w [cmd [lindex $txb $sent]]
            incr sent
        } else {
            set w 0
        }
        set r [spi_word $w]
        if {$r eq "X"} {
            check "$what: RX frame" X "a known word"
            return $rxw
        }
        if {$r != 0} {lappend rxw $r}
        if {[incr guard] > 200} {
            check "$what: RX words" [llength $rxw] [llength $txb]
            return $rxw
        }
    }
    cycles [expr {100 * $P(div)}]
    check "$what: no extra RX word" [hex4 [spi_word 0]] 0000
    return $rxw
}

# The device link carried exactly txb, one chip select per byte, cleanly.
proc check_bus {what txb} {
    global P
    check "$what: chip selects" [llength $P(frames)] [llength $txb]
    set bad 0
    foreach got $P(frames) want $txb {
        if {$got ne "" && $want ne "" && $got != $want} {incr bad}
    }
    check "$what: MOSI bytes that differ" $bad 0
    check "$what: bus errors" $P(errors) 0
    check "$what: SCK high while idle" $P(sck_idle_err) 0
    check "$what: no GPIO fault" [bit uo_out_3] 0
    set P(frames) {}
}

proc check_words {what got want} {
    set bad 0
    foreach g $got w $want {
        if {$g ne $w} {
            if {$bad < 3} {check "$what: RX word" [hex4 $g] [hex4 $w]}
            incr bad
        }
    }
    check "$what: RX words received" [llength $got] [llength $want]
    check "$what: RX words that differ" $bad 0
}

# --- Tests ------------------------------------------------------------------

# 1. Idle: CS_N high, SCK low, MISO an input; no-op frames do nothing.
start 4
check "idle: uio_oe\[3:0\] (MISO in, MOSI/SCK/CS_N out)" [format %X [expr {[bus uio_oe 4]}]] E
check "idle: CS_N" [pin 3 1] 1
check "idle: SCK" [pin 2 0] 0
set bad 0
for {set i 0} {$i < 4} {incr i} {
    if {[spi_word 0] ne 0} {incr bad}
}
cycles 200
check "idle: no-op frames that returned a word" $bad 0
check_bus "idle" {}

# 2. Full duplex, one byte in flight; the peripheral replies to each byte.
foreach div {4 2} {
    start $div
    set want {}
    foreach b $response {lappend want [rx_word $b]}
    set got [run "full duplex div $div" $pattern 1 $response]
    check_words "full duplex div $div" $got $want
    check_bus "full duplex div $div" $pattern
}

# 3. Loopback (MISO = MOSI), 4 bytes in flight, so both FIFOs wrap.
foreach div {4 1} {
    start $div
    set P(loopback) 1
    set txb {}
    set want {}
    for {set i 0} {$i < 12} {incr i} {
        set b [expr {[lindex $pattern [expr {$i % 8}]] ^ $i}]
        lappend txb $b
        lappend want [rx_word $b]
    }
    set got [run "loopback div $div" $txb 4]
    check_words "loopback div $div" $got $want
    check_bus "loopback div $div" $txb
}

# 4. RX FIFO full: 8 bytes back to back, then no frames for 3000 cycles. The
#    RX FIFO (4) and ISR (1) fill and the SM stops with CS_N high; the rest
#    wait in the TX FIFO. Nothing is lost once the host reads again.
proc check_hold {what read_early} {
    global P
    set done [expr {$read_early + 5}]
    check "$what: transfers before the SM stalls" [llength $P(frames)] $done
    set before [llength $P(frames)]
    cycles 1000
    check "$what: no transfer while the RX FIFO is full" [llength $P(frames)] $before
    check "$what: CS_N high while stalled" [pin 3 1] 1
}
start 4
set P(reply) 0x96
set want {}
foreach b $pattern {lappend want [rx_word 0x96]}
set got [run "RX full" $pattern 8 {} 3000]
check_words "RX full" $got $want
check_bus "RX full" $pattern

finish
