`timescale 1ns/1ps
`ifndef TB_DUMPFILE
`define TB_DUMPFILE "tb_uart.fst"
`endif

// Top-level UART test: SPI host (spi_master) -> pio_spi_top.
//
// Adapted from test/modules/tb_sm_uart.sv. Same full-duplex UART program
// (one SM transmits on GPIO TXP and receives on GPIO RXP at the same time,
// 3 slots of 4 SM cycles per UART bit), but here everything goes through
// the chip's only interface: the program (test/top/programs/uart.hex, assembled
// from test/top/assembly/uart.pio) is loaded over SPI, TX words reach
// the SM through the SPI slave and the real TX FIFO, received bytes come
// back on MISO from the real RX FIFO, and the pins go through the
// gpio_controller. See README.md.
//
// Changes from the module test, all forced by the top level:
//   * DATA_WIDTH = 16. A pre-framed byte (30 one-third-bit samples + 2
//     padding 1s, as before) is 2 TX words, low half first; PULL_THRESH =
//     16. RX bytes arrive in RX word bits [15:8].
//   * RX words need a marker. pio_spi_top returns 0 when the RX FIFO is
//     empty, and a received 0x00 would also be 0. The program now starts
//     each RX frame with "mov isr, ~null" (one extra instruction, taking the
//     place of a delay cycle), so a received byte b arrives as {b, 8'hFF}.
//   * Every SPI frame pushes a word into the TX FIFO, including frames the
//     host only sends to read. The host sends 16'hFFFF when it has nothing
//     to transmit: 16 high samples, i.e. an idle line.
//   * The host streams at the line rate: after two back-to-back priming
//     frames it sends exactly one frame per TX word time (64 SM cycles =
//     64 * div clocks). TX words are then consumed as fast as they arrive,
//     the TX FIFO never fills, and the second half of a byte is always
//     there when the first runs out. An SPI frame takes ~142 clocks
//     (spi_master CLK_DIV = 4), so the clock divisor must be >= 2.5.
//   * The host cannot clear IRQ flags (pio_spi_top has no such input), so
//     the framing-error flag stays set until rst.

