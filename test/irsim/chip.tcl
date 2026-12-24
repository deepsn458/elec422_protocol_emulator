# Shared helpers for the chip-level IRSIM tests. Each test sources this first.
#
# Pins (Tiny Tapeout wrapper, src/project.v):
#   ui_in:  0 MOSI, 1 SCLK, 2 CS_N, 3-6 GPIO 0-3 (inputs), 7 clear fault
#   uo_out: 0 MISO, 1 MISO OE, 2 loaded, 3 fault, 4-7 GPIO 12-15 (outputs)
#   uio:    GPIO 4-11
#
# The SRAM is bypassed (see clean_sim.py). sram_cycle models it at every rising
# clock edge, following IHP's behavioral model (RM_IHPSG13_1P_core_behavioral.v):
#   write (WEN):        mem[addr] = din, and dout = din if REN is also set
#   read (REN, no WEN): dout = mem[addr]
#   neither:            dout keeps its value
# dout starts unknown (X), like the real SRAM.

set fails 0
set cycle 0
set hooks {}            ;# procs run once per cycle, at the end of the high phase
array set mem {}
array set dout_now {}

# A node's level: 0, 1 or X.
proc bit {node} {
    set v [query $node]
    if {$v eq "0" || $v eq "1"} {return $v}
    return X
}

# Several nodes as a number, first node = bit 0. Returns X if any bit is X.
proc bus {prefix n} {
    set value 0
    for {set i [expr {$n - 1}]} {$i >= 0} {incr i -1} {
        set b [bit ${prefix}_$i]
        if {$b eq "X"} {return X}
        set value [expr {($value << 1) | $b}]
    }
    return $value
}

proc drive {node v} {
    switch -- $v {
        1 {h $node}
        0 {l $node}
        default {u $node}
    }
}

proc check {what got want} {
    global fails
    if {$got eq $want} {
        puts "ok    $what = $got"
    } else {
        puts "FAIL  $what = '$got', expected '$want'"
        incr fails
    }
    flush stdout
}

proc hex4 {v} {
    if {$v eq "X"} {return X}
    return [format %04X $v]
}

# --- SRAM model ------------------------------------------------------------

proc sram_dout {value} {
    global dout_now
    for {set i 0} {$i < 16} {incr i} {
        set b [expr {$value eq "X" ? "X" : ($value >> $i) & 1}]
        if {![info exists dout_now($i)] || $dout_now($i) ne $b} {
            drive sram_dout_$i $b
            set dout_now($i) $b
        }
    }
}

# Sample the SRAM inputs while the clock is low, just before the rising edge.
proc sram_sample {} {
    global sram_op
    set wen [bit sram_wen]
    set ren [bit sram_ren]
    set sram_op [list $wen $ren]
    if {$wen ne "0" || $ren ne "0"} {
        lappend sram_op [bus sram_addr 6] [bus sram_din 16]
    }
}

# Apply the sampled access, just after the rising edge.
proc sram_apply {} {
    global sram_op mem cycle
    lassign $sram_op wen ren addr din
    if {$wen eq "X" || $ren eq "X"} {
        puts "SRAM  cycle $cycle: WEN=$wen REN=$ren, an enable is unknown"
        sram_dout X
        return
    }
    if {$wen} {
        if {$addr eq "X"} {
            puts "SRAM  cycle $cycle: write to an unknown address"
            array unset mem
            sram_dout X
            return
        }
        set mem($addr) $din
        if {$ren} {sram_dout $din}
    } elseif {$ren} {
        if {$addr eq "X" || ![info exists mem($addr)]} {
            sram_dout X
        } else {
            sram_dout $mem($addr)
        }
    }
}

# --- Clock -------------------------------------------------------------------

# Run n clock cycles of 40 ns. Change inputs only between calls (clock low),
# or in a hook.
proc cycles {n} {
    global cycle hooks
    for {set i 0} {$i < $n} {incr i} {
        sram_sample
        h clk
        s 2
        sram_apply
        s 16
        foreach hook $hooks {$hook}
        s 2
        l clk
        s 20
        incr cycle
        # IRSIM keeps every node change in memory. Drop the old ones, or
        # several tests at once run Docker out of memory.
        if {$cycle % 1000 == 0} {irsim::histflush}
    }
}

