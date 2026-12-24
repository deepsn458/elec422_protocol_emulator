# UART test, ported from test/top/tb_uart.sv. Program: uart.hex
# (test/top/assembly/uart.pio): full duplex, TX on GPIO 6 (uio 2), RX on
# GPIO 2 (ui_in 5), 3 slots of 4 SM cycles per bit.
#
# Host TX words: a byte is 2 words, low half first, of 32 line samples (start
# bit, 8 data bits LSB first, stop bit, each 3 times, then 2 padding 1s).
# 0xFFFF is an idle line. RX word: {byte, 0xFF}.
#
# The host streams at the line rate: two frames back to back, then one frame
# every 64 SM cycles. It runs as a per-cycle state machine (host_tick), so the
# TX monitor and the RX line driver can run at the same time.
#
# Differences from the SystemVerilog test: only pins are checked (no PC,
# stall, FIFO-level or IRQ probes; the IRQ flags aren't on a pin), SPI mode 0,
# fewer RX phase offsets (one slot instead of a whole bit), and divisor 3
# (plus 2.5 for loopback) instead of 3 and 4.
source chip.tcl

set BIT 12                      ;# SM cycles per UART bit
set PAD 8                       ;# idle SM cycles after each TX frame
set pattern {0x55 0x00 0xFF 0x01 0x80 0xA5 0x3C 0xC3}
set other   {0x96 0x69 0xF0 0x0F 0x7E 0x81 0x33 0xCC}

# --- Host: SPI frames at the line rate ---------------------------------------

proc host_reset {} {
    global H
    array set H {on 0 busy 0 t 0 k 0 base 0 word 0 bits "" txq {} rxq {} rx_bad 0}
}

# The host queues a byte as 2 TX words.
proc tx_put {b} {
    global H
    set f [expr {(1 << 9) | ($b << 1)}]       ;# stop, data, start (bit 0)
    set w 0xC0000000                          ;# 2 padding 1s in bits 31:30
    for {set i 0} {$i < 10} {incr i} {
        if {($f >> $i) & 1} {set w [expr {$w | (7 << (3 * $i))}]}
    }
    lappend H(txq) [expr {$w & 0xFFFF}] [expr {$w >> 16}]
}

proc host_tick {} {
    global H cycle word_t
    if {!$H(busy)} {
        if {!$H(on) && [llength $H(txq)] == 0} {return}
        if {$H(k) >= 2 && $cycle < $H(base) + ($H(k) - 1) * $word_t} {return}
        if {$H(k) == 1} {set H(base) $cycle}
        if {[llength $H(txq)]} {
            set H(word) [lindex $H(txq) 0]
            set H(txq) [lrange $H(txq) 1 end]
        } else {
            set H(word) 0xFFFF
        }
        set H(busy) 1
        set H(t) 0
        set H(bits) ""
    }
    set t $H(t)
    if {$t == 0} {l ui_in_2}
    if {$t >= 8 && $t < 136} {
        set i [expr {($t - 8) / 8}]
        set ph [expr {($t - 8) % 8}]
        if {$ph == 0} {
            l ui_in_1
            drive ui_in_0 [expr {($H(word) >> (15 - $i)) & 1}]
        } elseif {$ph == 4} {
            append H(bits) [bit uo_out_0]
            h ui_in_1
        }
    }
    if {$t == 136} {l ui_in_1}
    if {$t == 144} {h ui_in_2}
    if {$t == 151} {
        set H(busy) 0
        incr H(k)
        if {[string first X $H(bits)] >= 0} {
            incr H(rx_bad)
        } elseif {"0b$H(bits)" != 0} {
            set r [expr "0b$H(bits)"]
            if {($r & 0xFF) != 0xFF} {incr H(rx_bad)}
            lappend H(rxq) [expr {$r >> 8}]
        }
    }
    incr H(t)
}

proc stream_start {} {
    global H
    set H(on) 1
    set H(k) 0
}

# Stop after the queued TX words and the current frame.
proc stream_stop {} {
    global H
    set H(on) 0
    wait_for {!$H(busy) && [llength $H(txq)] == 0} 100000 "host drains its TX words"
}

# --- The UART lines ----------------------------------------------------------

proc line_reset {} {
    global L M
    array set L {segs {} level 1 left 0 loopback 0 now ""}
    array set M {state idle gap 0 start 0 vals {} bytes {} gaps {} errors 0 both_low 0}
}

proc tx_line {} {
    if {[bit uio_oe_2] eq "1"} {return [bit uio_out_2]}
    return 1
}

