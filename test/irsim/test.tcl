# Load the loopback program over SPI (mode 0) and check that words echo back.
# ui_in: 0 MOSI, 1 SCLK, 2 CS_N, 7 clear fault.  uo_out: 0 MISO, 2 loaded, 3 fault.
set fails 0

proc cycles {n} {
    for {set i 0} {$i < $n} {incr i} {
        h clk
        s 20
        l clk
        s 20
    }
}

proc check {what got want} {
    global fails
    if {$got eq $want} {
        puts "ok    $what = $got"
    } else {
        puts "FAIL  $what = '$got', expected $want"
        incr fails
    }
}

# Send one 16-bit word, MSB first. Returns the word on MISO, with X bits shown.
proc spi_word {word} {
    set bits ""
    l ui_in_2
    cycles 8
    for {set i 15} {$i >= 0} {incr i -1} {
        if {($word >> $i) & 1} {h ui_in_0} else {l ui_in_0}
        cycles 4
        set b [query uo_out_0]
        append bits [expr {$b eq "0" || $b eq "1" ? $b : "X"}]
        h ui_in_1
        cycles 4
        l ui_in_1
    }
    cycles 8
    h ui_in_2
    cycles 8
    return $bits
}

proc to_bits {word} {
    set bits ""
    for {set i 15} {$i >= 0} {incr i -1} {append bits [expr {($word >> $i) & 1}]}
    return $bits
}

# Reset.
l clk
foreach n {0 1 3 4 5 6 7} {l ui_in_$n}
for {set n 0} {$n < 8} {incr n} {l uio_in_$n}
h ui_in_2
h ena
l rst_n
s 20
cycles 10
h rst_n
cycles 4
check "loaded after reset" [query uo_out_2] 0
check "fault after reset" [query uo_out_3] 0

# Load 32 instructions and 8 configuration words.
set f [open program.hex]
set image [split [string trim [read $f]] "\n"]
close $f
check "words in program.hex" [llength $image] 40
set sent 0
foreach word $image {
    if {$sent == 39} {check "loaded after 39 words" [query uo_out_2] 0}
    spi_word [expr {"0x[string trim $word]"}]
    incr sent
    puts "sent word $sent"
    flush stdout
}
check "loaded after 40 words" [query uo_out_2] 1
cycles 40

# Each frame returns the previous word; the first returns 0.
set previous 0x0000
foreach word {0x1234 0xABCD 0x0000} {
    check "reply to $word" [spi_word $word] [to_bits $previous]
    cycles 40
    set previous $word
}
check "fault at the end" [query uo_out_3] 0

if {$fails == 0} {puts "IRSIM TEST PASSED"} else {puts "IRSIM TEST FAILED: $fails checks"}
