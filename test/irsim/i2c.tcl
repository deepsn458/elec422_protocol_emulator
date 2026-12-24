# I2C controller test, ported from test/top/tb_i2c.sv. Program: i2c.hex
# (test/top/assembly/i2c.pio): open drain, SDA = GPIO 4 (uio 0), SCL = GPIO 5
# (uio 1). The chip only ever pulls a line low; pull-ups make it high.
#
# Host command word: [15] VALID, [14] START, [13:6] byte, [5] ACK bit to send
# (1 = release), [4] STOP; 0x0000 is a no-op. RX word: {7'h7F, byte, ACK}.
# The host keeps one command in flight and polls with no-ops.
#
# The target is a Tcl model of the testbench's device at address 0x50: 256
# bytes with an auto-incrementing pointer, optional clock stretching. The bus
# monitor logs START, STOP and byte+ACK events and checks the SCL period.
#
# Differences from the SystemVerilog test: only pins are checked (no PC,
# stall or FIFO probes), SPI mode 0, and a subset of the tests (no host pause,
# RX-full or detailed timing tests; the SCL period is still checked).
source chip.tcl

set TGT 0x50
set BITC 16                     ;# SM cycles per I2C bit
set pattern {0x55 0x00 0xFF 0x01 0x80 0xA5 0x3C 0xC3 0x96 0x69 0xF0 0x0F 0x7E 0x81 0x33 0xCC}

# --- Bus, target model and monitor (every cycle) -----------------------------

proc bus_reset {stretch period} {
    global T B tmem
    array set T {state idle bit 0 sh 0 trd 0 rw 0 first 0 nak 0 ptr 0
                 sda_low 0 left 0 scl_p 1 sda_p 1}
    set T(stretch) $stretch
    array set B {scl 1 sda 1 frame 0 bits 0 sh 0 last_rise 0 fall 0
                 log {} od_err 0 dir_err 0 stray 0 period_err 0 low_max 0 x_err 0}
    set B(period) $period
    array unset tmem
}

proc fill_tmem {seed} {
    global tmem
    for {set i 0} {$i < 256} {incr i} {set tmem($i) [expr {$i ^ $seed}]}
}

# The chip pulls a line low when its pad is an output (level 0).
proc chip_low {n} {
    global B
    set oe [bit uio_oe_$n]
    set out [bit uio_out_$n]
    if {$oe eq "X" || ($oe eq "1" && $out eq "X")} {incr B(x_err); return 0}
    if {$oe && $out} {incr B(od_err)}
    return [expr {$oe && !$out}]
}

proc target_step {scl sda} {
    global T tmem TGT
    array set N [array get T]
    set N(scl_p) $scl
    set N(sda_p) $sda
    if {$T(left) > 0} {incr N(left) -1}
    if {$T(scl_p) && $scl && $T(sda_p) && !$sda} {              ;# START
        set N(state) addr
        set N(bit) 0
        set N(sda_low) 0
    } elseif {$T(scl_p) && $scl && !$T(sda_p) && $sda} {        ;# STOP
        set N(state) idle
        set N(sda_low) 0
    } elseif {!$T(scl_p) && $scl} {                             ;# SCL rose: sample
        if {$T(bit) < 8} {
            set N(sh) [expr {(($T(sh) << 1) | $sda) & 0xFF}]
        } elseif {$T(state) eq "read"} {
            set N(nak) $sda
        }
        incr N(bit)
    } elseif {$T(scl_p) && !$scl} {                             ;# SCL fell: drive
        if {$T(stretch) > 0 && $T(state) ni {idle ignore}} {set N(left) $T(stretch)}
        if {$T(bit) == 8} {
            switch $T(state) {
                addr {
                    if {($T(sh) >> 1) == $TGT} {
                        set N(sda_low) 1
                        set N(rw) [expr {$T(sh) & 1}]
                        set N(first) 1
                    } else {
                        set N(state) ignore
                    }
                }
                write {
                    if {$T(first)} {
                        set N(ptr) $T(sh)
                    } else {
                        set tmem($T(ptr)) $T(sh)
                        set N(ptr) [expr {($T(ptr) + 1) & 0xFF}]
                    }
                    set N(first) 0
                    set N(sda_low) 1
                }
                read {set N(sda_low) 0}
            }
        } elseif {$T(bit) == 9} {
            set N(bit) 0
            set N(sda_low) 0
            if {($T(state) eq "addr" && $T(rw)) || ($T(state) eq "read" && !$T(nak))} {
                set N(state) read
                set N(trd) $tmem($T(ptr))
                set N(sda_low) [expr {!(($tmem($T(ptr)) >> 7) & 1)}]
                set N(ptr) [expr {($T(ptr) + 1) & 0xFF}]
            } elseif {$T(state) eq "addr"} {
                set N(state) write
            } elseif {$T(state) eq "read"} {
                set N(state) ignore
            }
        } elseif {$T(state) eq "read"} {
            set N(sda_low) [expr {!(($T(trd) >> (7 - $T(bit))) & 1)}]
        }
    }
    array set T [array get N]
}