# The external device sends a frame on RX: start, 8 data bits LSB first, stop
# (stop = 0 makes a bad stop bit; the line then stays low). bc = clocks per bit.
proc rx_send {b bc {stop 1}} {
    global L
    lappend L(segs) [list 0 $bc]
    for {set i 0} {$i < 8} {incr i} {lappend L(segs) [list [expr {($b >> $i) & 1}] $bc]}
    lappend L(segs) [list $stop $bc]
}

# Hold the RX line at level v (default: where it is) for n clocks.
proc rx_idle {n {v ""}} {
    global L
    if {$v eq ""} {
        set v [expr {[llength $L(segs)] ? [lindex $L(segs) end 0] : $L(level)}]
    }
    lappend L(segs) [list $v $n]
}

proc line_error {msg} {
    global M cycle
    if {$M(errors) < 5} {puts "LINE  cycle $cycle: $msg"}
    incr M(errors)
}

proc line_tick {} {
    global L M cycle bc
    set tx [tx_line]
    # RX line: the external device's levels, or TX in loopback.
    if {$L(left) == 0 && [llength $L(segs)]} {
        lassign [lindex $L(segs) 0] L(level) L(left)
        set L(segs) [lrange $L(segs) 1 end]
    }
    if {$L(left) > 0} {incr L(left) -1}
    set rx [expr {$L(loopback) ? $tx : $L(level)}]
    if {$rx ne $L(now)} {
        drive ui_in_5 $rx
        set L(now) $rx
    }
    if {$tx eq "0" && $L(level) == 0} {incr M(both_low)}
    # TX monitor: every bit exactly bc clocks, start 0, stop 1.
    if {$M(state) eq "idle"} {
        if {$tx eq "0"} {
            set M(state) frame
            set M(start) $cycle
            set M(vals) {}
            lappend M(gaps) $M(gap)
        } elseif {$tx eq "1"} {
            incr M(gap)
        } else {
            line_error "TX is X"
        }
        if {$M(state) eq "idle"} {return}
    }
    set k [expr {$cycle - $M(start)}]
    if {$k % $bc == 0} {
        lappend M(vals) $tx
    } elseif {$tx ne [lindex $M(vals) end]} {
        line_error "TX bit [llength $M(vals)] changed after [expr {$k % $bc}] of $bc clocks"
    }
    if {$k == 10 * $bc - 1} {
        if {[lindex $M(vals) 0] ne "0" || [lindex $M(vals) 9] ne "1"} {
            line_error "TX start/stop bits are [lindex $M(vals) 0]/[lindex $M(vals) 9]"
        }
        set b 0
        for {set i 8} {$i >= 1} {incr i -1} {
            set v [lindex $M(vals) $i]
            set b [expr {($b << 1) | ($v eq "1")}]
        }
        lappend M(bytes) $b
        set M(state) idle
        set M(gap) 0
    }
}

lappend hooks host_tick line_tick

# --- Helpers -------------------------------------------------------------------

