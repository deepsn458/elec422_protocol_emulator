`timescale 1ns/1ps
`ifndef TB_DUMPFILE
`define TB_DUMPFILE "tb_spi.fst"
`endif

// Top-level SPI test: SPI host (spi_master) -> pio_spi_top -> SPI peripheral.
//
// Adapted from test/modules/tb_sm_spi.sv. Same mode-0, 8-bit, MSB-first SPI
// controller program (MISO GPIO 4, MOSI 5, SCK 6, CS_N 7), the same
// peripheral (spi_slave, 8 bits) and the same independent bus monitor. Here
// the program (test/top/programs/spi.hex, assembled from
// test/top/assembly/spi.pio) is loaded over SPI, TX words reach the SM
// through the SPI slave and the real TX FIFO, RX words come back on MISO
// from the real RX FIFO, and the pins go through the gpio_controller. See
// README.md.
//
// There are two SPI links in this testbench:
//   host link:   spi_master (u_host) -> pio_spi_top's spi_slave, 16 bits,
//                mode set by cpol/cpha. Carries the program, then TX/RX words.
//   device link: the PIO program (controller) -> spi_slave (u_periph),
//                8 bits, mode 0, on GPIO 4-7. This is the bus under test.
//
// Changes from the module test, all forced by the top level:
//   * Every host frame pushes a TX word, including frames that only read.
//     TX words gained a VALID bit: {1'b1, byte, 7'b0} is a byte, and
//     16'h0000 is a no-op the program pulls and skips (no chip select).
//     2 extra instructions ("out x, 1" + "jmp !x").
//   * RX words need a marker. pio_spi_top returns 0 when the RX FIFO is
//     empty, and a received 0x00 would also be 0. "mov isr, ~null" replaces
//     "mov isr, null", so a received byte b arrives as {8'hFF, b}. Same
//     instruction count, so the bus timing is unchanged.
//   * The host can't see FIFO levels. It keeps at most `win` bytes in flight
//     (sent, RX word not yet back) and polls with no-ops.
// The program grows from 11 to 13 words.

