`timescale 1ns/1ps
`ifndef TB_DUMPFILE
`define TB_DUMPFILE "tb_usb_ls_host.fst"
`endif

// Top-level low-speed USB host test: SPI host -> pio_spi_top -> USB device.
//
// The program (assembly/usb_ls_host.pio) is loaded and fed only through SPI.
// The SPI host model paces itself with the status pins the program enables:
// RX not empty on GPIO 12, TX full on GPIO 13. The USB device model has its
// own clock (0 or +-1.5 %, the low-speed limit), checks every host packet
// (NRZI, bit stuffing, CRC5/CRC16, bit and EOP timing) and answers after a
// chosen gap. See usb_ls_host.md for the word formats.
//
// clk is 10 ns here and stands for the chip's 25 MHz (40 ns) clock, so a USB
// bit is 25/1.5 = 16.67 clocks = 166.67 ns.

module tb_usb_ls_host;
    localparam int W = 16;
    localparam int DEPTH = 8;           // pio_spi_top FIFO_DEPTH
    localparam int DP = 4, DM = 5;      // D+, D-
    localparam int RX_RDY = 12, TX_FULL = 13;
    localparam int SPI_DIV = 4;         // spi_master clocks per SCLK half period
    localparam real BIT = 166.6667;     // nominal bit time, ns

    // Command addresses in the program
    localparam int CMD_RX = 1, CMD_TX = 18, CMD_LINE = 30;
    localparam int REPLY_WAIT = 160;    // 20 bit times

    localparam [7:0] SYNC = 8'h80, P_OUT = 8'hE1, P_IN = 8'h69, P_SETUP = 8'h2D,
                     P_DATA0 = 8'hC3, P_DATA1 = 8'h4B, P_ACK = 8'hD2, P_NAK = 8'h5A;

    reg clk, rst, en, cpol, cpha, start;
    reg [W-1:0] m_tx_data;
    wire sclk, cs_n, mosi, miso, miso_oe, busy, m_rx_valid, loaded, fault;
    wire [W-1:0] m_rx_data, pad_in, pad_out, pad_oe;
    wire [2:0] fault_cause;
    wire [7:0] irq_flags;

    spi_master #(.DATA_WIDTH(W), .CLK_DIV(SPI_DIV)) u_host (
        .clk(clk), .rst(rst), .cpol(cpol), .cpha(cpha), .sclk(sclk), .cs_n(cs_n),
        .mosi(mosi), .miso(miso), .start(start), .tx_data(m_tx_data), .busy(busy),
        .rx_data(m_rx_data), .rx_valid(m_rx_valid)
    );

    pio_spi_top #(.DATA_WIDTH(W)) dut (
        .clk(clk), .rst(rst), .cpol(cpol), .cpha(cpha), .sclk(sclk), .cs_n(cs_n),
        .mosi(mosi), .miso(miso), .miso_oe(miso_oe), .en(en), .restart(1'b0),
        .clkdiv_restart(1'b0), .loaded(loaded), .pad_in(pad_in), .pad_out(pad_out),
        .pad_oe(pad_oe), .clr_fault(1'b0), .fault(fault), .fault_cause(fault_cause),
        .irq_flags(irq_flags)
    );

    // The bus. Undriven, the device's pull-up holds D- high and the host's
    // pull-down holds D+ low (J).
    reg d_oe, d_dp, d_dm;
    wire h_oe = pad_oe[DP] | pad_oe[DM];
    wire dp = pad_oe[DP] ? pad_out[DP] : (d_oe ? d_dp : 1'b0);
    wire dm = pad_oe[DM] ? pad_out[DM] : (d_oe ? d_dm : 1'b1);
    wire [1:0] line = {dm, dp};         // J = 2, K = 1, SE0 = 0
    assign pad_in = (W'(dp) << DP) | (W'(dm) << DM);

    // Invariants, checked at the end
    int faults, fights, rx_stalls, tx_drop;
    always @(posedge clk)
        if (!rst) begin
            if (fault) faults++;
            if (h_oe && d_oe && {d_dm, d_dp} != {pad_out[DM], pad_out[DP]}) fights++;
            if (dut.u_sm.active && dut.u_sm.stall && dut.u_sm.is_in) rx_stalls++;
            if (dut.tx_we && dut.tx_count == DEPTH) tx_drop++;
        end

    initial begin
        $dumpfile(`TB_DUMPFILE);
        $dumpvars(0, tb_usb_ls_host);
    end

`ifdef SV_TEST
    `include "sm_tb_common.svh"
    `include "top_tb_common.svh"

    // CRC steps, one bit at a time. The CRC goes out inverted, MSB first.
    function automatic [15:0] crc16_step(input [15:0] c, input b);
        crc16_step = {c[14:0], 1'b0} ^ ((c[15] ^ b) ? 16'h8005 : 16'h0);
    endfunction
    function automatic [4:0] crc5_step(input [4:0] c, input b);
        crc5_step = {c[3:0], 1'b0} ^ ((c[4] ^ b) ? 5'h05 : 5'h0);
    endfunction
    // Address field (address, endpoint, CRC5) in transmit order, LSB first
    function automatic [15:0] token_field(input [6:0] addr, input [3:0] ep);
        reg [10:0] v;
        reg [4:0] c;
        v = {ep, addr};
        c = '1;
        for (int i = 0; i < 11; i++) c = crc5_step(c, v[i]);
        token_field[10:0] = v;
        for (int i = 0; i < 5; i++) token_field[11 + i] = ~c[4 - i];
    endfunction

    // ------------------------------------------------------------------------
    // Packet buffer: bytes of the packet being built, with CRC16 appended.
    // Separate buffers for the host (h_) and the device (d_).
    // ------------------------------------------------------------------------
    reg [7:0] h_pkt [0:15];
    int h_len;
    reg [7:0] d_pkt [0:15];
    int d_len;
    reg [7:0] h_data [0:7];             // data stage payload
    int h_dlen;
    reg [7:0] d_data [0:7];             // device's IN payload
    int d_dlen;

    // ------------------------------------------------------------------------
    // USB device: receiver. Turns the time between line changes into bits.
    // ------------------------------------------------------------------------
    real ppm;                           // device clock error
    real gap_bits;                      // reply this long after SE0 -> J
    localparam int M_OK = 0, M_CORRUPT = 1, M_NAK = 2, M_SILENT = 3;
    int mode;

    real t_change, t_dev_eop, ack_min, ack_max, se0_len;
    reg in_pkt, prev_lv;
    reg [1:0] last_line;
    int ones, nbits, dev_err, n_ack, n_pkts;
    reg [127:0] rbits;
    reg [7:0] last_pid;
    reg [63:0] rx_payload;
    int rx_paylen;
    reg wait_ack;
    event ev_pkt;

    task automatic dev_error(input string what);
        dev_err++;
        $display("ERROR: device at %0t: %s", $time, what);
    endtask

    always @(line) begin : dev_rx
        real t, n;
        int k;
        t = $realtime;
        if (h_oe && !d_oe) begin
            n = (t - t_change) / BIT;
            if (!in_pkt) begin
                if (line == 2'd1) begin                 // J -> K: SYNC starts
                    in_pkt = 1;
                    prev_lv = 0;
                    ones = 0;
                    nbits = 0;
                    if (wait_ack) begin
                        real a;
                        a = (t - t_dev_eop) / BIT;
                        if (a < ack_min) ack_min = a;
                        if (a > ack_max) ack_max = a;
                    end
                end else if (line == 2'd2 && last_line == 2'd0)
                    se0_len = n;                        // LINE command
            end else if (last_line == 2'd0) begin       // end of SE0
                se0_len = n;
                in_pkt = 0;
                if (line != 2'd2) dev_error("SE0 not followed by J");
                if (n < 1.875 || n > 2.25) dev_error("EOP SE0 width");
                -> ev_pkt;
            end else begin
                k = $rtoi(n + 0.5);
                if (n - k > 0.1 || k - n > 0.1 || k < 1 || k > 7) dev_error("bit timing");
                for (int i = 0; i < k; i++) begin
                    if (ones == 6) begin
                        if (last_line[0] == prev_lv) dev_error("bit stuffing");
                        ones = 0;
                    end else begin
                        rbits[nbits] = (last_line[0] == prev_lv);
                        ones = rbits[nbits] ? ones + 1 : 0;
                        nbits++;
                    end
                    prev_lv = last_line[0];
                end
            end
        end
        t_change = t;
        last_line = line;
    end

    // ------------------------------------------------------------------------
    // USB device: protocol and transmitter
    // ------------------------------------------------------------------------
    task automatic dev_crc16();                         // append to d_pkt
        reg [15:0] c;
        c = '1;
        for (int i = 2; i < d_len; i++)
            for (int j = 0; j < 8; j++) c = crc16_step(c, d_pkt[i][j]);
        for (int j = 0; j < 8; j++) begin
            d_pkt[d_len][j] = ~c[15 - j];
            d_pkt[d_len + 1][j] = ~c[7 - j];
        end
        d_len += 2;
    endtask

    task automatic dev_send();
        real b;
        reg lv;
        int o;
        b = BIT / (1.0 + ppm);
        lv = 0;
        o = 0;
        d_dp = 0;
        d_dm = 1;
        d_oe = 1;
        for (int i = 0; i < 8 * d_len; i++) begin
            if (d_pkt[i / 8][i % 8]) o++;
            else begin
                lv = ~lv;
                o = 0;
            end
            d_dp = lv;
            d_dm = ~lv;
            #(b);
            if (o == 6) begin
                lv = ~lv;
                o = 0;
                d_dp = lv;
                d_dm = ~lv;
                #(b);
            end
        end
        d_dp = 0;
        d_dm = 0;
        #(2 * b);
        d_dm = 1;
        t_dev_eop = $realtime;
        #(b);
        d_oe = 0;
    endtask

    always @(ev_pkt) begin : dev_proto
        reg [15:0] c;
        reg [7:0] pid;
        real t0;
        t0 = $realtime;
        n_pkts++;
        pid = rbits[15:8];
        if (rbits[7:0] != SYNC || nbits % 8 != 0 || nbits < 16 || pid[3:0] != ~pid[7:4])
            dev_error($sformatf("malformed packet, %0d bits %h", nbits, rbits));
        else begin
            last_pid = pid;
            if (pid == P_ACK) begin
                if (!wait_ack) dev_error("unexpected ACK");
                n_ack++;
            end
            wait_ack = 0;
            if (pid == P_IN || pid == P_OUT || pid == P_SETUP)
                if (nbits != 32 || rbits[31:16] != token_field(rbits[22:16], rbits[26:23]))
                    dev_error("token CRC5");
            if (pid == P_DATA0 || pid == P_DATA1) begin
                c = '1;
                for (int i = 16; i < nbits; i++) c = crc16_step(c, rbits[i]);
                if (c != 16'h800D) dev_error("data CRC16");
                rx_paylen = (nbits - 32) / 8;
                rx_payload = rbits[79:16];
            end
            if (mode != M_SILENT && (pid == P_IN || pid == P_DATA0 || pid == P_DATA1)) begin
                d_pkt[0] = SYNC;
                d_len = 2;
                if (pid != P_IN) d_pkt[1] = P_ACK;
                else if (mode == M_NAK) d_pkt[1] = P_NAK;
                else begin
                    d_pkt[1] = P_DATA1;
                    for (int i = 0; i < d_dlen; i++) d_pkt[2 + i] = d_data[i];
                    d_len = 2 + d_dlen;
                    dev_crc16();
                    if (mode == M_CORRUPT) d_pkt[2] = d_pkt[2] ^ 8'h10;
                end
                #(gap_bits * BIT);
                dev_send();
                wait_ack = (pid == P_IN && mode == M_OK);
            end
        end
    end

    // ------------------------------------------------------------------------
    // Controller: SPI side
    // ------------------------------------------------------------------------
    reg [15:0] rxw [0:63];
    int nrx;
    int pause_at, pause_len;            // stop before the pause_at-th frame of a transaction
    int frame_no;
    reg early_poll;

    task automatic frame(input [15:0] w);
        int guard;
        reg ready;
        if (frame_no == pause_at) step(pause_len);
        frame_no++;
        guard = 0;
        while (pad_out[TX_FULL]) begin
            step(1);
            if (++guard > 20000) $fatal(1, "TX FIFO stays full");
        end
        @(negedge clk);
        m_tx_data = w;
        start = 1;
        @(negedge clk);
        start = 0;
        wait (!cs_n);
        step(40);
        ready = pad_out[RX_RDY];
        wait (!busy);
        if (ready) begin
            rxw[nrx] = m_rx_data;
            nrx++;
        end else
            check(m_rx_data, 0, "RX not empty is low, but the frame returned data");
        step(4);                        // let the last word reach the FIFO and TX full
    endtask

    // Send h_pkt bit-stuffed. As a TX command, or as the ACK after an RX
    // command (its header is only the 11-bit count).
    task automatic send_pkt(input is_ack);
        reg [255:0] s;
        int n, o, h;
        s = '0;
        h = is_ack ? 11 : 16;
        n = h;
        o = 0;
        for (int i = 0; i < 8 * h_len; i++) begin
            s[n] = h_pkt[i / 8][i % 8];
            o = s[n] ? o + 1 : 0;
            n++;
            if (o == 6) begin
                n++;                    // stuffed 0
                o = 0;
            end
        end
        if (is_ack) s[10:0] = 11'(n - h - 1);
        else s[15:0] = {11'(n - h - 1), 5'(CMD_TX)};
        for (int i = 0; i < n; i += 16) frame(s[i +: 16]);
    endtask

    task automatic send_token(input [7:0] pid);
        h_pkt[0] = SYNC;
        h_pkt[1] = pid;
        {h_pkt[3], h_pkt[2]} = token_field(7'h15, 4'h1);
        h_len = 4;
        send_pkt(0);
    endtask

    task automatic send_data(input [7:0] pid);
        reg [15:0] c;
        c = '1;
        h_pkt[0] = SYNC;
        h_pkt[1] = pid;
        for (int i = 0; i < h_dlen; i++) begin
            h_pkt[2 + i] = h_data[i];
            for (int j = 0; j < 8; j++) c = crc16_step(c, h_data[i][j]);
        end
        for (int j = 0; j < 8; j++) begin
            h_pkt[2 + h_dlen][j] = ~c[15 - j];
            h_pkt[3 + h_dlen][j] = ~c[7 - j];
        end
        h_len = 4 + h_dlen;
        send_pkt(0);
    endtask

    task automatic send_rx(input int timeout);
        frame({11'(timeout), 5'(CMD_RX)});
        h_pkt[0] = SYNC;
        h_pkt[1] = P_ACK;
        h_len = 2;
        send_pkt(1);
    endtask

    task automatic send_line(input [1:0] pins, input [1:0] dirs);
        frame({7'd0, dirs, pins, 5'(CMD_LINE)});
    endtask

    // Wait for the transaction to finish, read everything, decode the samples.
    reg crc_ok;
    reg [7:0] rb [0:31];                // PID, data, CRC16
    int nrb;
    task automatic finish();
        int m, o, n, last;
        reg lv, b, zero, sy;
        reg [255:0] s;
        // The longest reply and ACK take about 160 bits (2700 clocks). Start
        // reading before that: once the TX FIFO is full of no-ops, frame()
        // waits for the program to come back for them.
        // With early_poll, reads also overlap the arriving reply, so words land
        // in the RX FIFO in the middle of a frame.
        if (early_poll) repeat (6) frame(16'h0000);
        step(1300);
        for (int i = 0; i < DEPTH + 2; i++) frame(16'h0000);
        if (nrx < 2) $fatal(1, "no status word (%0d RX words)", nrx);
        last = nrx - 2;                 // the partial word
        crc_ok = rxw[nrx - 1][15];
        m = rxw[nrx - 1][3:0];
        check(rxw[nrx - 1][14:4], 0, "status word: unused bits");
        s = '0;
        for (int i = 0; i < last; i++) s[16 * i +: 16] = rxw[i];
        for (int i = 0; i < m; i++) s[16 * last + i] = rxw[last][16 - m + i];
        lv = 0;
        o = 0;
        n = 0;
        zero = 0;
        sy = 0;
        for (int i = 0; i < 32; i++) rb[i] = '0;
        for (int i = 0; i < 16 * last + m; i++) begin
            b = (s[i] == lv);
            lv = s[i];
            if (!sy) begin
                if (!b) zero = 1;
                else if (zero) begin
                    sy = 1;
                    o = 1;
                end
            end else if (o == 6) o = 0;
            else begin
                rb[n / 8][n % 8] = b;
                n++;
                o = b ? o + 1 : 0;
            end
        end
        nrb = n / 8;                    // drops the samples of the EOP
    endtask

    task automatic begin_txn();
        nrx = 0;
        frame_no = 0;
    endtask

    task automatic do_setup(input [7:0] token, input [7:0] data_pid);
        begin_txn();
        send_token(token);
        send_data(data_pid);
        send_rx(REPLY_WAIT);
        finish();
    endtask

    task automatic do_in();
        begin_txn();
        send_token(P_IN);
        send_rx(REPLY_WAIT);
        finish();
    endtask

    // ------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------
    task automatic test_line();
        nrx = 0;
        send_line(2'd0, 2'd3);          // bus reset: SE0 for as long as the controller likes
        step(1000);
        check({h_oe, line}, 3'b100, "bus reset: SE0 driven");
        send_line(2'd2, 2'd3);
        send_line(2'd2, 2'd0);
        step(200);
        check({h_oe, line}, 3'b010, "bus reset: released to J");
        // Keep-alive: three LINE words queued behind a long RX timeout, so
        // they run back to back.
        begin_txn();
        send_rx(1000);
        send_line(2'd0, 2'd3);
        send_line(2'd2, 2'd3);
        send_line(2'd2, 2'd0);
        se0_len = 0;
        finish();
        if (se0_len < 1.875 || se0_len > 2.25)
            $fatal(1, "keep-alive: SE0 is %0.2f bits, expected 2", se0_len);
        check(h_oe, 0, "keep-alive: bus released");
        check(crc_ok, 0, "keep-alive: RX before it timed out");
        check(n_pkts, 0, "keep-alive: device saw no packet");
    endtask

    task automatic check_in(input string what);
        int a;
        a = n_ack;
        do_in();
        check(crc_ok, 1, {what, ": CRC good"});
        check(nrb, d_dlen + 3, {what, ": length"});
        check(rb[0], P_DATA1, {what, ": PID"});
        for (int i = 0; i < d_dlen; i++)
            check(rb[1 + i], d_data[i], $sformatf("%s: byte %0d", what, i));
        check(n_ack, a + 1, {what, ": device got the ACK"});
    endtask

    task automatic check_out(input [7:0] token, input [7:0] pid, input string what);
        rx_paylen = -1;
        do_setup(token, pid);
        check(rx_paylen, h_dlen, {what, ": device got the data length"});
        for (int i = 0; i < h_dlen; i++)
            check(rx_payload[8 * i +: 8], h_data[i], $sformatf("%s: byte %0d", what, i));
        check(rb[0], P_ACK, {what, ": host sees ACK"});
        check(crc_ok, 0, {what, ": no CRC in a handshake"});
        check(last_pid, pid, {what, ": host does not ACK an ACK"});
    endtask

    // All transaction types at one device clock error and reply gap
    task automatic test_transactions(input real p, input real g, input int n);
        string what;
        what = $sformatf("%0.1f %%, gap %0.1f", 100.0 * p, g);
        ppm = p;
        gap_bits = g;
        mode = M_OK;
        h_dlen = 8;                     // GET_DESCRIPTOR(device)
        h_data[0] = 8'h80; h_data[1] = 8'h06; h_data[2] = 8'h00; h_data[3] = 8'h01;
        h_data[4] = 8'h00; h_data[5] = 8'h00; h_data[6] = 8'h12; h_data[7] = 8'h00;
        check_out(P_SETUP, P_DATA0, {what, ": SETUP"});
        for (int i = 0; i < 8; i++) h_data[i] = 8'hFF;  // most bit stuffing
        check_out(P_OUT, P_DATA1, {what, ": OUT FF"});
        h_dlen = $urandom_range(0, 7);
        for (int i = 0; i < 8; i++) h_data[i] = 8'($urandom);
        check_out(P_OUT, P_DATA0, {what, ": OUT random"});
        for (int k = 0; k < n; k++) begin
            d_dlen = (k == 0) ? 0 : (k == 1) ? 8 : $urandom_range(0, 8);
            for (int i = 0; i < 8; i++)
                case ($urandom_range(0, 2))
                    0:       d_data[i] = 8'hFF;
                    1:       d_data[i] = 8'h00;
                    default: d_data[i] = 8'($urandom);
                endcase
            if (k == 1)
                for (int i = 0; i < 8; i++) d_data[i] = 8'hFF;
            check_in($sformatf("%s: IN %0d", what, k));
        end
        // No ACK may follow any of these; the device model flags one.
        d_dlen = 8;
        mode = M_CORRUPT;
        do_in();
        check(crc_ok, 0, {what, ": corrupt data: CRC bad"});
        check(last_pid, P_IN, {what, ": corrupt data: no ACK"});
        mode = M_NAK;
        do_in();
        check({crc_ok, rb[0]}, {1'b0, P_NAK}, {what, ": NAK"});
        check(last_pid, P_IN, {what, ": NAK: no ACK"});
        mode = M_SILENT;
        do_in();
        check({crc_ok, 8'(nrb)}, 9'd0, {what, ": no reply"});
        check(last_pid, P_IN, {what, ": no reply: no ACK"});
        mode = M_OK;
        check_in({what, ": IN after a timeout"});
    endtask

    // Reads that overlap the reply, at 16 alignments of frame and reply.
    task automatic test_early_poll();
        ppm = 0;
        early_poll = 1;
        d_dlen = 8;
        for (int i = 0; i < 8; i++) d_data[i] = 8'(8'h11 * i);
        for (int k = 0; k < 16; k++) begin
            gap_bits = 2.0 + 0.25 * k;
            check_in($sformatf("early poll %0d", k));
        end
        early_poll = 0;
    endtask

    // This reply ends with D+ low for 6 bits, so the program notices its end
    // as early as it ever does: the earliest possible ACK.
    task automatic test_earliest_ack();
        ppm = 0;
        gap_bits = 3.0;
        d_dlen = 2;
        d_data[0] = 8'hCF;
        d_data[1] = 8'hFF;
        check_in("earliest ACK");
    endtask

    // The controller stops sending for a while inside the token. Each word of
    // a packet must arrive within 16 bit times (267 clocks) of the one before;
    // a frame here takes about 150, which leaves about 115 for a pause.
    task automatic test_pause();
        ppm = 0;
        gap_bits = 3.0;
        d_dlen = 4;
        pause_at = 2;
        pause_len = 100;                // 4 us at 25 MHz
        check_in("pause 4 us before token word 2");
        pause_at = 3;
        pause_len = 200;                // 8 us
        check_in("pause 8 us before the RX command");
        pause_at = -1;
    endtask

    real ppms [0:2];
    real gaps [0:6];

    initial begin
        #200ms;
        $fatal(1, "timeout");
    end

    initial begin
        rst = 1;
        en = 1;
        d_oe = 0; d_dp = 0; d_dm = 1;
        in_pkt = 0; wait_ack = 0; last_line = 2'd2; t_change = 0;
        dev_err = 0; n_ack = 0; n_pkts = 0;
        ack_min = 1000; ack_max = 0; se0_len = 0;
        ppm = 0; gap_bits = 2; mode = M_OK;
        faults = 0; fights = 0; rx_stalls = 0; tx_drop = 0;
        pause_at = -1; frame_no = 0; early_poll = 0;
        ppms[0] = 0.0; ppms[1] = 0.015; ppms[2] = -0.015;
        gaps[0] = 2.0; gaps[1] = 2.3; gaps[2] = 2.6; gaps[3] = 3.1;
        gaps[4] = 4.3; gaps[5] = 5.2; gaps[6] = 6.5;

        load_hex(32'h0001_0B00);
        // JMP_PIN = D+; both status pins; SET/OUT 2 pins, all bases at D+
        check_config(execctrl_f(0, 0, DP, 0, 31, 0, 0, 0),
                     shiftctrl_f(0, 0, 1, 1, 1, 1) | 32'h2C,
                     pinctrl_f(0, 2, 2, DP, 0, DP, DP));
        spi_reset(0, 0);
        spi_load();
        step(20);

        test_line();
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 7; j++)
                test_transactions(ppms[i], gaps[j], 6);
        test_early_poll();
        test_earliest_ack();
        test_pause();

        check(dev_err, 0, "device saw no errors");
        check(faults, 0, "no GPIO fault");
        check(fights, 0, "host and device never drive different levels");
        check(rx_stalls, 0, "RX FIFO never full");
        check(tx_drop, 0, "no TX word lost");
        // USB asks for 2 to 7.5. The low end is a known limit (usb_ls_host.md).
        $display("ACK starts %0.2f..%0.2f bit times after the device's EOP (%0d ACKs)",
                 ack_min, ack_max, n_ack);
        if (ack_min < 1.5 || ack_max > 7.6) $fatal(1, "ACK timing");
        $display("Top USB low-speed host SystemVerilog test passed");
        $finish;
    end
`endif
endmodule