# Run cycles until cond (evaluated at global level) is true. Returns 0 and
# fails if it takes more than max cycles.
proc wait_for {cond max what} {
    for {set n 0} {![uplevel #0 [list expr $cond]]} {incr n} {
        if {$n >= $max} {
            check "$what (within $max cycles)" timeout ok
            return 0
        }
        cycles 1
    }
    return 1
}

# Take the next received byte, or "none".
proc rx_get {max what} {
    global H
    if {![wait_for {[llength $H(rxq)] > 0} $max $what]} {return none}
    set b [lindex $H(rxq) 0]
    set H(rxq) [lrange $H(rxq) 1 end]
    return [format 0x%02X $b]
}

# Wait for n more TX frames, and return the bytes.
proc tx_get {n max what} {
    global M
    set want [expr {[llength $M(bytes)] + $n}]
    wait_for "\[llength \$M(bytes)\] >= $want" $max $what
    return [lrange $M(bytes) end-[expr {$n - 1}] end]
}

proc hexlist {l} {
    set out {}
    foreach b $l {lappend out [format 0x%02X $b]}
    return $out
}

# Reset, load uart.hex at divisor div (16.8 fixed point, >= 0x0280), and start
# streaming. The RX line idles high.
proc start {div} {
    global bc word_t BIT
    host_reset
    line_reset
    set bc [expr {$BIT * $div / 256}]
    set word_t [expr {64 * $div / 256}]
    drive ui_in_5 1
    load_program uart.hex $div
    stream_start
    cycles 20
}

proc check_clean {what} {
    global H M
    check "$what: TX line errors" $M(errors) 0
    check "$what: RX words without the 0xFF marker" $H(rx_bad) 0
    check "$what: no GPIO fault" [bit uo_out_3] 0
}

# --- Tests ---------------------------------------------------------------------

# 1. TX: pin directions, idle level, exact bit timing, data, back-to-back gaps.
start 0x0300
check "tx: uio_oe (only TX driven)" [bus uio_oe 8] 4
check "tx: TX idle high" [tx_line] 1
cycles 120
check "tx: no frame while idle" [llength $M(bytes)] 0
foreach b $pattern {tx_put $b}
check "tx: bytes" [hexlist [tx_get 8 8000 "tx: 8 frames"]] $pattern
set gaps [lrange $M(gaps) 1 end]
check "tx: idle clocks between frames" [lsort -unique $gaps] [expr {$PAD * 3}]
cycles 90
check "tx: TX idle after the frames" [tx_line] 1
check "tx: nothing received" [llength $H(rxq)] 0
check_clean "tx"

# 2. RX, with the frame starting at each clock of one 4-SM-cycle slot.
start 0x0300
set word_wait [expr {4 * $bc + 3 * $word_t + 400}]
for {set off 0} {$off < 12} {incr off} {
    rx_idle [expr {$off + 5}]
    set b [lindex $other [expr {$off % 8}]]
    rx_send $b $bc
    check "rx: offset $off" [rx_get [expr {$word_wait + $off + 10 * $bc}] "rx: offset $off"] [format 0x%02X $b]
}
cycles $word_wait
check "rx: no extra bytes" [llength $H(rxq)] 0
check "rx: TX stays idle" [llength $M(bytes)] 0
check_clean "rx"

# 3. Full duplex: the host sends 8 bytes while the device sends 8 others.
start 0x0300
foreach b $pattern {tx_put $b}
rx_idle 7
for {set i 0} {$i < 8} {incr i} {
    rx_send [lindex $other $i] $bc
    rx_idle $i
}
set got {}
for {set i 0} {$i < 8} {incr i} {
    lappend got [rx_get [expr {20 * $bc + 3 * $word_t + 400}] "duplex: RX byte $i"]
}
check "duplex: RX bytes" $got $other
wait_for {[llength $M(bytes)] >= 8} [expr {20 * $bc}] "duplex: 8 TX frames"
check "duplex: TX bytes" [hexlist $M(bytes)] $pattern
check "duplex: frames overlapped" [expr {$M(both_low) > 10 * $bc}] 1
check_clean "duplex"

# 4. Loopback: TX drives RX.
foreach div {0x0300 0x0280} {
    start $div
    set L(loopback) 1
    set got {}
    foreach b $pattern {tx_put $b}
    for {set i 0} {$i < 8} {incr i} {
        lappend got [rx_get [expr {2000 * $div / 256 + 2000}] "loopback: byte $i"]
    }
    check "loopback div [format %.1f [expr {$div / 256.0}]]: bytes" $got $pattern
    cycles [expr {3 * $word_t + 400}]
    check "loopback: no extra bytes" [llength $H(rxq)] 0
    check_clean "loopback div [format %.1f [expr {$div / 256.0}]]"
}

# 5. Framing error: a low stop bit pushes nothing, and RX waits for the line
#    to go high. TX keeps working meanwhile.
start 0x0300
set wait1 [expr {14 * $bc + 3 * $word_t + 400}]
rx_idle 5
rx_send 0x96 $bc
check "framing: good byte" [rx_get $wait1 "framing: good byte"] 0x96
rx_send 0x00 $bc 0
tx_put 0xA5
check "framing: TX during the break" [hexlist [tx_get 1 [expr {30 * $bc + 400}] "framing: TX frame"]] 0xA5
cycles [expr {3 * $word_t + 400}]
check "framing: bad frame not pushed" [llength $H(rxq)] 0
rx_idle $bc 1                   ;# the device releases the line
rx_send 0x69 $bc
check "framing: byte after the error" [rx_get $wait1 "framing: byte after the error"] 0x69
check_clean "framing"

# 6. RX FIFO full: the host stops reading. PUSH is non-blocking, so bytes 1-4
#    are kept and later ones are dropped.
start 0x0300
stream_stop
for {set i 0} {$i < 6} {incr i} {rx_send [lindex $other $i] $bc}
cycles [expr {64 * $bc}]
stream_start
set got {}
for {set i 0} {$i < 4} {incr i} {
    lappend got [rx_get [expr {3 * $word_t + 400}] "rx full: byte $i"]
}
check "rx full: the first 4 bytes" $got [lrange $other 0 3]
cycles [expr {4 * $word_t + 400}]
check "rx full: bytes 5 and 6 dropped" [llength $H(rxq)] 0
rx_send 0x3C $bc
check "rx full: receives again" [rx_get [expr {14 * $bc + 3 * $word_t + 400}] "rx full: next byte"] 0x3C
check_clean "rx full"

finish