module tb_uart;
    localparam int W = 16;              // pio_spi_top DATA_WIDTH
    localparam int DEPTH = 8;           // pio_spi_top FIFO_DEPTH
    localparam int TXP = 6;             // TX pin (bidirectional GPIO)
    localparam int RXP = 2;             // RX pin (input-only GPIO)
    localparam [W-1:0] BIDIR = 16'h0FF0;
    localparam int ERR_FLAG = 4;        // irq 4 rel, SM 0
    localparam int BIT = 12;            // SM cycles per UART bit (3 slots x 4)
    localparam int PAD = 8;             // idle SM cycles after each frame (2 padding slots)
    localparam int SPI_DIV = 4;         // spi_master clocks per SCLK half period
    localparam [15:0] TX_IDLE = 16'hFFFF;

    reg clk;
    reg rst;
    reg en;
    reg cpol, cpha;
    reg start;
    reg [W-1:0] m_tx_data;
    wire sclk, cs_n, mosi, miso, miso_oe;
    wire busy;
    wire [W-1:0] m_rx_data;
    wire m_rx_valid;
    wire loaded;
    wire [W-1:0] pad_in, pad_out, pad_oe;
    wire fault;
    wire [2:0] fault_cause;
    wire [7:0] irq_flags;

    spi_master #(.DATA_WIDTH(W), .CLK_DIV(SPI_DIV)) u_host (
        .clk(clk),
        .rst(rst),
        .cpol(cpol),
        .cpha(cpha),
        .sclk(sclk),
        .cs_n(cs_n),
        .mosi(mosi),
        .miso(miso),
        .start(start),
        .tx_data(m_tx_data),
        .busy(busy),
        .rx_data(m_rx_data),
        .rx_valid(m_rx_valid)
    );

    pio_spi_top #(.DATA_WIDTH(W)) dut (
        .clk(clk),
        .rst(rst),
        .cpol(cpol),
        .cpha(cpha),
        .sclk(sclk),
        .cs_n(cs_n),
        .mosi(mosi),
        .miso(miso),
        .miso_oe(miso_oe),
        .en(en),
        .restart(1'b0),
        .clkdiv_restart(1'b0),
        .loaded(loaded),
        .pad_in(pad_in),
        .pad_out(pad_out),
        .pad_oe(pad_oe),
        .clr_fault(1'b0),
        .fault(fault),
        .fault_cause(fault_cause),
        .irq_flags(irq_flags)
    );

    // Pads. Undriven pins read high (pull-up). The RX pin's external level is
    // the TX line in loopback, otherwise the testbench's UART device.
    reg loopback;
    reg drv_line;
    wire tx_line = pad_oe[TXP] ? pad_out[TXP] : 1'b1;
    wire rx_line = loopback ? tx_line : drv_line;
    wire [W-1:0] ext_in = ~(W'(1) << RXP) | (W'(rx_line) << RXP);
    assign pad_in = (pad_oe & pad_out) | (~pad_oe & ext_in);

    wire [5:0] pc = dut.u_sm.pc;

    int cyc;                            // clock cycles (counts on the falling edge)
    always @(negedge clk)
        cyc++;

    // Invariants, counted every cycle and checked at the end of each test.
    //   stalls:   every program instruction is non-blocking, so the SM must
    //             never stall (a stall would freeze both directions).
    //   both_low: TX and RX frames overlapping (full-duplex test).
    //   faults:   no GPIO access may be illegal.
    //   tx_drop:  a TX word other than the idle filler arrived at a full TX
    //             FIFO and was lost.
    int stalls, both_low, faults, tx_drop;
    always @(posedge clk)
        if (!rst) begin
            if (dut.u_sm.active && dut.u_sm.stall)
                stalls++;
            if (!loopback && tx_line === 1'b0 && drv_line === 1'b0)
                both_low++;
            if (fault)
                faults++;
            if (dut.tx_we && dut.tx_count == DEPTH && dut.spi_rx_data != TX_IDLE)
                tx_drop++;
        end

    initial begin
        $dumpfile(`TB_DUMPFILE);
        $dumpvars(0, tb_uart);
    end

`ifdef SV_TEST
    `include "sm_tb_common.svh"

    // ------------------------------------------------------------------------
    // The full-duplex UART program, hand-encoded. The testbench runs the
    // assembled image (test/top/assembly/uart.pio -> programs/uart.hex);
    // test_program checks that both encodings agree. Slots are 4 cycles.
    // Same as the module test except word 10.
    // ------------------------------------------------------------------------

    localparam int A_PUSH = 3, A_IDLE = 4, A_BIT = 11, A_WAITHIGH = 27;
    localparam int WRAP_TOP = 29, WRAP_BOTTOM = 27;
    localparam int A_IRQ = 26;
    bit irq_assembled = 1;              // slot A_IRQ holds "irq 4 rel" (see test_program)

    function automatic [15:0] prog(input int a);
        case (a)
            // Init, runs once. Drive TX high before making it an output.
            0:  prog = i_set(S_PINS, 1);                     // set pins, 1
            1:  prog = i_set(S_PINDIRS, 1);                  // set pindirs, 1
            2:  prog = i_mov(MD_X, MOP_INV, MS_NULL);        // mov x, ~null   (X = idle word)
            // Good frame: push the byte (no-op at init: ISR is empty), then idle.
            3:  prog = i_push(1, 0);                         // push iffull noblock
            // Idle slot: TX, then poll RX for a start bit.
            4:  prog = i_pull(1, 0);                         // idle: pull ifempty noblock
            5:  prog = i_out(O_PINS, 1);                     //       out pins, 1
            6:  prog = dss(i_jmp(C_PIN, A_IDLE), 1);         //       jmp pin idle [1]
            // Start bit seen. One slot sets the bit counter and the RX marker.
            7:  prog = i_pull(1, 0);
            8:  prog = i_out(O_PINS, 1);
            9:  prog = i_set(S_Y, 7);                        // set y, 7
            10: prog = i_mov(MD_ISR, MOP_INV, MS_NULL);      // mov isr, ~null (marker, count 0)
            // Bit loop, 3 slots per bit; the bit is sampled in the third.
            11: prog = i_pull(1, 0);                         // bit: slot 1
            12: prog = dss(i_out(O_PINS, 1), 2);             //      out pins, 1 [2]
            13: prog = i_pull(1, 0);                         //      slot 2
            14: prog = dss(i_out(O_PINS, 1), 2);
            15: prog = i_pull(1, 0);                         //      slot 3
            16: prog = i_out(O_PINS, 1);
            17: prog = i_in(IN_PINS, 1);                     //      in pins, 1
            18: prog = i_jmp(C_Y_DEC, A_BIT);                //      jmp y-- bit
            // Stop bit: two slots, then check the line in the third.
            19: prog = i_pull(1, 0);
            20: prog = dss(i_out(O_PINS, 1), 2);
            21: prog = i_pull(1, 0);
            22: prog = dss(i_out(O_PINS, 1), 2);
            23: prog = i_pull(1, 0);
            24: prog = i_out(O_PINS, 1);
            25: prog = i_jmp(C_PIN, A_PUSH);                 // jmp pin push   (stop bit high)
            26: prog = i_irq(0, 0, 5'h14);                   // irq 4 rel      (framing error)
            // Wait for the line to go high again. Wrap 29 -> 27 loops here.
            27: prog = i_pull(1, 0);                         // waithigh:
            28: prog = i_out(O_PINS, 1);
            29: prog = dss(i_jmp(C_PIN, A_IDLE), 1);         // jmp pin idle [1]
            default: prog = i_jmp(C_ALWAYS, a[4:0]);
        endcase
    endfunction


    `include "top_tb_common.svh"

    // Host side of TX: start bit, data LSB first, stop bit, each bit 3 times,
    // plus two 1s of padding. Sent as 2 TX words, low half first.
    function automatic [31:0] frame_word(input [7:0] data);
        reg [9:0] f;
        f = {1'b1, data, 1'b0};
        frame_word = '1;                                 // bits 31:30: padding
        for (int i = 0; i < 10; i++)
            frame_word[3 * i +: 3] = {3{f[i]}};
    endfunction

    // ------------------------------------------------------------------------
    // The host: a line-rate SPI streamer. While stream_on (or while it still
    // has TX words), it sends one frame per TX word time, taking words from
    // txq (or TX_IDLE when txq is empty) and putting the RX bytes it gets
    // back into rxq. The first two frames go back to back so the TX FIFO
    // always holds one spare word.
    // ------------------------------------------------------------------------

    reg [15:0] txq [$];                 // TX words still to send, in pairs
    reg [7:0] rxq [$];                  // bytes received, not yet taken by the test
    int rx_bad;                         // RX words without the 8'hFF marker
    reg stream_on;
    reg streaming;
    int word_t;                         // clocks per TX word: 64 SM cycles

    initial begin : streamer
        int k, base;
        reg [15:0] w, got;
        streaming = 0;
        stream_on = 0;
        forever begin
            while (!stream_on)
                @(posedge clk);
            streaming = 1;
            k = 0;
            base = 0;
            // Stop only when txq is empty, so the 2 words of a byte are never split.
            while (stream_on || txq.size() != 0) begin
                if (k == 1)
                    base = cyc;
                else if (k >= 2)
                    while (cyc < base + (k - 1) * word_t)
                        @(posedge clk);
                w = (txq.size() != 0) ? txq.pop_front() : TX_IDLE;
                spi_xfer(w, got);
                if (got != 16'h0000) begin
                    if (got[7:0] != 8'hFF)
                        rx_bad++;
                    rxq.push_back(got[15:8]);
                end
                k++;
            end
            streaming = 0;
        end
    end

    task automatic stream_start();
        stream_on = 1;
        while (!streaming)
            step(1);
    endtask

    task automatic stream_stop();
        stream_on = 0;
        while (streaming)
            step(1);
    endtask

    // The host queues a byte: its 2 TX words go out on consecutive frames.
    task automatic tx_put(input [7:0] b);
        reg [31:0] fw;
        fw = frame_word(b);
        txq.push_back(fw[15:0]);
        txq.push_back(fw[31:16]);
    endtask

    // Wait for all queued TX words to have been sent over SPI.
    task automatic tx_flush();
        int guard;
        guard = 0;
        while (txq.size() != 0) begin
            step(1);
            if (++guard > 200000)
                $fatal(1, "host never sent its TX words");
        end
    endtask

    // Take the next received byte, waiting up to max_cycles for one.
    task automatic rx_get(output [7:0] b, input int max_cycles);
        int guard;
        guard = 0;
        while (rxq.size() == 0) begin
            step(1);
            if (++guard > max_cycles)
                $fatal(1, "host: no RX byte within %0d cycles", max_cycles);
        end
        b = rxq.pop_front();
    endtask

    // ------------------------------------------------------------------------
    // Line helpers (same as the module test)
    // ------------------------------------------------------------------------

    // Watch one UART frame on the TX line: start bit, 8 data bits LSB
    // first, stop bit, each exactly bit_cycles long. Returns the byte and
    // how many idle-high cycles came before the start bit. Returns at the
    // last cycle of the stop bit.
    task automatic uart_frame(input int bit_cycles, output [7:0] data, output int idle);
        reg [9:0] frame;
        idle = 0;
        while (tx_line !== 1'b0) begin
            step(1);
            if (++idle > 200000)
                $fatal(1, "UART TX: no start bit");
        end
        for (int b = 0; b < 10; b++) begin
            frame[b] = tx_line;
            for (int c = 0; c < bit_cycles; c++) begin
                if (tx_line !== frame[b])
                    $fatal(1, "UART TX: bit %0d changed after %0d of %0d cycles", b, c, bit_cycles);
                if (b < 9 || c < bit_cycles - 1)
                    step(1);
            end
        end
        if (frame[0] !== 1'b0 || frame[9] !== 1'b1)
            $fatal(1, "UART TX: bad start/stop bits %b", frame);
        data = frame[8:1];
    endtask

    // The external device sends one frame on the RX line. stop = 0 makes a
    // bad stop bit. The line stays at the stop level afterwards.
    task automatic drive_frame(input [7:0] data, input int bit_cycles, input stop);
        reg [9:0] f;
        f = {stop, data, 1'b0};
        for (int b = 0; b < 10; b++) begin
            drv_line = f[b];
            step(bit_cycles);
        end
    endtask

    function automatic bit in_idle(input [5:0] p);
        in_idle = (p >= A_IDLE && p <= A_IDLE + 2);
    endfunction
    function automatic bit in_waithigh(input [5:0] p);
        in_waithigh = (p >= A_WAITHIGH && p <= WRAP_TOP);
    endfunction

    // ------------------------------------------------------------------------
    // Reset and load
    // ------------------------------------------------------------------------

    // Reset the chip and the host, load the program over SPI in the given SPI
    // mode, and start streaming (the host idles the TX line). div is the
    // clock divisor as 16.8 fixed point ({int, frac}); it must be >= 2.5.
    task automatic reset_all(input [23:0] div, input pol, input pha);
        stream_stop();
        txq.delete();
        rxq.delete();
        en = 1;
        loopback = 1;
        drv_line = 1;
        load_hex(clkdiv_f(div[23:8], div[7:0]));
        spi_reset(pol, pha);
        spi_load();
        step(40);                       // boot: config words 32-39, then init
        word_t = (64 * div) >> 8;
        stalls = 0;
        both_low = 0;
        faults = 0;
        tx_drop = 0;
        rx_bad = 0;
        stream_start();
    endtask

    // Checks every test ends with.
    task automatic check_clean(input string what, input bit no_stall);
        check(faults, 0, {what, ": no GPIO fault"});
        check(tx_drop, 0, {what, ": no TX word lost"});
        check(rx_bad, 0, {what, ": every RX word has the marker"});
        if (no_stall)
            check(stalls, 0, {what, ": never stalls"});
    endtask

    reg [7:0] pattern [0:7];
    reg [7:0] other [0:7];
    initial begin
        pattern[0] = 8'h55; pattern[1] = 8'h00; pattern[2] = 8'hFF; pattern[3] = 8'h01;
        pattern[4] = 8'h80; pattern[5] = 8'hA5; pattern[6] = 8'h3C; pattern[7] = 8'hC3;
        other[0] = 8'h96; other[1] = 8'h69; other[2] = 8'hF0; other[3] = 8'h0F;
        other[4] = 8'h7E; other[5] = 8'h81; other[6] = 8'h33; other[7] = 8'hCC;
    end

    // ------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------

    // 1. The assembled image matches the hand encoding and the config the
    //    testbench is built around; frame_word layout. Slot 26 ("irq 4 rel")
    //    may be a NOP: the assembler treats IRQ as reserved. Then the
    //    framing-error flag is never set, and the flag checks expect 0.
    task automatic test_program();
        load_hex(clkdiv_f(3, 0));
        for (int a = 0; a < 32; a++)
            if (a == A_IRQ && img[a] == NOP)
                irq_assembled = 0;
            else
                check(img[a], prog(a), $sformatf("%s: program word %0d", hex_path, a));
        check_config(execctrl_f(0, 0, RXP, 5'd0, WRAP_TOP, WRAP_BOTTOM, 0, 0),
                     shiftctrl_f(16, 8, 1, 1, 0, 0),    // 16 TX bits per word, 8 RX bits
                     pinctrl_f(0, 1, 1, RXP, 0, TXP, TXP)); // SET, OUT on TXP; IN_BASE = RXP
        if (!irq_assembled)
            $display("NOTE: %s slot %0d is a NOP (assembler has no IRQ); framing-error flag expected to stay 0",
                     hex_path, A_IRQ);
        check(frame_word(8'h96), 32'b11_111_111_000_000_111_000_111_111_000_000,
              "frame_word(0x96)");
    endtask

    // 2. TX with the RX line idle: pin directions, idle level, exact bit
    //    timing, data, and back-to-back frames.
    task automatic test_tx(input int div);
        reg [7:0] b;
        int idle;
        string what;
        what = $sformatf("tx div %0d", div);
        reset_all(div[15:0] << 8, 0, 0);
        loopback = 0;
        check(pad_oe & BIDIR, 16'h1 << TXP, {what, ": only TXP is a bidirectional output"});
        check(tx_line, 1, {what, ": idle high"});
        step(40 * div);
        check(tx_line, 1, {what, ": still idle"});
        for (int i = 0; i < 8; i++)
            tx_put(pattern[i]);
        for (int i = 0; i < 8; i++) begin
            uart_frame(BIT * div, b, idle);
            check(b, pattern[i], $sformatf("%s: byte %0d", what, i));
            if (i > 0)                  // only the 2 padding slots between frames
                check(idle, 1 + PAD * div, {what, ": back-to-back gap"});
        end
        step(30 * div);
        check(tx_line, 1, {what, ": idle after frames"});
        check(rxq.size(), 0, {what, ": nothing received"});
        check(irq_flags, 0, {what, ": no framing error"});
        check(pad_oe & BIDIR, 16'h1 << TXP, {what, ": directions unchanged"});
        check_clean(what, 1);
    endtask

    // 3. RX from the external device, with the frame starting at every
    //    possible cycle offset relative to the SM's slots.
    task automatic test_rx_phases(input int div);
        reg [7:0] b;
        int bc;
        string what;
        what = $sformatf("rx div %0d", div);
        bc = BIT * div;
        reset_all(div[15:0] << 8, 0, 0);
        loopback = 0;
        step(5);
        for (int off = 0; off < bc; off++) begin
            step(off);
            drive_frame(other[off % 8], bc, 1);
            rx_get(b, 4 * bc + 3 * word_t + 400);
            check(b, other[off % 8], $sformatf("%s: offset %0d", what, off));
        end
        step(2 * bc + 3 * word_t + 400);
        check(rxq.size(), 0, {what, ": no extra bytes"});
        check(irq_flags, 0, {what, ": no framing error"});
        check(tx_line, 1, {what, ": TX stays idle"});
        check_clean(what, 1);
    endtask

    // 4. Full duplex: the host sends 8 bytes while the external device sends
    //    8 different bytes, at the same time and with unrelated timing.
    task automatic test_full_duplex(input int div);
        int bc;
        string what;
        what = $sformatf("duplex div %0d", div);
        bc = BIT * div;
        reset_all(div[15:0] << 8, 0, 0);
        loopback = 0;
        step(5);
        for (int i = 0; i < 8; i++)
            tx_put(pattern[i]);
        fork
            begin : watch_tx
                reg [7:0] b;
                int idle;
                for (int i = 0; i < 8; i++) begin
                    uart_frame(bc, b, idle);
                    check(b, pattern[i], $sformatf("%s: TX byte %0d", what, i));
                end
            end
            begin : device_tx
                step(7);                            // start mid-slot, mid-TX-bit
                for (int i = 0; i < 8; i++) begin
                    drive_frame(other[i], bc, 1);
                    step(i);                        // vary the phase frame to frame
                end
            end
            begin : host_rx
                reg [7:0] b;
                for (int i = 0; i < 8; i++) begin
                    rx_get(b, 20 * bc + 3 * word_t + 400);
                    check(b, other[i], $sformatf("%s: RX byte %0d", what, i));
                end
            end
        join
        check(both_low > 10 * bc, 1, {what, ": frames overlapped"});
        check(irq_flags, 0, {what, ": no framing error"});
        check_clean(what, 1);
    endtask

    // 5. Loopback TX -> RX on the same SM, in a given SPI mode.
    task automatic test_loopback(input [23:0] div, input pol, input pha, input string name);
        reg [7:0] b;
        string what;
        what = {"loopback ", name};
        reset_all(div, pol, pha);
        for (int g = 0; g < 2; g++) begin
            for (int i = 0; i < 4; i++)
                tx_put(pattern[4 * g + i]);
            for (int i = 0; i < 4; i++) begin
                rx_get(b, 2000 * (div >> 8) + 2000);
                check(b, pattern[4 * g + i], $sformatf("%s: byte %0d", what, 4 * g + i));
            end
        end
        step(40 * (div >> 8) + 3 * word_t + 400);
        check(rxq.size(), 0, {what, ": no extra bytes"});
        check(irq_flags, 0, {what, ": no framing error"});
        check(in_idle(pc), 1, {what, ": RX back to idle"});
        check_clean(what, 1);
    endtask

    // 6. Framing error: a low stop bit sets IRQ flag 4 rel, pushes nothing,
    //    and RX waits for the line to go high. TX keeps working meanwhile.
    //    The flag is sticky: the host has no way to clear it.
    task automatic test_rx_framing(input int div);
        reg [7:0] b;
        int bc, idle;
        string what;
        what = $sformatf("framing div %0d", div);
        bc = BIT * div;
        reset_all(div[15:0] << 8, 0, 0);
        loopback = 0;
        step(5);
        drive_frame(8'h96, bc, 1);
        rx_get(b, 4 * bc + 3 * word_t + 400);
        check(b, 8'h96, {what, ": good byte"});

        drive_frame(8'h00, bc, 0);           // break: stop bit low, line held low
        step(2 * bc);
        check(irq_flags, irq_assembled ? 8'h1 << ERR_FLAG : 8'h0, {what, ": error flag"});
        check(in_waithigh(pc), 1, {what, ": waiting for line high"});
        tx_put(8'hA5);                       // TX still runs during the break
        uart_frame(bc, b, idle);
        check(b, 8'hA5, {what, ": TX during break"});
        check(in_waithigh(pc), 1, {what, ": still waiting"});
        step(3 * word_t + 400);
        check(rxq.size(), 0, {what, ": bad frame not pushed"});

        drv_line = 1;
        step(bc);
        check(in_idle(pc), 1, {what, ": recovered"});
        drive_frame(8'h69, bc, 1);
        rx_get(b, 4 * bc + 3 * word_t + 400);
        check(b, 8'h69, {what, ": byte after error"});
        check(irq_flags, irq_assembled ? 8'h1 << ERR_FLAG : 8'h0,
              {what, ": flag still set (host cannot clear it)"});
        check_clean(what, 1);
    endtask

    // 7. RX FIFO full: the host stops sending frames, so nothing is read.
    //    PUSH is non-blocking: bytes 1-DEPTH are kept, later ones are dropped, and
    //    the SM never stalls.
    task automatic test_rx_fifo_full(input int div);
        reg [7:0] b;
        int bc;
        string what;
        what = $sformatf("rx full div %0d", div);
        bc = BIT * div;
        reset_all(div[15:0] << 8, 0, 0);
        loopback = 0;
        stream_stop();
        step(5);
        for (int i = 0; i < DEPTH + 2; i++)
            drive_frame(other[i % 8] ^ 8'(i), bc, 1);
        step(4 * bc);
        check(dut.rx_count, DEPTH, {what, ": RX FIFO full"});
        stream_start();
        for (int i = 0; i < DEPTH; i++) begin
            rx_get(b, 3 * word_t + 400);
            check(b, other[i % 8] ^ 8'(i), $sformatf("%s: byte %0d", what, i));
        end
        step(4 * word_t + 400);
        check(rxq.size(), 0, {what, ": the last 2 bytes were dropped"});
        drive_frame(8'h3C, bc, 1);
        rx_get(b, 4 * bc + 3 * word_t + 400);
        check(b, 8'h3C, {what, ": receives again after reading"});
        check_clean(what, 1);
    endtask

    initial begin
        #500ms;
        $fatal(1, "timeout");
    end

    initial begin
        rst = 1;
        en = 1;
        cpol = 0;
        cpha = 0;
        start = 0;
        m_tx_data = '0;
        loopback = 1;
        drv_line = 1;
        test_program();
        test_tx(3);
        test_tx(4);
        test_rx_phases(3);
        test_rx_phases(4);
        test_full_duplex(3);
        test_full_duplex(4);
        test_loopback(24'h0300, 0, 0, "div 3");
        test_loopback(24'h0280, 0, 0, "div 2.5");
        test_loopback(24'h0400, 1, 1, "div 4, SPI mode 3");
        test_rx_framing(3);
        test_rx_framing(4);
        test_rx_fifo_full(3);
        stream_stop();

        $display("Top UART SystemVerilog test passed");
        $finish;
    end
`endif
endmodule