proc monitor_step {scl sda} {
    global B cycle
    if {$B(scl) && $scl && $B(sda) != $sda} {                   ;# SDA moved, SCL high
        lappend B(log) [expr {$sda ? "P$B(bits)" : "S$B(bits)"}]
        set B(frame) [expr {!$sda}]
        set B(bits) 0
    } elseif {!$B(scl) && $scl} {                               ;# SCL rose: a bit
        if {!$B(frame)} {incr B(stray)}
        if {$B(period) && $B(bits) >= 1 && $cycle - $B(last_rise) != $B(period)} {
            incr B(period_err)
        }
        if {$cycle - $B(fall) > $B(low_max)} {set B(low_max) [expr {$cycle - $B(fall)}]}
        set B(last_rise) $cycle
        if {$B(bits) == 8} {
            lappend B(log) [format "B%02X/%d" $B(sh) $sda]
            set B(bits) 0
        } else {
            set B(sh) [expr {(($B(sh) << 1) | $sda) & 0xFF}]
            incr B(bits)
        }
    } elseif {$B(scl) && !$scl} {
        set B(fall) $cycle
    }
    set B(scl) $scl
    set B(sda) $sda
}

proc i2c_tick {} {
    global T B
    set sda_chip [chip_low 0]
    set scl_chip [chip_low 1]
    if {([bus uio_oe 8] & 0xFC) != 0} {incr B(dir_err)}
    set sda [expr {!($sda_chip || $T(sda_low))}]
    set scl [expr {!($scl_chip || $T(left) > 0)}]
    monitor_step $scl $sda
    target_step $scl $sda
    drive uio_in_0 [expr {!($sda_chip || $T(sda_low))}]
    drive uio_in_1 [expr {!($scl_chip || $T(left) > 0)}]
}
lappend hooks i2c_tick

# --- Host -------------------------------------------------------------------

proc cmd {start data ack stop} {
    expr {0x8000 | ($start << 14) | ($data << 6) | ($ack << 5) | ($stop << 4)}
}

# Reset and load i2c.hex at divisor div (16.8 fixed point).
proc start {div {stretch 0}} {
    global BITC txw exp
    set period [expr {($div & 0xFF) == 0 && $stretch == 0 ? $BITC * ($div >> 8) : 0}]
    bus_reset $stretch $period
    load_program i2c.hex $div
    bus_reset $stretch $period
    set txw {}
    set exp {}
    cycles 20
}

proc add {s data ack stop} {
    global txw
    lappend txw [cmd $s $data $ack $stop]
}

# START, addr+W, reg, the bytes, STOP. Builds the commands and the expected log.
proc xfer_write {addr reg bytes} {
    global exp
    set n [llength $bytes]
    add 1 [expr {$addr << 1}] 1 0
    lappend exp S0 [format "B%02X/0" [expr {$addr << 1}]]
    add 0 $reg 1 [expr {$n == 0}]
    lappend exp [format "B%02X/0" $reg]
    set i 0
    foreach b $bytes {
        incr i
        add 0 $b 1 [expr {$i == $n}]
        lappend exp [format "B%02X/0" $b]
    }
    lappend exp P1
}

# START, addr+W, reg, repeated START, addr+R, then read the bytes (ACK all but
# the last, NAK the last), STOP. bytes = what the target should send.
proc xfer_read {addr reg bytes} {
    global exp
    set n [llength $bytes]
    add 1 [expr {$addr << 1}] 1 0
    lappend exp S0 [format "B%02X/0" [expr {$addr << 1}]]
    add 0 $reg 1 0
    lappend exp [format "B%02X/0" $reg]
    add 1 [expr {($addr << 1) | 1}] 1 0
    lappend exp S1 [format "B%02X/0" [expr {($addr << 1) | 1}]]
    set i 0
    foreach b $bytes {
        incr i
        set last [expr {$i == $n}]
        add 0 0xFF $last $last
        lappend exp [format "B%02X/%d" $b $last]
    }
    lappend exp P1
}

proc bus_idle {} {
    global B
    expr {$B(scl) && $B(sda) && ([bus uio_oe 2] eq "0")}
}