module tb_spi;
    localparam int W = 16;              // pio_spi_top DATA_WIDTH
    localparam int DEPTH = 8;           // pio_spi_top FIFO_DEPTH
    localparam int MISO_P = 4;
    localparam int MOSI_P = 5;
    localparam int SCK_P = 6;
    localparam int CSN_P = 7;
    localparam [W-1:0] SPI_PINS = 16'h00F0;
    localparam int SPI_DIV = 4;         // spi_master clocks per SCLK half period
    localparam [15:0] CMD_NOP = 16'h0000;
    localparam int GUARD = 20000;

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

    wire [5:0] pc = dut.u_sm.pc;

    // ------------------------------------------------------------------------
    // Device link: the peripheral. CS_N reads high and SCK/MOSI low until
    // the program enables their output drivers.
    // ------------------------------------------------------------------------
    wire spi_cs_n = pad_oe[CSN_P] ? pad_out[CSN_P] : 1'b1;
    wire spi_sck = pad_oe[SCK_P] ? pad_out[SCK_P] : 1'b0;
    wire spi_mosi = pad_oe[MOSI_P] ? pad_out[MOSI_P] : 1'b0;
    wire p_miso, p_miso_oe, p_rx_valid;
    wire [7:0] p_rx_data;
    reg [7:0] p_tx_data;                // the peripheral's reply byte
    reg loopback;                       // MISO = MOSI instead of the peripheral

    spi_slave #(.DATA_WIDTH(8)) u_periph (
        .clk(clk), .rst(rst), .cpol(1'b0), .cpha(1'b0),
        .sclk(spi_sck), .cs_n(spi_cs_n), .mosi(spi_mosi),
        .miso(p_miso), .miso_oe(p_miso_oe),
        .tx_data(p_tx_data), .rx_data(p_rx_data),
        .rx_valid(p_rx_valid), .loaded()
    );

    wire miso_line = loopback ? spi_mosi : (p_miso_oe ? p_miso : 1'b0);
    // Driven pads read back their own level; MISO comes from the device link.
    assign pad_in = (pad_out & pad_oe & ~(W'(1) << MISO_P)) | (W'(miso_line) << MISO_P);

    initial begin
        $dumpfile(`TB_DUMPFILE);
        $dumpvars(0, tb_spi);
    end

`ifdef SV_TEST
    `include "sm_tb_common.svh"

    // ------------------------------------------------------------------------
    // The SPI controller program, hand-encoded. The testbench runs the
    // assembled image (test/top/assembly/spi.pio -> programs/spi.hex);
    // test_program checks that both encodings agree. Side-set is 2 bits +
    // enable (bit 0 = SCK, bit 1 = CS_N), leaving 2 delay bits.
    // Same as the module test plus words 3-4 (skip no-op words); word 5 is
    // "mov isr, ~null" instead of "mov isr, null".
    // ------------------------------------------------------------------------

    localparam int A_PULL = 2, A_BIT = 7, A_PUSH = 12;
    localparam int WRAP_TOP = 12, WRAP_BOTTOM = A_PULL;
    localparam [1:0] IDLE = 2, SEL_LO = 0, SEL_HI = 1;   // side-set values

    function automatic [15:0] sd(input [15:0] ins, input [1:0] side, input [1:0] d);
        sd = dss(ins, {1'b1, side, d});
    endfunction

    function automatic [15:0] prog(input int a);
        case (a)
            0:  prog = sd(i_set(S_PINS, 8), IDLE, 0);              // set pins, 8 side 2
            1:  prog = sd(i_set(S_PINDIRS, 14), IDLE, 0);          // set pindirs, 14 side 2
            2:  prog = sd(i_pull(0, 1), IDLE, 0);                  // pull block side 2
            3:  prog = sd(i_out(O_X, 1), IDLE, 0);                 // out x, 1 side 2 (X = VALID)
            4:  prog = sd(i_jmp(C_NOT_X, A_PULL), IDLE, 0);        // jmp !x pull side 2
            5:  prog = sd(i_mov(MD_ISR, MOP_INV, MS_NULL), IDLE, 0); // mov isr, ~null side 2
            6:  prog = sd(i_set(S_X, 7), SEL_LO, 1);               // set x, 7 side 0 [1]
            7:  prog = sd(i_out(O_PINS, 1), SEL_LO, 2);            // bit: out pins, 1 side 0 [2]
            8:  prog = sd(i_in(IN_PINS, 1), SEL_HI, 1);            //      in pins, 1 side 1 [1]
            9:  prog = sd(i_jmp(C_X_DEC, A_BIT), SEL_HI, 0);       //      jmp x-- bit side 1
            10: prog = sd(NOP, SEL_LO, 1);                         // nop side 0 [1]
            11: prog = sd(NOP, IDLE, 1);                           // nop side 2 [1]
            12: prog = sd(i_push(0, 1), IDLE, 0);                  // push block side 2
            default: prog = NOP;                                   // padding, never reached
        endcase
    endfunction

    `include "top_tb_common.svh"

    // Host TX word for one byte, and the RX word that comes back.
    function automatic [15:0] cmd(input [7:0] data);
        cmd = {1'b1, data, 7'd0};
    endfunction
    function automatic [15:0] rx_word(input [7:0] data);
        rx_word = {8'hFF, data};
    endfunction

    // ------------------------------------------------------------------------
    // Device-link monitor (same rules as the module test), plus the top-level
    // rules. Bus timing is in SM cycles, so fractional divisors work.
    //   faults:  GPIO fault raised
    //   pin_err: the SM touched a pin outside GPIO 4-7
    //   tx_drop: a real TX word (not a no-op) arrived at a full TX FIFO
    // ------------------------------------------------------------------------
    bit checking;
    int sm_cycles, frame_count, slave_count;
    int pull_stalls, push_stalls;
    int faults, pin_err, tx_drop;
    reg [7:0] wire_bytes [0:63];        // bytes seen on MOSI
    reg [7:0] slave_bytes [0:63];       // bytes the peripheral decoded
    bit previous_cs, previous_sck, previous_mosi;
    int bit_count, last_edge, selected_at;
    reg [7:0] sampled_byte;

    always @(posedge clk) begin
        if (checking && !rst) begin
            if (dut.u_sm.ce)
                sm_cycles++;
            if (fault)
                faults++;
            if (((dut.pins_we | dut.dirs_we | dut.pins_re) & ~SPI_PINS) != '0)
                pin_err++;
            if (dut.tx_we && dut.tx_count == DEPTH && dut.spi_rx_data != CMD_NOP)
                tx_drop++;
            if (dut.tx_pop && dut.tx_empty)
                $fatal(1, "TX FIFO underflow");
            if (dut.rx_push && dut.rx_full)
                $fatal(1, "RX FIFO overflow");
            if (pc >= 32)
                $fatal(1, "Execution entered config memory, PC=%0d", pc);
            if (irq_flags != 0)
                $fatal(1, "Unexpected IRQ flag %h", irq_flags);
            if (dut.u_sm.active && dut.u_sm.stall) begin
                if (pc == A_PULL)
                    pull_stalls++;
                else if (pc == A_PUSH)
                    push_stalls++;
                else
                    $fatal(1, "Unexpected stall at PC=%0d", pc);
                if (!spi_cs_n || spi_sck)
                    $fatal(1, "Blocking FIFO operation did not leave SPI idle");
            end
            if (p_rx_valid) begin
                if (slave_count == 64)
                    $fatal(1, "Too many peripheral words");
                slave_bytes[slave_count] = p_rx_data;
                slave_count++;
            end
        end

        #2; // the GPIO registers have applied the current SM instruction
        if (checking && !rst) begin
            if (previous_cs && !spi_cs_n) begin
                if (spi_sck)
                    $fatal(1, "Mode 0 requires SCK low at chip select");
                bit_count = 0;
                sampled_byte = 0;
                selected_at = sm_cycles;
                last_edge = sm_cycles;
            end
            if (!spi_cs_n && !previous_sck && spi_sck) begin
                if (bit_count == 0)
                    check(sm_cycles - selected_at, 5, "First-bit setup cycles");
                else
                    check(sm_cycles - last_edge, 3, "SCK low cycles");
                sampled_byte = {sampled_byte[6:0], spi_mosi};
                bit_count++;
                if (bit_count > 8)
                    $fatal(1, "More than eight SPI bits");
                last_edge = sm_cycles;
            end
            if (!spi_cs_n && previous_sck && !spi_sck) begin
                check(sm_cycles - last_edge, 3, "SCK high cycles");
                last_edge = sm_cycles;
            end
            if (!spi_cs_n && previous_sck && spi_sck && previous_mosi != spi_mosi)
                $fatal(1, "MOSI changed during the high clock phase");
            if (!previous_cs && spi_cs_n) begin
                check(bit_count, 8, "Bits per chip select");
                check(spi_sck, 0, "SCK low at chip deselect");
                check(sm_cycles - last_edge, 2, "CS hold after the final falling edge");
                if (frame_count == 64)
                    $fatal(1, "Too many SPI frames");
                wire_bytes[frame_count] = sampled_byte;
                frame_count++;
            end
            if (spi_cs_n && spi_sck)
                $fatal(1, "SCK high while SPI idle");
            previous_cs = spi_cs_n;
            previous_sck = spi_sck;
            previous_mosi = spi_mosi;
        end
    end

    // ------------------------------------------------------------------------
    // Reset, load and the host
    // ------------------------------------------------------------------------

    // A transfer: the bytes to send, the peripheral's replies, and the RX
    // words that come back.
    reg [7:0] txb [0:63];
    reg [7:0] reply [0:63];
    reg [15:0] rxw [0:63];
    int ntx;
    int win;                            // bytes in flight (sent, RX word not yet back)
    int hold_len;                       // host sends no frames for hold_len cycles after the last byte
    reg in_hold;
    bit set_reply;                      // load reply[i] into the peripheral before sending byte i (win 1)
    int run_got;                        // RX words received so far in run()

    // Reset the chip and the host, load the program over SPI in the given SPI
    // mode, and let it boot. div is the clock divisor as 16.8 fixed point.
    task automatic reset_all(input [23:0] div, input pol, input pha);
        checking = 0;
        en = 1;
        loopback = 0;
        p_tx_data = 0;
        load_hex(clkdiv_f(div[23:8], div[7:0]));
        spi_reset(pol, pha);
        spi_load();
        step(40);                       // boot: config words 32-39, then init
        check(dut.u_sm.clkdiv, {img[33], img[32]}, "Loaded CLKDIV");
        check(dut.u_sm.execctrl, {img[35], img[34]}, "Loaded EXECCTRL");
        check(dut.u_sm.shiftctrl, {img[37], img[36]}, "Loaded SHIFTCTRL");
        check(dut.u_sm.pinctrl, {img[39], img[38]}, "Loaded PINCTRL");
        sm_cycles = 0;
        frame_count = 0;
        slave_count = 0;
        pull_stalls = 0;
        push_stalls = 0;
        faults = 0;
        pin_err = 0;
        tx_drop = 0;
        bit_count = 0;
        previous_cs = 1;
        previous_sck = 0;
        previous_mosi = 0;
        checking = 1;
        ntx = 0;
        win = 1;
        hold_len = 0;
        in_hold = 0;
        set_reply = 0;
    endtask

    // Done: SM back at "pull block" with nothing to pull, bus idle.
    task automatic wait_idle(input string what);
        int guard;
        guard = 0;
        while (!(pc == A_PULL && dut.tx_count == 0 && pad_oe[7:4] === 4'b1110 &&
                 spi_cs_n && !spi_sck)) begin
            step(1);
            if (++guard > GUARD)
                $fatal(1, "%s: SM did not return to idle", what);
        end
        step(4);
    endtask


    // Send txb[0..ntx-1], at most `win` in flight, and collect one RX word
    // per byte. Frames that carry no byte carry CMD_NOP. Afterwards, one
    // more frame must find the RX FIFO empty.
    task automatic run(input string what);
        int sent, guard;
        reg hold_done;
        reg [15:0] w, r;
        sent = 0;
        run_got = 0;
        guard = 0;
        hold_done = 0;
        while (run_got < ntx) begin
            if (sent == ntx && hold_len > 0 && !hold_done) begin
                in_hold = 1;
                step(hold_len);
                in_hold = 0;
                hold_done = 1;
            end
            if (sent < ntx && sent - run_got < win) begin
                if (set_reply)
                    p_tx_data = reply[sent];
                w = cmd(txb[sent]);
                sent++;
            end else
                w = CMD_NOP;
            spi_xfer(w, r);
            if (r != 16'h0000) begin
                check(r[15:8], 8'hFF, $sformatf("%s: RX word %0d marker", what, run_got));
                rxw[run_got] = r;
                run_got++;
            end
            if (++guard > 5000)
                $fatal(1, "%s: only %0d of %0d RX words", what, run_got, ntx);
        end
        wait_idle(what);
        spi_xfer(CMD_NOP, r);
        check(r, 0, {what, ": no extra RX word"});
        wait_idle(what);
    endtask

    // Device link carried exactly txb[0..n-1], and the peripheral decoded the
    // same bytes.
    task automatic check_frames(input string what, input int n);
        check(frame_count, n, {what, ": chip selects"});
        check(slave_count, n, {what, ": peripheral words"});
        for (int i = 0; i < n; i++) begin
            check(wire_bytes[i], txb[i], $sformatf("%s: MOSI byte %0d", what, i));
            check(slave_bytes[i], txb[i], $sformatf("%s: peripheral byte %0d", what, i));
        end
    endtask

    task automatic check_clean(input string what);
        check(faults, 0, {what, ": no GPIO fault"});
        check(pin_err, 0, {what, ": only GPIO 4-7 used"});
        check(tx_drop, 0, {what, ": no TX word lost"});
    endtask

    reg [7:0] pattern [0:7];
    reg [7:0] response [0:7];
    initial begin
        pattern[0] = 8'h55; pattern[1] = 8'h00; pattern[2] = 8'hFF; pattern[3] = 8'h01;
        pattern[4] = 8'h80; pattern[5] = 8'hA5; pattern[6] = 8'h3C; pattern[7] = 8'hC3;
        response[0] = 8'h96; response[1] = 8'h69; response[2] = 8'hF0; response[3] = 8'h0F;
        response[4] = 8'h00; response[5] = 8'h81; response[6] = 8'h33; response[7] = 8'hCC;
    end

    // ------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------

    // 1. The assembled image matches the hand encoding and the config the
    //    testbench is built around; word layouts.
    task automatic test_program();
        load_hex(clkdiv_f(4, 0));
        for (int a = 0; a < 32; a++)
            check(img[a], prog(a), $sformatf("%s: program word %0d", hex_path, a));
        // SIDESET_COUNT 3 (enable + SCK + CS_N) from GPIO 6; SET 4 pins from
        // GPIO 4; OUT 1 pin (MOSI); IN_BASE = MISO.
        check_config(execctrl_f(1, 0, 5'd0, 5'd0, WRAP_TOP, WRAP_BOTTOM, 0, 0),
                     shiftctrl_f(8, 8, 0, 0, 0, 0),     // shift left (MSB first)
                     pinctrl_f(3, 4, 1, MISO_P, SCK_P, MISO_P, MOSI_P));
        check(cmd(8'hA5), 16'b1_10100101_0000000, "cmd(A5)");
        check(rx_word(8'h00), 16'hFF00, "rx_word(00) is not 0");
    endtask

    // 2. Idle: after the load CS_N is high, SCK low, MISO an input, and the
    //    SM waits at "pull block". No-op frames select nothing and return
    //    nothing.
    task automatic test_idle();
        reg [15:0] r;
        reset_all(24'h0400, 0, 0);
        step(200);
        check(pad_oe[7:4], 4'b1110, "idle: MISO input, MOSI/SCK/CS_N outputs");
        check(spi_cs_n, 1, "idle: CS_N high");
        check(spi_sck, 0, "idle: SCK low");
        check(pc, A_PULL, "idle: waiting at pull");
        check(pull_stalls > 0, 1, "idle: pull is stalled");
        for (int i = 0; i < 8; i++) begin
            spi_xfer(CMD_NOP, r);
            check(r, 0, $sformatf("idle: no-op frame %0d returns nothing", i));
        end
        step(100);
        check(pc, A_PULL, "idle: back at pull after the no-ops");
        check(dut.tx_count, 0, "idle: no-ops consumed");
        check(frame_count, 0, "idle: no chip select");
        check_clean("idle");
    endtask

    // 3. Full duplex, one byte in flight: 8 bytes out, the peripheral
    //    replies with 8 different bytes (including 0x00). The divisor must
    //    be >= 2 here: spi_slave synchronizes SCK through 2 flops, so at
    //    divisor 1 its MISO bit arrives after the SM samples it.
    task automatic test_full_duplex(input [23:0] div, input pol, input pha, input string name);
        string what;
        what = {"full duplex ", name};
        reset_all(div, pol, pha);
        for (int i = 0; i < 8; i++) begin
            txb[i] = pattern[i];
            reply[i] = response[i];
        end
        ntx = 8;
        set_reply = 1;
        run(what);
        for (int i = 0; i < 8; i++)
            check(rxw[i], rx_word(response[i]), $sformatf("%s: RX word %0d", what, i));
        check_frames(what, 8);
        check_clean(what);
    endtask

    // 4. Loopback (MISO = MOSI), 4 bytes in flight: the host keeps the TX
    //    FIFO busy while reading results, so both FIFOs wrap.
    task automatic test_loopback(input [23:0] div, input string name);
        string what;
        what = {"loopback ", name};
        reset_all(div, 0, 0);
        loopback = 1;
        for (int i = 0; i < 16; i++)
            txb[i] = pattern[i % 8] ^ 8'(i);
        ntx = 16;
        win = 4;
        run(what);
        for (int i = 0; i < 16; i++)
            check(rxw[i], rx_word(txb[i]), $sformatf("%s: RX word %0d", what, i));
        check_frames(what, 16);
        check_clean(what);
    endtask

    // 5. RX FIFO full: the host sends 12 bytes back to back, then sends no
    //    frames for a while, so nothing more is read. (Frames that carry the
    //    later bytes already return the first RX words; run_got counts
    //    them.) The RX FIFO fills, and the SM stalls at "push block" with
    //    the next byte in ISR and the bus idle. No new transfer starts until
    //    the host reads, and nothing is lost.
    task automatic test_rx_full();
        string what;
        int guard, done;
        what = "RX full";
        reset_all(24'h0800, 0, 0);     // div 8: bytes are slower than SPI frames
        p_tx_data = 8'h96;
        for (int i = 0; i < DEPTH + 4; i++)
            txb[i] = pattern[i % 8] ^ 8'(i);
        ntx = DEPTH + 4;
        win = DEPTH + 4;
        hold_len = 10000;
        fork
            run(what);
            begin
                while (!in_hold)
                    step(1);
                guard = 0;
                while (push_stalls == 0) begin
                    step(1);
                    if (++guard > hold_len)
                        $fatal(1, "%s: SM never stalled at push (%0d RX words read early)",
                               what, run_got);
                end
                done = run_got + DEPTH + 1; // read early + RX FIFO + 1 in ISR
                check(dut.rx_count, DEPTH, {what, ": RX FIFO full"});
                check(pc, A_PUSH, {what, ": SM waits at push"});
                check(dut.u_sm.isr_q, rx_word(8'h96), {what, ": next byte waits in ISR"});
                check(frame_count, done, {what, ": transfers done before the stall"});
                step(1000);
                check(frame_count, done, {what, ": no transfer while RX is full"});
                check(dut.tx_count, ntx - done, {what, ": the rest wait in the TX FIFO"});
                check(spi_cs_n, 1, {what, ": CS_N high while stalled"});
            end
        join
        for (int i = 0; i < DEPTH + 4; i++)
            check(rxw[i], rx_word(8'h96), $sformatf("%s: RX word %0d", what, i));
        check_frames(what, DEPTH + 4);
        // One more byte after recovering.
        txb[0] = pattern[5];
        ntx = 1;
        win = 1;
        hold_len = 0;
        frame_count = 0;
        slave_count = 0;
        run(what);
        check(rxw[0], rx_word(8'h96), {what, ": byte after recovery"});
        check_frames(what, 1);
        check_clean(what);
    endtask

    initial begin
        #50ms;
        $fatal(1, "timeout");
    end

    initial begin
        rst = 1;
        en = 1;
        cpol = 0;
        cpha = 0;
        start = 0;
        m_tx_data = '0;
        checking = 0;
        loopback = 0;
        p_tx_data = 0;
        test_program();
        test_idle();
        test_full_duplex(24'h0400, 0, 0, "div 4");
        test_full_duplex(24'h0200, 0, 0, "div 2");
        test_full_duplex(24'h0280, 0, 0, "div 2.5");
        test_full_duplex(24'h0400, 1, 1, "div 4, SPI mode 3");
        test_loopback(24'h0400, "div 4");
        test_loopback(24'h0100, "div 1");
        test_rx_full();

        $display("Top SPI SystemVerilog test passed");
        $finish;
    end
`endif
endmodule
