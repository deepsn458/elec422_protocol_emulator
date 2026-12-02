// top_tb_common.svh - SPI host helpers shared by the top-level testbenches
// (test/top/tb_*.sv). `include it inside the testbench module, in the
// `ifdef SV_TEST block, after sm_tb_common.svh. The program image comes
// from the .hex file named by the +HEX plusarg (see load_hex).
//
// The including module must declare, and connect to spi_master (u_host) and
// pio_spi_top (dut) as tb_uart.sv / tb_i2c.sv do:
//     clk, rst, cpol, cpha, start, m_tx_data   (regs, driven here)
//     busy, m_rx_data, loaded                  (wires)
//
// The host talks to pio_spi_top only through SPI frames, exactly as a real
// controller would. Each 16-bit frame is full duplex:
//   * before `loaded`, the 40 frames of the program image fill the
//     instruction memory (32 program slots + 8 config words);
//   * after `loaded`, every frame pushes its word into the TX FIFO (dropped
//     if full) and returns the oldest RX FIFO word, or 0 if the RX FIFO was
//     empty when the frame started.
// There is no read-only frame, so a host that only wants to read must still
// send a word the program treats as "do nothing" (see each testbench).

initial clk = 0;
always #5 clk = ~clk;

// Program image sent by spi_load: 0-31 program, 32-39 config words
// (CLKDIV, EXECCTRL, SHIFTCTRL, PINCTRL; low half first).
reg [15:0] img [0:39];

// The program's .hex file: test/top/programs/<name>.hex, assembled from
// test/top/assembly/<name>.pio. The Makefile passes +HEX=<path>.
string hex_path;
initial
    if (!$value$plusargs("HEX=%s", hex_path))
        $fatal(1, "no program image: run with +HEX=<path to .hex> (make sim_top_<name> does)");

task automatic step(input int n);
    repeat (n) begin
        @(posedge clk);
        #1;
    end
endtask

task automatic check(input [31:0] got, input [31:0] exp, input string what);
    if (got !== exp)
        $fatal(1, "%s: got %h, expected %h", what, got, exp);
endtask

// Fill img from the .hex file (40 words, $readmemh format), then replace
// CLKDIV with this test's clock divisor. Everything else is sent as
// assembled.
task automatic load_hex(input [31:0] clkdiv);
    if (hex_path == "" && !$value$plusargs("HEX=%s", hex_path))
        $fatal(1, "no program image: run with +HEX=<path to .hex>");
    for (int i = 0; i < 40; i++)
        img[i] = 'x;
    $readmemh(hex_path, img, 0, 39);
    for (int i = 0; i < 40; i++)
        if ($isunknown(img[i]))
            $fatal(1, "%s: word %0d missing or invalid", hex_path, i);
    {img[33], img[32]} = clkdiv;
endtask

// The config words the testbench expects (it builds pin models and timing
// checks around them) must match what the .pio set.
task automatic check_config(input [31:0] execctrl, input [31:0] shiftctrl,
                            input [31:0] pinctrl);
    check({img[35], img[34]}, execctrl, {hex_path, ": EXECCTRL"});
    check({img[37], img[36]}, shiftctrl, {hex_path, ": SHIFTCTRL"});
    check({img[39], img[38]}, pinctrl, {hex_path, ": PINCTRL"});
endtask

// One SPI frame: send `word` on MOSI, return the word read on MISO.
task automatic spi_xfer(input [15:0] word, output [15:0] got);
    @(negedge clk);
    m_tx_data = word;
    start = 1;
    @(negedge clk);
    start = 0;
    wait (!busy);
    got = m_rx_data;
endtask

// Reset the host and the chip, and pick the SPI mode.
task automatic spi_reset(input pol, input pha);
    @(negedge clk);
    rst = 1;
    cpol = pol;
    cpha = pha;
    start = 0;
    m_tx_data = '0;
    repeat (4) @(negedge clk);
    rst = 0;
    @(negedge clk);
endtask

// Send the 40-word image. `loaded` must stay low until the 40th frame, the
// instruction memory must hold the image afterwards, and no word may have
// reached the TX FIFO.
task automatic spi_load();
    reg [15:0] got;
    for (int i = 0; i < 40; i++) begin
        check(loaded, 0, $sformatf("load: loaded high before word %0d", i));
        spi_xfer(img[i], got);
    end
    repeat (4) @(negedge clk);
    check(loaded, 1, "load: loaded after 40 words");
    for (int i = 0; i < 40; i++)
        check(dut.u_imem.i_SRAM_1P_behavioral.memory[i], img[i],
              $sformatf("load: instruction memory word %0d", i));
    check(dut.tx_count, 0, "load: TX FIFO empty after the load");
endtask
