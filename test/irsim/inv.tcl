h in
s 10
set low [query out]
l in
s 10
set high [query out]
if {$low == 0 && $high == 1} {
    puts "INVERTER TEST PASSED"
} else {
    puts "INVERTER TEST FAILED: in=1 gave '$low', in=0 gave '$high'"
}