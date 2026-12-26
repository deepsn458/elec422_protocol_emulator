`timescale 1ns/1ps
`ifndef TB_DUMPFILE
`define TB_DUMPFILE "tb_i2c.fst"
`endif

// Top-level I2C test: SPI host (spi_master) -> pio_spi_top -> I2C bus.
//
// Adapted from test/modules/tb_sm_i2c.sv. Same open-drain I2C controller
// program (SDA on GPIO 4, SCL on GPIO 5, both bidirectional; the SM only
// changes pin directions), the same target device model at address 0x50
// and the same independent bus monitor. Here the program
// (test/top/programs/i2c.hex, assembled from test/top/assembly/i2c.pio) is
// loaded over SPI, command words reach the SM through the SPI slave and the real TX
// FIFO, RX words come back on MISO from the real RX FIFO, and the pins go
// through the gpio_controller. See README.md.
//
// Changes from the module test, all forced by the top level:
//   * Every SPI frame pushes a word into the TX FIFO, including frames the
//     host only sends to read. Command words therefore carry a VALID bit:
//         [15]   VALID  1 = command; 0 = no-op (the program pulls it and
//                       goes straight back to "pull")
//         [14]   START, [13:6] DATA, [5] ACK, [4] STOP, [3:0] 0
//     The host polls with 16'h0000, which does nothing on the bus.
//   * RX words need a marker. pio_spi_top returns 0 when the RX FIFO is
//     empty, and a 0x00 byte with ACK would also be 0. The program loads
//     ISR with all ones before each byte ("mov isr, ~null"), so an RX word
//     is {7'h7F, byte, ack} and never 0.
//   * The host has no view of the FIFO levels. By default it keeps one
//     command in flight: it sends a command, then polls with no-op frames
//     until that command's RX word arrives, then sends the next. The SM
//     waits at "pull" with SCL low between bytes (legal: the controller
//     stretching its own clock).
// The program grows from 27 to 30 words: 2 for the VALID check, 1 marker.