# Send the commands one at a time, polling with no-ops, and return the RX words.
proc run {what} {
    global txw
    set sent 0
    set rxw {}
    set guard 0
    while {[llength $rxw] < [llength $txw]} {
        if {$sent < [llength $txw] && $sent == [llength $rxw]} {
            set w [lindex $txw $sent]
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
        if {[incr guard] > 400} {
            check "$what: RX words" [llength $rxw] [llength $txw]
            return $rxw
        }
    }
    for {set n 0} {![bus_idle] && $n < 5000} {incr n} {cycles 1}
    cycles 4
    check "$what: no extra RX word" [hex4 [spi_word 0]] 0000
    return $rxw
}

# The bus log matches, each byte's RX word matches it, and the pin rules held.
proc check_bus {what rxw} {
    global B exp
    check "$what: bus log" $B(log) $exp
    set want {}
    foreach ev $exp {
        if {[regexp {^B(..)/(\d)$} $ev -> b a]} {
            lappend want [format %04X [expr {0xFE00 | ([scan $b %x] << 1) | $a}]]
        }
    }
    set got {}
    foreach r $rxw {lappend got [format %04X $r]}
    check "$what: RX words" $got $want
    check "$what: never drives a bus line high" $B(od_err) 0
    check "$what: drives only SDA/SCL" $B(dir_err) 0
    check "$what: no unknown bus pins" $B(x_err) 0
    check "$what: no SCL pulses outside a transaction" $B(stray) 0
    check "$what: SCL period inside a byte" $B(period_err) 0
    check "$what: no GPIO fault" [bit uo_out_3] 0
}

proc tmem_bytes {start n} {
    global tmem
    set out {}
    for {set i 0} {$i < $n} {incr i} {lappend out [format 0x%02X $tmem([expr {$start + $i}])]}
    return $out
}

# --- Tests ------------------------------------------------------------------

# 1. Idle: both lines released and high; no-op frames do nothing.
start 0x0100
cycles 200
check "idle: bus high" [expr {$B(scl) && $B(sda)}] 1
check "idle: uio_oe\[1:0\] (nothing pulled low)" [bus uio_oe 2] 0
check "idle: uio_out\[1:0\] (open drain levels 0)" [bus uio_out 2] 0
set bad 0
for {set i 0} {$i < 4} {incr i} {if {[spi_word 0] ne 0} {incr bad}}
cycles 50
check "idle: no-op frames that returned a word" $bad 0
check "idle: no bus events" $B(log) {}

# 2. Write 4 bytes at divisor 1.
start 0x0100
fill_tmem 0x00
set data [lrange $pattern 0 3]
xfer_write $TGT 0x10 $data
check_bus "write" [run "write"]
check "write: target bytes" [tmem_bytes 0x10 4] $data
check "write: next byte untouched" [format 0x%02X $tmem(20)] 0x14

# 3. Read 5 bytes with a repeated START, at divisor 1.
start 0x0100
fill_tmem 0x5A
set data {}
for {set i 0} {$i < 5} {incr i} {lappend data [expr {(0x20 + $i) ^ 0x5A}]}
xfer_read $TGT 0x20 $data
check_bus "read" [run "read"]
check "read: target saw the STOP" $T(state) idle

# 4. Write 6 bytes, then read them back, at divisor 2.5 (no period check).
start 0x0280
fill_tmem 0xFF
set data [lrange $pattern 8 13]
xfer_write $TGT 0x80 $data
xfer_read $TGT 0x80 $data
check_bus "write+read div 2.5" [run "write+read div 2.5"]

# 5. Address NAK: nobody answers 0x23. The bus still works afterwards.
start 0x0100
fill_tmem 0x00
add 1 [expr {0x23 << 1}] 1 1
lappend exp S0 [format "B%02X/1" [expr {0x23 << 1}]] P1
set rxw [run "address NAK"]
check_bus "address NAK" $rxw
check "address NAK: host sees NAK" [expr {[lindex $rxw 0] & 1}] 1
set txw {}
set exp {}
set B(log) {}
xfer_write $TGT 0x05 {0xE7}
check_bus "address NAK, then a write" [run "write after NAK"]
check "address NAK: write landed" [format 0x%02X $tmem(5)] 0xE7

# 6. Clock stretching: the target holds SCL low for 5 cycles after every
#    falling edge, and the SM waits for it.
start 0x0100 5
fill_tmem 0x33
set data [lrange $pattern 4 6]
xfer_write $TGT 0x40 $data
xfer_read $TGT 0x40 $data
check_bus "stretch 5" [run "stretch 5"]
check "stretch 5: SCL held low by the target" [expr {$B(low_max) >= 5}] 1

finish