# --- SPI host (mode 0, 4 clocks per SCLK half period, like spi_master) ------

# Send one 16-bit word, MSB first. Returns the 16 bits read on MISO, with X
# for unknown bits.
proc spi_bits {word} {
    set bits ""
    l ui_in_2
    cycles 8
    for {set i 15} {$i >= 0} {incr i -1} {
        drive ui_in_0 [expr {($word >> $i) & 1}]
        cycles 4
        append bits [bit uo_out_0]
        h ui_in_1
        cycles 4
        l ui_in_1
    }
    cycles 8
    h ui_in_2
    cycles 8
    return $bits
}

# Same, but returns the reply as a number, or X.
proc spi_word {word} {
    set bits [spi_bits $word]
    if {[string first X $bits] >= 0} {return X}
    return [expr "0b$bits"]
}

# --- Reset and program load --------------------------------------------------

# Power-up: give every flip-flop a random 0 or 1, as real silicon would,
# instead of IRSIM's X. Forces each D input, clocks once, then releases it.
# flop_d comes from flops.tcl (written by clean_sim.py). Set flop_seed before
# sourcing chip.tcl to try other power-up states.
if {![info exists flop_seed]} {set flop_seed 1}
source flops.tcl

proc init_flops {} {
    global flop_d flop_seed
    expr {srand($flop_seed)}
    foreach d $flop_d {drive $d [expr {rand() < 0.5}]}
    l clk
    s 20
    h clk
    s 20
    l clk
    s 20
    foreach d $flop_d {x $d}
}

proc reset_chip {} {
    global mem
    array unset mem
    sram_dout X
    init_flops
    l clk
    foreach n {0 1 3 4 5 6 7} {l ui_in_$n}
    h ui_in_2
    for {set n 0} {$n < 8} {incr n} {l uio_in_$n}
    h ena
    l rst_n
    s 20
    cycles 10
    h rst_n
    cycles 4
    check "loaded after reset" [bit uo_out_2] 0
    check "fault after reset" [bit uo_out_3] 0
}

# Read a 40-word program image ($readmemh format: 32 instructions, then CLKDIV,
# EXECCTRL, SHIFTCTRL, PINCTRL, low half first). clkdiv, if given, replaces
# CLKDIV, as 16.8 fixed point (0x0400 = divide by 4).
proc read_image {file {clkdiv ""}} {
    set f [open $file]
    set image {}
    foreach line [split [read $f] "\n"] {
        set line [string trim [regsub {//.*} $line ""]]
        if {$line ne ""} {lappend image [expr "0x$line"]}
    }
    close $f
    if {[llength $image] != 40} {
        error "$file: [llength $image] words, expected 40"
    }
    if {$clkdiv ne ""} {
        # CLKDIV register: INT in [31:16], FRAC in [15:8].
        set reg [expr {$clkdiv << 8}]
        lset image 32 [expr {$reg & 0xFFFF}]
        lset image 33 [expr {$reg >> 16}]
    }
    return $image
}

# Reset the chip, send the image over SPI, and check that `loaded` rises only
# after the 40th word and that the SRAM received every word. Then let it boot.
proc load_program {file {clkdiv ""}} {
    global mem
    set image [read_image $file $clkdiv]
    reset_chip
    set n 0
    foreach word $image {
        if {[bit uo_out_2] ne "0"} {
            check "$file: loaded before word $n" [bit uo_out_2] 0
        }
        spi_bits $word
        incr n
    }
    check "$file: loaded after 40 words" [bit uo_out_2] 1
    set bad 0
    for {set a 0} {$a < 40} {incr a} {
        set got [expr {[info exists mem($a)] ? $mem($a) : "X"}]
        if {$got ne [lindex $image $a]} {
            if {$bad < 3} {
                check "$file: SRAM word $a" [hex4 $got] [hex4 [lindex $image $a]]
            }
            incr bad
        }
    }
    check "$file: SRAM words that differ from the image" $bad 0
    cycles 40
}

proc finish {} {
    global fails
    if {$fails == 0} {
        puts "IRSIM TEST PASSED"
    } else {
        puts "IRSIM TEST FAILED: $fails checks"
    }
}