module tb_i2c;
    localparam int W = 16;              // pio_spi_top DATA_WIDTH
    localparam int DEPTH = 8;           // pio_spi_top FIFO_DEPTH
    localparam int SDA = 4;             // SDA pin: SET_BASE, OUT_BASE, IN_BASE
    localparam int SCL = 5;             // SCL pin: SIDESET_BASE, JMP_PIN, IN_BASE + 1
    localparam [W-1:0] BUS = (1 << SDA) | (1 << SCL);
    localparam [W-1:0] OUT_ONLY = 16'hF000;
    localparam int BIT = 16;            // SM cycles per I2C bit (SCL low 8, high 8)
    localparam [6:0] TGT_ADDR = 7'h50;  // the target device's address
    localparam int SPI_DIV = 4;         // spi_master clocks per SCLK half period
    localparam [15:0] CMD_NOP = 16'h0000;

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

    // The I2C bus: two open-drain wires with pull-ups. A line is low when
    // the chip pulls it low (pad driven with level 0) or the target pulls it
    // low; otherwise it floats high. Other pads read 0.
    reg t_sda_low;                      // target pulling SDA low
    wire t_scl_low;                     // target pulling SCL low (clock stretch)
    wire sda = !((pad_oe[SDA] && !pad_out[SDA]) || t_sda_low);
    wire scl = !((pad_oe[SCL] && !pad_out[SCL]) || t_scl_low);
    assign pad_in = (W'(sda) << SDA) | (W'(scl) << SCL);

    int cyc;                            // clock cycles (counts on the falling edge)
    always @(negedge clk)
        cyc++;

    // Pin and host rules, counted every cycle:
    //   od_err:   a bus pad driven HIGH (would fight a device pulling it low)
    //   dir_err:  any other bidirectional pad driven, or the SM writing any
    //             pin other than SDA/SCL
    //   read_err: the SM reading any pin other than SDA/SCL
    //   faults:   GPIO fault raised
    //   tx_drop:  a real command (not a no-op) arrived at a full TX FIFO
    int od_err, dir_err, read_err, faults, tx_drop;
    always @(posedge clk)
        if (!rst) begin
            if ((dut.pins_re & ~BUS) != '0)
                read_err++;
            if (((dut.pins_we | dut.dirs_we) & ~BUS) != '0)
                dir_err++;
            if ((pad_oe & pad_out & BUS) != '0)
                od_err++;
            if ((pad_oe & ~BUS & ~OUT_ONLY) != '0)
                dir_err++;
            if (fault)
                faults++;
            if (dut.tx_we && dut.tx_count == DEPTH && dut.spi_rx_data != CMD_NOP)
                tx_drop++;
        end

    // ------------------------------------------------------------------------
    // I2C target device model (same as the module test): address TGT_ADDR,
    // 256 bytes of memory with an auto-incrementing pointer. Write: first
    // data byte sets the pointer, later bytes are stored. Read: sends memory
    // from the pointer until the controller NAKs. Optionally stretches SCL
    // for `stretch` cycles after every falling edge while it is addressed.
    // ------------------------------------------------------------------------

    localparam int T_IDLE = 0, T_ADDR = 1, T_WRITE = 2, T_READ = 3, T_IGNORE = 4;
    reg [7:0] tmem [0:255];
    reg [7:0] tptr;                     // register pointer
    int tstate;
    int tbit;                           // SCL rising edges seen in this byte, 0..9
    reg [7:0] tsh;                      // bits received
    reg [7:0] trd;                      // byte being sent (read)
    reg t_rw, t_first, t_nak;
    int stretch;                        // set by the tests
    int t_stretch;                      // cycles left holding SCL low
    reg scl_p, sda_p;                   // last cycle's levels

    always @(posedge clk) begin
        if (rst) begin
            tstate <= T_IDLE;
            tbit <= 0;
            t_sda_low <= 0;
            t_stretch <= 0;
            scl_p <= 1;
            sda_p <= 1;
        end else begin
            scl_p <= scl;
            sda_p <= sda;
            if (t_stretch > 0)
                t_stretch <= t_stretch - 1;
            if (scl_p && scl && sda_p && !sda) begin            // START / repeated START
                tstate <= T_ADDR;
                tbit <= 0;
                t_sda_low <= 0;
            end else if (scl_p && scl && !sda_p && sda) begin   // STOP
                tstate <= T_IDLE;
                t_sda_low <= 0;
            end else if (!scl_p && scl) begin                   // SCL rose: sample
                if (tbit < 8)
                    tsh <= {tsh[6:0], sda};
                else if (tstate == T_READ)
                    t_nak <= sda;                               // controller's ACK bit
                tbit <= tbit + 1;
            end else if (scl_p && !scl) begin                   // SCL fell: drive
                if (stretch > 0 && tstate != T_IDLE && tstate != T_IGNORE)
                    t_stretch <= stretch;
                if (tbit == 8) begin                            // ACK slot starts
                    case (tstate)
                        T_ADDR:
                            if (tsh[7:1] == TGT_ADDR) begin
                                t_sda_low <= 1;                 // ACK the address
                                t_rw <= tsh[0];
                                t_first <= 1;
                            end else
                                tstate <= T_IGNORE;
                        T_WRITE: begin
                            if (t_first)
                                tptr <= tsh;
                            else begin
                                tmem[tptr] <= tsh;
                                tptr <= tptr + 8'd1;
                            end
                            t_first <= 0;
                            t_sda_low <= 1;                     // ACK the byte
                        end
                        T_READ:
                            t_sda_low <= 0;                     // release: controller ACKs
                        default: ;
                    endcase
                end else if (tbit == 9) begin                   // ACK slot over
                    tbit <= 0;
                    t_sda_low <= 0;
                    if ((tstate == T_ADDR && t_rw) || (tstate == T_READ && !t_nak)) begin
                        tstate <= T_READ;                       // send the next byte
                        trd <= tmem[tptr];
                        t_sda_low <= !tmem[tptr][7];
                        tptr <= tptr + 8'd1;
                    end else if (tstate == T_ADDR)
                        tstate <= T_WRITE;
                    else if (tstate == T_READ)
                        tstate <= T_IGNORE;                     // NAK: done, wait for STOP
                end else if (tstate == T_READ)
                    t_sda_low <= !trd[7 - tbit];                // next data bit
            end
        end
    end
    assign t_scl_low = (t_stretch > 0);

    // ------------------------------------------------------------------------
    // Bus monitor (same as the module test): logs every START (with the
    // number of bits seen since the last byte), STOP and byte+ACK, and
    // checks the SCL period inside a byte.
    // ------------------------------------------------------------------------

    localparam [31:0] EV_START = 32'h1000_0000, EV_STOP = 32'h2000_0000, EV_BYTE = 32'h3000_0000;
    logic [31:0] bus_log [$];
    int m_bits;                         // bits of the current byte, 0..8
    reg [8:0] m_sh;
    reg m_scl, m_sda, m_frame;
    int m_last_rise;
    int period_exp;                     // expected SCL period inside a byte; 0 = don't check
    int period_err, stray_clk;
    int scl_low_max;                    // longest SCL low time (stretch test)
    int m_fall;

    always @(posedge clk) begin
        if (rst) begin
            m_scl <= 1;
            m_sda <= 1;
            m_frame <= 0;
            m_bits <= 0;
        end else begin
            m_scl <= scl;
            m_sda <= sda;
            if (m_scl && scl && m_sda != sda) begin              // SDA moved while SCL high
                if (!sda) begin
                    bus_log.push_back(EV_START | m_bits);
                    m_frame <= 1;
                end else begin
                    bus_log.push_back(EV_STOP | m_bits);
                    m_frame <= 0;
                end
                m_bits <= 0;
            end else if (!m_scl && scl) begin                    // SCL rose: a bit
                if (!m_frame)
                    stray_clk++;
                if (period_exp != 0 && m_bits >= 1 && cyc - m_last_rise != period_exp)
                    period_err++;
                if (cyc - m_fall > scl_low_max)
                    scl_low_max = cyc - m_fall;
                m_last_rise <= cyc;
                if (m_bits == 8) begin
                    bus_log.push_back(EV_BYTE | {m_sh[7:0], sda});
                    m_bits <= 0;
                end else begin
                    m_sh <= {m_sh[7:0], sda};
                    m_bits <= m_bits + 1;
                end
            end else if (m_scl && !scl)
                m_fall <= cyc;
        end
    end

    initial begin
        $dumpfile(`TB_DUMPFILE);
        $dumpvars(0, tb_i2c);
    end

`ifdef SV_TEST
    `include "sm_tb_common.svh"

    // Delay/side-set field, with SIDESET_COUNT = 2 and SIDE_EN = 1:
    // [12] side-set enable, [11] SCL direction, [10:8] delay (0-7).
    // Side-set writes SCL's DIRECTION: 1 = pull SCL low, 0 = release it.
    function automatic [15:0] dly(input [15:0] ins, input [2:0] d);   // no side-set
        dly = dss(ins, {2'b00, d});
    endfunction
    function automatic [15:0] scl_lo(input [15:0] ins, input [2:0] d); // side 1: SCL low
        scl_lo = dss(ins, {2'b11, d});
    endfunction
    function automatic [15:0] scl_hi(input [15:0] ins, input [2:0] d); // side 0: SCL released
        scl_hi = dss(ins, {2'b10, d});
    endfunction

    // ------------------------------------------------------------------------
    // The I2C controller program, hand-encoded. The testbench runs the
    // assembled image (test/top/assembly/i2c.pio -> programs/i2c.hex);
    // test_program checks that both encodings agree. Same as the module test
    // plus words 4-5 (skip no-op words) and 9 (RX marker). SET PINDIRS writes 2 pins:
    // bit 0 = SDA, bit 1 = SCL; 1 = pull low, 0 = release.
    // ------------------------------------------------------------------------

    localparam int A_ENTRY = 2, A_BYTE = 8, A_BIT = 10, A_PUSH = 15, A_STOP = 18;
    localparam int A_START = 23, A_START_HI = 26;
    localparam int WRAP_TOP = 17, WRAP_BOTTOM = A_ENTRY;

    function automatic [15:0] prog(input int a);
        case (a)
            // Init: both output levels 0, both lines released (bus idle).
            0:  prog = i_set(S_PINS, 0);                        // set pins, 0
            1:  prog = i_set(S_PINDIRS, 0);                     // set pindirs, 0
            // Next command word. No-op words (VALID = 0) go back to the pull.
            2:  prog = i_pull(0, 1);                            // entry: pull block
            3:  prog = i_mov(MD_OSR, MOP_INV, MS_OSR);          // mov osr, ~osr
            4:  prog = i_out(O_X, 1);                           // out x, 1     (X = ~VALID)
            5:  prog = i_jmp(C_X_DEC, A_ENTRY);                 // jmp x-- entry (no-op)
            6:  prog = i_out(O_X, 1);                           // out x, 1     (X = ~START)
            7:  prog = i_jmp(C_NOT_X, A_START);                 // jmp !x start
            // One byte + ACK: 9 bits, 16 cycles each. SCL low 8, high 8.
            8:  prog = i_set(S_Y, 8);                           // byte: set y, 8
            9:  prog = i_mov(MD_ISR, MOP_INV, MS_NULL);         // mov isr, ~null (RX marker)
            10: prog = scl_lo(i_out(O_PINDIRS, 1), 3);          // bit: out pindirs, 1 side 1 [3]
            11: prog = scl_hi(i_mov(MD_Y, MOP_NONE, MS_Y), 1);  //      nop side 0 [1]
            12: prog = dly(i_wait(1, W_PIN, 1), 1);             //      wait 1 pin 1 [1]
            13: prog = dly(i_in(IN_PINS, 1), 3);                //      in pins, 1 [3]
            14: prog = scl_lo(i_jmp(C_Y_DEC, A_BIT), 3);        //      jmp y-- bit side 1 [3]
            15: prog = i_push(0, 1);                            // push block
            16: prog = i_out(O_X, 1);                           // out x, 1     (X = ~STOP)
            17: prog = i_jmp(C_NOT_X, A_STOP);                  // jmp !x stop  (wrap top -> 2)
            // STOP: SDA low, release SCL, wait for it, release SDA.
            18: prog = dly(i_set(S_PINDIRS, 3), 3);             // stop: set pindirs, 3 [3]
            19: prog = dly(i_set(S_PINDIRS, 1), 3);             //       set pindirs, 1 [3]
            20: prog = dly(i_wait(1, W_PIN, 1), 3);             //       wait 1 pin 1 [3]
            21: prog = dly(i_set(S_PINDIRS, 0), 7);             //       set pindirs, 0 [7]
            22: prog = i_jmp(C_ALWAYS, A_ENTRY);                //       jmp entry
            // START: if SCL is low (repeated START), first release SDA, then
            // SCL. Then SDA low while SCL high, then SCL low.
            23: prog = i_jmp(C_PIN, A_START_HI);                // start: jmp pin start_hi
            24: prog = dly(i_set(S_PINDIRS, 2), 3);             //        set pindirs, 2 [3]
            25: prog = dly(i_set(S_PINDIRS, 0), 3);             //        set pindirs, 0 [3]
            26: prog = dly(i_wait(1, W_PIN, 1), 3);             // start_hi: wait 1 pin 1 [3]
            27: prog = dly(i_set(S_PINDIRS, 1), 3);             //        set pindirs, 1 [3]
            28: prog = dly(i_set(S_PINDIRS, 3), 3);             //        set pindirs, 3 [3]
            29: prog = i_jmp(C_ALWAYS, A_BYTE);                 //        jmp byte
            default: prog = i_jmp(C_ALWAYS, a[4:0]);
        endcase
    endfunction


    `include "top_tb_common.svh"

    // Host command word.
    function automatic [15:0] cmd(input start, input [7:0] data, input ack, input stop);
        cmd = {1'b1, start, data, ack, stop, 4'd0};
    endfunction

    // RX word for a byte and its 9th bit.
    function automatic [15:0] rx_word(input [7:0] data, input ack);
        rx_word = {7'h7F, data, ack};
    endfunction

    // ------------------------------------------------------------------------
    // The host
    // ------------------------------------------------------------------------

    // A transfer: the host's command words, and the RX words they return.
    reg [15:0] txw [0:63];
    reg [15:0] rxw [0:63];
    int ntx;
    int win;                            // commands in flight (sent, RX word not yet back)
    int tx_gap_at, tx_gap_len;          // host sends no frames for tx_gap_len cycles before command tx_gap_at
    int hold_len;                       // ...and for hold_len cycles after sending the last command
    reg in_gap, in_hold;
    int run_got;                        // RX words received so far in run()

    logic [31:0] exp_log [$];           // expected bus log

    int div_int;                        // integer clock divisor of this test (0 = fractional)

    // Reset the chip and the host, load the program over SPI in the given SPI
    // mode, and let it boot. div is the clock divisor as 16.8 fixed point.
    task automatic reset_all(input [23:0] div, input int stretch_cycles, input pol, input pha);
        en = 1;
        stretch = stretch_cycles;
        load_hex(clkdiv_f(div[23:8], div[7:0]));
        div_int = (div[7:0] == 0) ? div[23:8] : 0;
        spi_reset(pol, pha);
        spi_load();
        step(40);                       // boot: config words 32-39, then init
        bus_log.delete();
        exp_log.delete();
        od_err = 0;
        dir_err = 0;
        read_err = 0;
        faults = 0;
        tx_drop = 0;
        period_err = 0;
        stray_clk = 0;
        scl_low_max = 0;
        // The SM sees its own SCL release through the pad synchronizer. At
        // div 1 that is one cycle too late for "wait 1 pin SCL", so it waits
        // one more, as if the target had stretched SCL.
        period_exp = (stretch_cycles == 0) ? BIT * div_int + (div_int == 1) : 0;
        ntx = 0;
        win = 1;
        tx_gap_at = -1;
        tx_gap_len = 0;
        hold_len = 0;
        in_gap = 0;
        in_hold = 0;
    endtask

    task automatic add(input start, input [7:0] data, input ack, input stop);
        txw[ntx] = cmd(start, data, ack, stop);
        ntx++;
    endtask

    // Done: SM back at "pull block" with nothing to pull, bus released.
    task automatic wait_idle(input string what);
        int guard;
        guard = 0;
        while (!(pc == A_ENTRY && dut.tx_count == 0 && sda && scl &&
                 !pad_oe[SDA] && !pad_oe[SCL])) begin
            step(1);
            if (++guard > 20000)
                $fatal(1, "%s: bus never went idle", what);
        end
        step(4);
    endtask

    // Send txw[0..ntx-1] over SPI, at most `win` commands in flight, and
    // collect one RX word per command. Frames that carry no command carry
    // CMD_NOP. Afterwards, one more frame must find the RX FIFO empty.
    task automatic run(input string what);
        int sent, guard;
        reg gap_done, hold_done;
        reg [15:0] w, r;
        sent = 0;
        run_got = 0;
        guard = 0;
        gap_done = 0;
        hold_done = 0;
        while (run_got < ntx) begin
            if (sent == tx_gap_at && !gap_done) begin
                in_gap = 1;
                step(tx_gap_len);
                in_gap = 0;
                gap_done = 1;
            end
            if (sent == ntx && hold_len > 0 && !hold_done) begin
                in_hold = 1;
                step(hold_len);
                in_hold = 0;
                hold_done = 1;
            end
            if (sent < ntx && sent - run_got < win) begin
                w = txw[sent];
                sent++;
            end else
                w = CMD_NOP;
            spi_xfer(w, r);
            if (r != 16'h0000) begin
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

    // Expected bus log.
    // A STOP, and a repeated START, always follow one SCL rise of their own
    // (SCL must be high when SDA moves), which the monitor counts as 1 bit.
    task automatic e_start(); exp_log.push_back(EV_START); endtask
    task automatic e_rstart(); exp_log.push_back(EV_START | 1); endtask
    task automatic e_stop();  exp_log.push_back(EV_STOP | 1);  endtask
    task automatic e_byte(input [7:0] b, input ack); exp_log.push_back(EV_BYTE | {b, ack}); endtask

    // Compare the bus log with the expected one, and the RX words with the
    // bytes on the bus (one RX word per byte, in order).
    task automatic check_bus(input string what);
        int nb;
        reg [31:0] ev;
        check(bus_log.size(), exp_log.size(), {what, ": bus log length"});
        for (int i = 0; i < exp_log.size(); i++)
            check(bus_log[i], exp_log[i], $sformatf("%s: bus event %0d", what, i));
        nb = 0;
        for (int i = 0; i < exp_log.size(); i++) begin
            ev = exp_log[i];
            if (ev[31:28] == 4'h3) begin
                check(rxw[nb], rx_word(ev[8:1], ev[0]), $sformatf("%s: RX word %0d", what, nb));
                nb++;
            end
        end
        check(nb, ntx, {what, ": one RX word per byte"});
        check(od_err, 0, {what, ": never drives a bus line high"});
        check(dir_err, 0, {what, ": drives only SDA/SCL"});
        check(read_err, 0, {what, ": reads only SDA/SCL"});
        check(faults, 0, {what, ": no GPIO fault"});
        check(tx_drop, 0, {what, ": no command lost"});
        check(stray_clk, 0, {what, ": no SCL pulses outside a transaction"});
        check(period_err, 0, {what, ": SCL period inside a byte"});
    endtask

    // Transactions with the target. Build the host words and the expected
    // log together.
    reg [7:0] wbuf [0:15];              // data to write / data expected on read

    // START, addr+W, reg, n data bytes, STOP.
    task automatic xfer_write(input [6:0] addr, input [7:0] regp, input int n);
        add(1, {addr, 1'b0}, 1, 0);   e_start(); e_byte({addr, 1'b0}, 0);
        add(0, regp, 1, n == 0);      e_byte(regp, 0);
        for (int i = 0; i < n; i++) begin
            add(0, wbuf[i], 1, i == n - 1);
            e_byte(wbuf[i], 0);
        end
        e_stop();
    endtask

    // START, addr+W, reg, repeated START, addr+R, n bytes (ACK all but the
    // last, NAK the last), STOP. wbuf holds the bytes expected back.
    task automatic xfer_read(input [6:0] addr, input [7:0] regp, input int n);
        add(1, {addr, 1'b0}, 1, 0);   e_start(); e_byte({addr, 1'b0}, 0);
        add(0, regp, 1, 0);           e_byte(regp, 0);
        add(1, {addr, 1'b1}, 1, 0);   e_rstart(); e_byte({addr, 1'b1}, 0);
        for (int i = 0; i < n; i++) begin
            add(0, 8'hFF, i == n - 1, i == n - 1);
            e_byte(wbuf[i], i == n - 1);
        end
        e_stop();
    endtask

    reg [7:0] pattern [0:15];
    initial begin
        pattern[0]  = 8'h55; pattern[1]  = 8'h00; pattern[2]  = 8'hFF; pattern[3]  = 8'h01;
        pattern[4]  = 8'h80; pattern[5]  = 8'hA5; pattern[6]  = 8'h3C; pattern[7]  = 8'hC3;
        pattern[8]  = 8'h96; pattern[9]  = 8'h69; pattern[10] = 8'hF0; pattern[11] = 8'h0F;
        pattern[12] = 8'h7E; pattern[13] = 8'h81; pattern[14] = 8'h33; pattern[15] = 8'hCC;
    end

    task automatic fill_tmem(input [7:0] seed);
        for (int i = 0; i < 256; i++)
            tmem[i] = i[7:0] ^ seed;
    endtask

    // ------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------

    // 1. The assembled image matches the hand encoding and the config the
    //    testbench is built around; word layouts.
    task automatic test_program();
        load_hex(clkdiv_f(1, 0));
        for (int a = 0; a < 32; a++)
            check(img[a], prog(a), $sformatf("%s: program word %0d", hex_path, a));
        // SIDESET_COUNT 2 (enable + 1 bit) on SCL; SET 2 pins (SDA, SCL);
        // OUT 1 pin (SDA); IN_BASE = SDA, so "pin 1" is SCL.
        check_config(execctrl_f(1, 1, SCL, 5'd0, WRAP_TOP, WRAP_BOTTOM, 0, 0),
                     shiftctrl_f(16, 16, 0, 0, 0, 0),   // shift left (MSB first)
                     pinctrl_f(2, 2, 1, SDA, SCL, SDA, SDA));
        check(cmd(1, 8'hA0, 1, 0), 16'b1_1_10100000_1_0_0000, "cmd(start, A0, ack 1)");
        check(cmd(0, 8'h3C, 0, 1), 16'b1_0_00111100_0_1_0000, "cmd(3C, ack 0, stop)");
        check(rx_word(8'h00, 0), 16'hFE00, "rx_word(00, ACK) is not 0");
    endtask

    // 2. Idle: after the load both lines are released and high and the SM
    //    waits at "pull block". No-op frames change nothing on the bus and
    //    return no RX words.
    task automatic test_idle();
        reg [15:0] r;
        reset_all(24'h0100, 0, 0, 0);
        step(200);
        check(sda && scl, 1, "idle: bus high");
        check(pad_oe & BUS, 0, "idle: no bus pin pulled low");
        check(pad_out & BUS, 0, "idle: output levels are 0 (open drain)");
        check(pc, A_ENTRY, "idle: waiting at pull");
        check(dut.u_sm.stall, 1, "idle: pull is stalled");
        for (int i = 0; i < 8; i++) begin
            spi_xfer(CMD_NOP, r);
            check(r, 0, $sformatf("idle: no-op frame %0d returns nothing", i));
        end
        step(50);
        check(pc, A_ENTRY, "idle: back at pull after the no-ops");
        check(dut.tx_count, 0, "idle: no-ops consumed");
        check(bus_log.size(), 0, "idle: no bus events");
        check(od_err + dir_err + read_err + stray_clk + faults, 0, "idle: pin rules");
    endtask

    // 3. Write n bytes to the target, at integer divisor div.
    task automatic test_write(input int div, input int n);
        string what;
        what = $sformatf("write div %0d n %0d", div, n);
        reset_all(div[15:0] << 8, 0, 0, 0);
        fill_tmem(8'h00);
        for (int i = 0; i < n; i++)
            wbuf[i] = pattern[i];
        xfer_write(TGT_ADDR, 8'h10, n);
        run(what);
        check_bus(what);
        for (int i = 0; i < n; i++)
            check(tmem[8'h10 + i], pattern[i], $sformatf("%s: target byte %0d", what, i));
        check(tmem[8'h10 + n], 8'h10 + n, {what, ": next byte untouched"});
        check(tmem[8'h0F], 8'h0F, {what, ": byte before untouched"});
    endtask

    // 4. Read n bytes with a repeated START, at integer divisor div.
    task automatic test_read(input int div, input int n);
        string what;
        what = $sformatf("read div %0d n %0d", div, n);
        reset_all(div[15:0] << 8, 0, 0, 0);
        fill_tmem(8'h5A);
        for (int i = 0; i < n; i++)
            wbuf[i] = 8'h20 + i[7:0] ^ 8'h5A;
        xfer_read(TGT_ADDR, 8'h20, n);
        run(what);
        check_bus(what);
        check(tstate, T_IDLE, {what, ": target saw the STOP"});
    endtask

    // 5. Write, then read back what was written, in two transactions.
    task automatic test_write_read(input [23:0] div, input pol, input pha, input string name);
        string what;
        what = {"write+read ", name};
        reset_all(div, 0, pol, pha);
        if (div[7:0] != 0)
            period_exp = 0;             // fractional divisor: bit length varies by a clock
        fill_tmem(8'hFF);
        for (int i = 0; i < 6; i++)
            wbuf[i] = pattern[8 + i];
        xfer_write(TGT_ADDR, 8'h80, 6);
        xfer_read(TGT_ADDR, 8'h80, 6);  // wbuf still holds the bytes written
        run(what);
        check_bus(what);
    endtask

    // 6. Address NAK: nobody answers address 0x23. The host sees NAK in the
    //    RX word and asks for STOP on the same word (START + byte + STOP).
    task automatic test_addr_nak();
        string what;
        what = "address NAK";
        reset_all(24'h0100, 0, 0, 0);
        fill_tmem(8'h00);
        add(1, {7'h23, 1'b0}, 1, 1);
        e_start(); e_byte({7'h23, 1'b0}, 1); e_stop();
        run(what);
        check_bus(what);
        check(rxw[0][0], 1, {what, ": host sees NAK"});
        // The bus still works afterwards.
        ntx = 0;
        bus_log.delete();
        exp_log.delete();
        wbuf[0] = 8'hE7;
        xfer_write(TGT_ADDR, 8'h05, 1);
        run(what);
        check_bus({what, ", then a write"});
        check(tmem[8'h05], 8'hE7, {what, ": write after NAK landed"});
    endtask

    // 7. Clock stretching: the target holds SCL low for `st` cycles after
    //    every falling edge. The SM's "wait 1 pin 1" must wait for it.
    task automatic test_stretch(input int st);
        string what;
        what = $sformatf("stretch %0d", st);
        reset_all(24'h0100, st, 0, 0);
        fill_tmem(8'h33);
        for (int i = 0; i < 3; i++)
            wbuf[i] = pattern[4 + i];
        xfer_write(TGT_ADDR, 8'h40, 3);
        for (int i = 0; i < 3; i++)
            wbuf[i] = pattern[4 + i];
        xfer_read(TGT_ADDR, 8'h40, 3);
        run(what);
        check_bus(what);
        check(scl_low_max >= st, 1, {what, ": SCL was held low by the target"});
    endtask

    // 8. The host stops sending frames mid-transaction: the SM waits at
    //    "pull" with SCL held low, the bus waits (no events, SDA steady),
    //    then carries on.
    task automatic test_host_pause();
        string what;
        int nlog;
        reg sda0;
        what = "host pause";
        reset_all(24'h0100, 0, 0, 0);
        fill_tmem(8'h00);
        for (int i = 0; i < 4; i++)
            wbuf[i] = pattern[i];
        xfer_write(TGT_ADDR, 8'h60, 4);
        tx_gap_at = 3;                  // after START+addr, reg, data 0
        tx_gap_len = 1500;
        fork
            run(what);
            begin
                while (!in_gap)
                    step(1);
                step(300);
                check(in_gap, 1, {what, ": host still pausing"});
                check(pc, A_ENTRY, {what, ": SM waits at pull"});
                check(scl, 0, {what, ": SCL held low while waiting"});
                nlog = bus_log.size();
                sda0 = sda;
                check(nlog, 4, {what, ": START + 3 bytes so far"});
                step(800);
                check(bus_log.size(), nlog, {what, ": nothing on the bus while waiting"});
                check(sda, sda0, {what, ": SDA steady"});
                check(scl, 0, {what, ": SCL still low"});
            end
        join
        check_bus(what);
        for (int i = 0; i < 4; i++)
            check(tmem[8'h60 + i], pattern[i], $sformatf("%s: target byte %0d", what, i));
    endtask

    // 9. RX FIFO full: the host sends all 12 commands of a write back to back
    //    (the TX FIFO holds them), then sends no frames for a while, so
    //    nothing is read. The RX FIFO fills, and the SM stalls at "push
    //    block" with SCL low until the host reads. Nothing is lost.
    task automatic test_rx_full();
        string what;
        what = "RX full";
        reset_all(24'h0300, 0, 0, 0);   // div 3: bytes are slower than SPI frames
        fill_tmem(8'h00);
        for (int i = 0; i < DEPTH + 2; i++)
            wbuf[i] = pattern[i % 8] ^ 8'(i);
        xfer_write(TGT_ADDR, 8'hA0, DEPTH + 2); // DEPTH + 4 bytes on the bus
        win = DEPTH + 4;
        hold_len = 8000;
        fork
            run(what);
            begin
                while (!in_hold)
                    step(1);
                step(7000);
                check(dut.rx_count, DEPTH, {what, ": RX FIFO full"});
                check(pc, A_PUSH, {what, ": SM waits at push"});
                check(dut.u_sm.stall, 1, {what, ": push stalled"});
                check(scl, 0, {what, ": SCL held low"});
                // The RX words read so far, DEPTH in the FIFO, and the byte
                // waiting to be pushed.
                check(bus_log.size(), 1 + run_got + DEPTH + 1, {what, ": bus events so far"});
            end
        join
        check_bus(what);
        for (int i = 0; i < DEPTH + 2; i++)
            check(tmem[8'hA0 + i], pattern[i % 8] ^ 8'(i), $sformatf("%s: target byte %0d", what, i));
    endtask

    // 10. Bit timing: inside a byte SDA only changes while SCL is low (else
    //     the monitor would log a false START/STOP), SCL is high for exactly
    //     8 * div clocks (9 at div 1, see reset_all), and data is stable from 4 * div clocks before SCL
    //     rises until SCL falls.
    int t_hi_err, t_setup_err;
    task automatic test_timing(input int div);
        string what;
        int rise_t, fall_t, sda_t;
        reg in_byte;
        what = $sformatf("timing div %0d", div);
        reset_all(div[15:0] << 8, 0, 0, 0);
        fill_tmem(8'h00);
        for (int i = 0; i < 2; i++)
            wbuf[i] = pattern[i];
        xfer_write(TGT_ADDR, 8'h00, 2);
        t_hi_err = 0;
        t_setup_err = 0;
        fork
            run(what);
            begin : watch
                reg scl_q, sda_q;
                scl_q = 1;
                sda_q = 1;
                rise_t = 0;
                fall_t = 0;
                sda_t = 0;
                in_byte = 0;
                // Watch until the STOP has been logged.
                while (bus_log.size() == 0 || bus_log[bus_log.size() - 1] != (EV_STOP | 1)) begin
                    if (sda != sda_q)
                        sda_t = cyc;
                    if (!scl_q && scl) begin
                        rise_t = cyc;
                        if (in_byte && rise_t - sda_t < 4 * div)
                            t_setup_err++;
                    end
                    if (scl_q && !scl) begin
                        fall_t = cyc;
                        if (in_byte && fall_t - rise_t != 8 * div + (div == 1))
                            t_hi_err++;
                        in_byte = 1;    // first fall is the end of START
                    end
                    scl_q = scl;
                    sda_q = sda;
                    step(1);
                end
            end
        join
        check_bus(what);
        check(t_hi_err, 0, {what, ": SCL high time"});
        check(t_setup_err, 0, {what, ": SDA setup before SCL rises"});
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
        test_program();
        test_idle();
        test_write(1, 1);
        test_write(1, 4);
        test_write(3, 3);
        test_read(1, 1);
        test_read(1, 5);
        test_read(3, 2);
        test_write_read(24'h0100, 0, 0, "div 1");
        test_write_read(24'h0280, 0, 0, "div 2.5");
        test_write_read(24'h0100, 1, 1, "div 1, SPI mode 3");
        test_addr_nak();
        test_stretch(5);
        test_stretch(40);
        test_host_pause();
        test_rx_full();
        test_timing(1);
        test_timing(2);

        $display("Top I2C SystemVerilog test passed");
        $finish;
    end
`endif
endmodule
