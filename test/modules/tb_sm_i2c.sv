`timescale 1ns/1ps
`ifndef TB_DUMPFILE
`define TB_DUMPFILE "tb_sm_i2c.fst"
`endif

// I2C controller (master) on ONE sm_no_smx_instr (DATA_WIDTH = 16).
//
// The SM drives SDA (GPIO 4) and SCL (GPIO 5) open-drain: both output levels
// are set to 0 once, and the SM only ever changes the pin DIRECTIONS. Output
// enabled = line pulled low, output disabled = line released (pulled high
// by the bus pull-up). SCL is moved with side-set (pindirs), SDA with
// OUT PINDIRS in the bit loop and SET PINDIRS (2 pins: SDA, SCL) for START
// and STOP.
//
// The testbench plays the host (TX/RX FIFOs) and an I2C target device at
// address 0x50 with 256 bytes of register-pointer memory (like an EEPROM).
// An independent bus monitor decodes every START, STOP and byte+ACK it sees
// on the wires; the tests compare that log with the expected transaction.
//
// Host command word (one per byte on the bus), written to the TX FIFO:
//     [15]   START  send a START (or repeated START) before the byte
//     [14:7] DATA   byte to send, MSB first (0xFF when reading)
//     [6]    ACK    9th bit the controller sends: 1 = release SDA (write:
//                   the target ACKs; read: NAK), 0 = ACK (read)
//     [5]    STOP   send a STOP after the byte
//     [4:0]  0
// Every byte returns one RX FIFO word: [8:1] = the 8 bits on SDA (the
// target's data when reading, an echo when writing), [0] = the 9th bit
// (0 = ACK, 1 = NAK). The host checks ACKs itself.
//
// Open-drain needs the bit inverted (send 0 = output enabled), so the
// program inverts the whole command word with "mov osr, ~osr" after each
// pull. Blocking PULL/PUSH are fine here: a stalled SM holds SCL low, which
// is legal I2C (the controller stretching its own clock).

module tb_sm_i2c;
    localparam int W = 16;              // DATA_WIDTH
    localparam int SDA = 4;             // SDA pin: SET_BASE, OUT_BASE, IN_BASE
    localparam int SCL = 5;             // SCL pin: SIDESET_BASE, JMP_PIN, IN_BASE + 1
    localparam [W-1:0] BUS = (1 << SDA) | (1 << SCL);
    localparam [1:0] SM_ID = 2'd0;
    localparam int BIT = 16;            // SM cycles per I2C bit (SCL low 8, high 8)
    localparam [6:0] TGT_ADDR = 7'h50;  // the target device's address

    reg clk;
    reg rst;
    reg en;
    reg [31:0] clkdiv, execctrl, shiftctrl, pinctrl;

    wire [5:0] mem_addr;                // next PC, to the synchronous memory
    wire [5:0] pc = dut.pc;             // the current PC, for checks
    wire read_en;
    wire [W-1:0] tx_data;
    wire tx_empty;
    wire [2:0] tx_level;
    wire tx_pop;
    wire [W-1:0] rx_data;
    wire rx_full;
    wire [2:0] rx_level;
    wire rx_push;
    wire [W-1:0] pins_we, pins_wdata, dirs_we, dirs_wdata;
    wire [W-1:0] gpio_in;
    wire [W-1:0] pins_re;               // GPIOs the SM reads this cycle
    reg [7:0] irq_flags;
    wire [7:0] irq_set, irq_clr;

    // Instruction memory with a synchronous read, like the IHP SRAM.
    // 0-31 hold the program, 32-39 the config words the SM loads at boot.
    reg [15:0] imem [0:63];
    reg [15:0] instr;
    always @(posedge clk)
        if (read_en)
            instr <= imem[mem_addr];

    sm_no_smx_instr #(.SM_ID(SM_ID), .DATA_WIDTH(W)) dut (
        .clk(clk),
        .external_rst(rst),
        .imem_loaded(1'b1),               // memory is preloaded by the tb
        .en(en),
        .restart(1'b0),
        .clkdiv_restart(1'b0),
        .mem_addr(mem_addr),
        .read_en(read_en),
        .instr(instr),
        .tx_data(tx_data),
        .tx_empty(tx_empty),
        .tx_level(tx_level),
        .tx_pop(tx_pop),
        .rx_data(rx_data),
        .rx_full(rx_full),
        .rx_level(rx_level),
        .rx_push(rx_push),
        .gpio_in(gpio_in),
        .pins_re(pins_re),
        .pins_we(pins_we),
        .pins_wdata(pins_wdata),
        .dirs_we(dirs_we),
        .dirs_wdata(dirs_wdata),
        .gpio_fault(1'b0),
        .irq_flags(irq_flags),
        .irq_set(irq_set),
        .irq_clr(irq_clr)
    );

    // ------------------------------------------------------------------------
    // Models of the blocks around the state machine
    // ------------------------------------------------------------------------

    // 4-deep first-word fall-through TX FIFO, written by the host.
    reg [W-1:0] txf [0:3];
    reg [1:0] tx_rd, tx_wr;
    reg [2:0] tx_cnt;
    reg host_tx_we;
    reg [W-1:0] host_tx_wdata;
    assign tx_data = txf[tx_rd];
    assign tx_empty = (tx_cnt == 3'd0);
    assign tx_level = tx_cnt;
    always @(posedge clk) begin
        if (rst) begin
            tx_rd <= 0;
            tx_wr <= 0;
            tx_cnt <= 0;
        end else begin
            if (host_tx_we) begin
                txf[tx_wr] <= host_tx_wdata;
                tx_wr <= tx_wr + 2'd1;
            end
            if (tx_pop)
                tx_rd <= tx_rd + 2'd1;
            tx_cnt <= tx_cnt + {2'd0, host_tx_we} - {2'd0, tx_pop};
        end
    end

    // 4-deep RX FIFO, read by the host.
    reg [W-1:0] rxf [0:3];
    reg [1:0] rx_rd, rx_wr;
    reg [2:0] rx_cnt;
    reg host_rx_re;
    assign rx_full = (rx_cnt == 3'd4);
    assign rx_level = rx_cnt;
    always @(posedge clk) begin
        if (rst) begin
            rx_rd <= 0;
            rx_wr <= 0;
            rx_cnt <= 0;
        end else begin
            if (rx_push) begin
                rxf[rx_wr] <= rx_data;
                rx_wr <= rx_wr + 2'd1;
            end
            if (host_rx_re)
                rx_rd <= rx_rd + 2'd1;
            rx_cnt <= rx_cnt + {2'd0, rx_push} - {2'd0, host_rx_re};
        end
    end

    // IRQ flags (unused by the program, kept for a complete SM hookup).
    always @(posedge clk) begin
        if (rst)
            irq_flags <= 8'd0;
        else
            irq_flags <= (irq_flags & ~irq_clr) | irq_set;
    end

    // GPIO output level and direction registers, written by the SM.
    reg [W-1:0] gpio_out, gpio_oe;
    always @(posedge clk) begin
        if (rst) begin
            gpio_out <= '0;
            gpio_oe <= '0;
        end else begin
            gpio_out <= (gpio_out & ~pins_we) | (pins_wdata & pins_we);
            gpio_oe <= (gpio_oe & ~dirs_we) | (dirs_wdata & dirs_we);
        end
    end

    // The I2C bus: two open-drain wires with pull-ups. A line is low when
    // the SM pulls it low (output enabled with level 0) or the target pulls
    // it low; otherwise it floats high. Other pins read 0.
    reg t_sda_low;                      // target pulling SDA low
    wire t_scl_low;                     // target pulling SCL low (clock stretch)
    wire sda = !((gpio_oe[SDA] && !gpio_out[SDA]) || t_sda_low);
    wire scl = !((gpio_oe[SCL] && !gpio_out[SCL]) || t_scl_low);
    reg [W-1:0] bus_in;
    always @* begin
        bus_in = '0;
        bus_in[SDA] = sda;
        bus_in[SCL] = scl;
    end
    assign gpio_in = bus_in;

    int cyc;                            // clock cycles since time 0 (counts on the falling edge)
    always @(negedge clk)
        cyc++;

    // Open-drain rule: the SM must never drive a bus line HIGH (that would
    // fight a device pulling it low), and must not drive or read any other
    // pin: SDA and SCL are each ONE bidirectional pin, both driven and read.
    int od_err, dir_err, read_err;
    always @(posedge clk)
        if (!rst) begin
            if ((pins_re & ~BUS) != '0)
                read_err++;
            if ((pins_we & ~BUS) != '0)
                dir_err++;
            if ((gpio_oe & gpio_out & BUS) != '0)
                od_err++;
            if ((gpio_oe & ~BUS) != '0)
                dir_err++;
        end

    // ------------------------------------------------------------------------
    // I2C target device model: address TGT_ADDR, 256 bytes of memory with an
    // auto-incrementing pointer. Write: first data byte sets the pointer,
    // later bytes are stored. Read: sends memory from the pointer until the
    // controller NAKs. Optionally stretches SCL for `stretch` cycles after
    // every falling edge while it is addressed. It samples the wires on the
    // clock, like a real device's synchronizer.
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
    // Bus monitor: an independent decoder of the wires. Logs every START
    // (with the number of bits seen since the last byte, which must be 0),
    // STOP and byte+ACK. Also checks the SCL period inside a byte.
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
        $dumpvars(0, tb_sm_i2c);
    end

`ifdef SV_TEST
    // ------------------------------------------------------------------------
    // Instruction encoders (RP2040 datasheet table 366)
    // ------------------------------------------------------------------------

    localparam [2:0] C_ALWAYS = 0, C_NOT_X = 1, C_Y_DEC = 4, C_PIN = 6;
    localparam [1:0] W_PIN = 1;
    localparam [2:0] IN_PINS = 0;
    localparam [2:0] O_X = 1, O_PINDIRS = 4;
    localparam [2:0] S_PINS = 0, S_Y = 2, S_PINDIRS = 4;
    localparam [2:0] M_Y = 2, M_OSR = 7;
    localparam [1:0] MOP_NONE = 0, MOP_INV = 1;
    localparam [2:0] MS_Y = 2, MS_OSR = 7;

    function automatic [15:0] i_jmp(input [2:0] cond, input [4:0] addr);
        i_jmp = {3'b000, 5'd0, cond, addr};
    endfunction
    function automatic [15:0] i_wait(input pol, input [1:0] src, input [4:0] idx);
        i_wait = {3'b001, 5'd0, pol, src, idx};
    endfunction
    function automatic [15:0] i_in(input [2:0] src, input [5:0] n);
        i_in = {3'b010, 5'd0, src, n[4:0]};
    endfunction
    function automatic [15:0] i_out(input [2:0] dst, input [5:0] n);
        i_out = {3'b011, 5'd0, dst, n[4:0]};
    endfunction
    function automatic [15:0] i_push(input iffull, input blk);
        i_push = {3'b100, 5'd0, 1'b0, iffull, blk, 5'd0};
    endfunction
    function automatic [15:0] i_pull(input ifempty, input blk);
        i_pull = {3'b100, 5'd0, 1'b1, ifempty, blk, 5'd0};
    endfunction
    function automatic [15:0] i_mov(input [2:0] dst, input [1:0] op, input [2:0] src);
        i_mov = {3'b101, 5'd0, dst, op, src};
    endfunction
    function automatic [15:0] i_set(input [2:0] dst, input [4:0] data);
        i_set = {3'b111, 5'd0, dst, data};
    endfunction

    // Delay/side-set field, with SIDESET_COUNT = 2 and SIDE_EN = 1:
    // [12] side-set enable, [11] SCL direction, [10:8] delay (0-7).
    // Side-set writes SCL's DIRECTION: 1 = pull SCL low, 0 = release it.
    function automatic [15:0] dly(input [15:0] ins, input [2:0] d);   // no side-set
        dly = ins | {3'b000, 2'b00, d, 8'd0};
    endfunction
    function automatic [15:0] scl_lo(input [15:0] ins, input [2:0] d); // side 1: SCL low
        scl_lo = ins | {3'b000, 2'b11, d, 8'd0};
    endfunction
    function automatic [15:0] scl_hi(input [15:0] ins, input [2:0] d); // side 0: SCL released
        scl_hi = ins | {3'b000, 2'b10, d, 8'd0};
    endfunction

    // Configuration register builders (RP2040 bit layout).
    function automatic [31:0] pinctrl_f(input [2:0] sideset_count, input [2:0] set_count,
                                        input [5:0] out_count, input [4:0] in_base,
                                        input [4:0] sideset_base, input [4:0] set_base,
                                        input [4:0] out_base);
        pinctrl_f = {sideset_count, set_count, out_count, in_base, sideset_base, set_base, out_base};
    endfunction
    function automatic [31:0] execctrl_f(input side_en, input side_pindir, input [4:0] jmp_pin,
                                         input [4:0] wrap_top, input [4:0] wrap_bottom);
        execctrl_f = {1'b0, side_en, side_pindir, jmp_pin, 5'd0, 1'b0, 1'b0,
                      wrap_top, wrap_bottom, 7'd0};
    endfunction
    function automatic [31:0] shiftctrl_f(input [4:0] pull_thresh, input [4:0] push_thresh,
                                          input out_right, input in_right,
                                          input autopull, input autopush);
        shiftctrl_f = {2'd0, pull_thresh, push_thresh, out_right, in_right, autopull, autopush, 16'd0};
    endfunction

    // ------------------------------------------------------------------------
    // The I2C controller program. SET PINDIRS writes 2 pins: bit 0 = SDA,
    // bit 1 = SCL; 1 = pull low, 0 = release. "wait 1 pin 1" waits for SCL
    // (IN_BASE + 1) to really be high, so a target can stretch the clock.
    // ------------------------------------------------------------------------

    localparam int A_ENTRY = 2, A_BYTE = 6, A_BIT = 7, A_STOP = 15, A_START = 20, A_START_HI = 23;
    localparam int A_PUSH = 12;
    localparam int WRAP_TOP = 14, WRAP_BOTTOM = A_ENTRY;

    function automatic [15:0] prog(input int a);
        case (a)
            // Init: both output levels 0, both lines released (bus idle).
            0:  prog = i_set(S_PINS, 0);                        // set pins, 0
            1:  prog = i_set(S_PINDIRS, 0);                     // set pindirs, 0
            // Next command word.
            2:  prog = i_pull(0, 1);                            // entry: pull block
            3:  prog = i_mov(M_OSR, MOP_INV, MS_OSR);           // mov osr, ~osr
            4:  prog = i_out(O_X, 1);                           // out x, 1     (X = ~START)
            5:  prog = i_jmp(C_NOT_X, A_START);                 // jmp !x start
            // One byte + ACK: 9 bits, 16 cycles each. SCL low 8, high 8.
            6:  prog = i_set(S_Y, 8);                           // byte: set y, 8
            7:  prog = scl_lo(i_out(O_PINDIRS, 1), 3);          // bit: out pindirs, 1 side 1 [3]
            8:  prog = scl_hi(i_mov(M_Y, MOP_NONE, MS_Y), 1);   //      nop side 0 [1]
            9:  prog = dly(i_wait(1, W_PIN, 1), 1);             //      wait 1 pin 1 [1]
            10: prog = dly(i_in(IN_PINS, 1), 3);                //      in pins, 1 [3]
            11: prog = scl_lo(i_jmp(C_Y_DEC, A_BIT), 3);        //      jmp y-- bit side 1 [3]
            12: prog = i_push(0, 1);                            // push block
            13: prog = i_out(O_X, 1);                           // out x, 1     (X = ~STOP)
            14: prog = i_jmp(C_NOT_X, A_STOP);                  // jmp !x stop  (wrap top -> 2)
            // STOP: SDA low, release SCL, wait for it, release SDA.
            15: prog = dly(i_set(S_PINDIRS, 3), 3);             // stop: set pindirs, 3 [3]
            16: prog = dly(i_set(S_PINDIRS, 1), 3);             //       set pindirs, 1 [3]
            17: prog = dly(i_wait(1, W_PIN, 1), 3);             //       wait 1 pin 1 [3]
            18: prog = dly(i_set(S_PINDIRS, 0), 7);             //       set pindirs, 0 [7]
            19: prog = i_jmp(C_ALWAYS, A_ENTRY);                //       jmp entry
            // START: if SCL is low (mid-transaction, repeated START), first
            // release SDA, then SCL. Then SDA low while SCL high, then SCL low.
            20: prog = i_jmp(C_PIN, A_START_HI);                // start: jmp pin start_hi
            21: prog = dly(i_set(S_PINDIRS, 2), 3);             //        set pindirs, 2 [3]
            22: prog = dly(i_set(S_PINDIRS, 0), 3);             //        set pindirs, 0 [3]
            23: prog = dly(i_wait(1, W_PIN, 1), 3);             // start_hi: wait 1 pin 1 [3]
            24: prog = dly(i_set(S_PINDIRS, 1), 3);             //        set pindirs, 1 [3]
            25: prog = dly(i_set(S_PINDIRS, 3), 3);             //        set pindirs, 3 [3]
            26: prog = i_jmp(C_ALWAYS, A_BYTE);                 //        jmp byte
            default: prog = i_jmp(C_ALWAYS, a[4:0]);
        endcase
    endfunction

    // The same program, hand-assembled.
    function automatic [15:0] prog_hex(input int a);
        case (a)
            0: prog_hex = 16'hE000;  1: prog_hex = 16'hE080;  2: prog_hex = 16'h80A0;
            3: prog_hex = 16'hA0EF;  4: prog_hex = 16'h6021;  5: prog_hex = 16'h0034;
            6: prog_hex = 16'hE048;  7: prog_hex = 16'h7B81;  8: prog_hex = 16'hB142;
            9: prog_hex = 16'h21A1; 10: prog_hex = 16'h4301; 11: prog_hex = 16'h1B87;
           12: prog_hex = 16'h8020; 13: prog_hex = 16'h6021; 14: prog_hex = 16'h002F;
           15: prog_hex = 16'hE383; 16: prog_hex = 16'hE381; 17: prog_hex = 16'h23A1;
           18: prog_hex = 16'hE780; 19: prog_hex = 16'h0002; 20: prog_hex = 16'h00D7;
           21: prog_hex = 16'hE382; 22: prog_hex = 16'hE380; 23: prog_hex = 16'h23A1;
           24: prog_hex = 16'hE381; 25: prog_hex = 16'hE383; 26: prog_hex = 16'h0006;
           default: prog_hex = i_jmp(C_ALWAYS, a[4:0]);
        endcase
    endfunction

    // Host command word.
    function automatic [15:0] cmd(input start, input [7:0] data, input ack, input stop);
        cmd = {start, data, ack, stop, 5'd0};
    endfunction

    // ------------------------------------------------------------------------
    // Helpers. Inputs change and checks happen 1 ns after the rising edge.
    // ------------------------------------------------------------------------

    initial clk = 0;
    always #5 clk = ~clk;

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

    // A transfer: the host's command words, and the RX words they return.
    reg [15:0] txw [0:63];
    reg [15:0] rxw [0:63];
    int ntx;
    int tx_gap_at, tx_gap_len;          // writer pauses tx_gap_len cycles before word tx_gap_at
    int rx_delay;                       // reader starts rx_delay cycles late
    reg in_gap;

    logic [31:0] exp_log [$];           // expected bus log

    int div_int;                        // integer clock divisor of this test (0 = fractional)

    // Reset, load the program and config, and boot. div is the clock divisor
    // as 16.8 fixed point ({int, frac}). The SM is left disabled.
    task automatic reset_all(input [23:0] div, input int stretch_cycles);
        rst = 1;
        en = 0;
        host_tx_we = 0;
        host_tx_wdata = 0;
        host_rx_re = 0;
        stretch = stretch_cycles;
        // SIDESET_COUNT 2 (enable + 1 bit) on SCL; SET 2 pins (SDA, SCL);
        // OUT 1 pin (SDA); IN_BASE = SDA, so "pin 1" is SCL.
        pinctrl   = pinctrl_f(2, 2, 1, SDA, SCL, SDA, SDA);
        execctrl  = execctrl_f(1, 1, SCL, WRAP_TOP, WRAP_BOTTOM);   // side-set optional, pindirs
        shiftctrl = shiftctrl_f(16, 16, 0, 0, 0, 0);                 // shift left (MSB first)
        clkdiv    = {div, 8'd0};
        div_int   = (div[7:0] == 0) ? div[23:8] : 0;
        for (int i = 0; i < 32; i++)
            imem[i] = prog(i);
        {imem[33], imem[32]} = clkdiv;
        {imem[35], imem[34]} = execctrl;
        {imem[37], imem[36]} = shiftctrl;
        {imem[39], imem[38]} = pinctrl;
        step(2);
        rst = 0;
        step(8);                        // boot: load addresses 32-39
        bus_log.delete();
        exp_log.delete();
        od_err = 0;
        dir_err = 0;
        read_err = 0;
        period_err = 0;
        stray_clk = 0;
        scl_low_max = 0;
        period_exp = (stretch_cycles == 0) ? BIT * div_int : 0;
        ntx = 0;
        tx_gap_at = -1;
        tx_gap_len = 0;
        rx_delay = 0;
        in_gap = 0;
    endtask

    task automatic add(input start, input [7:0] data, input ack, input stop);
        txw[ntx] = cmd(start, data, ack, stop);
        ntx++;
    endtask

    // Wait for cond-like states with a guard.
    task automatic wait_idle(input string what);
        int guard;
        guard = 0;
        // Done: SM back at "pull block" with nothing to pull, bus released.
        while (!(pc == A_ENTRY && tx_empty && sda && scl && !gpio_oe[SDA] && !gpio_oe[SCL])) begin
            step(1);
            if (++guard > 5000)
                $fatal(1, "%s: bus never went idle", what);
        end
        step(4);
    endtask

    // Send txw[0..ntx-1] through the TX FIFO and read one RX word per
    // command word, at the same time.
    task automatic run(input string what);
        fork
            begin : writer
                int guard;
                for (int i = 0; i < ntx; i++) begin
                    if (i == tx_gap_at) begin
                        in_gap = 1;
                        step(tx_gap_len);
                        in_gap = 0;
                    end
                    guard = 0;
                    while (tx_cnt == 3'd4) begin
                        step(1);
                        if (++guard > 20000)
                            $fatal(1, "%s: TX FIFO never drained", what);
                    end
                    host_tx_we = 1;
                    host_tx_wdata = txw[i];
                    step(1);
                    host_tx_we = 0;
                end
            end
            begin : reader
                int guard;
                step(rx_delay);
                for (int i = 0; i < ntx; i++) begin
                    guard = 0;
                    while (rx_cnt == 3'd0) begin
                        step(1);
                        if (++guard > 20000)
                            $fatal(1, "%s: no RX word %0d", what, i);
                    end
                    rxw[i] = rxf[rx_rd];
                    host_rx_re = 1;
                    step(1);
                    host_rx_re = 0;
                end
            end
        join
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
                check(rxw[nb], {7'd0, ev[8:0]}, $sformatf("%s: RX word %0d", what, nb));
                nb++;
            end
        end
        check(nb, ntx, {what, ": one RX word per byte"});
        check(od_err, 0, {what, ": never drives a bus line high"});
        check(dir_err, 0, {what, ": drives only SDA/SCL"});
        check(read_err, 0, {what, ": reads only SDA/SCL"});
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

    // 1. The encoders build the hand-assembled program; the command word layout.
    task automatic test_program();
        for (int a = 0; a < 32; a++)
            check(prog(a), prog_hex(a), $sformatf("program word %0d", a));
        check(cmd(1, 8'hA0, 1, 0), 16'b1_10100000_1_0_00000, "cmd(start, A0, ack 1)");
        check(cmd(0, 8'h3C, 0, 1), 16'b0_00111100_0_1_00000, "cmd(3C, ack 0, stop)");
    endtask

    // 2. Idle: after init both lines are released and high, nothing happens on
    //    the bus, and the SM waits at "pull block".
    task automatic test_idle();
        reset_all(24'h0100, 0);
        en = 1;
        step(200);
        check(sda && scl, 1, "idle: bus high");
        check(gpio_oe, 0, "idle: no pin pulled low");
        check(gpio_out & BUS, 0, "idle: output levels are 0 (open drain)");
        check(pc, A_ENTRY, "idle: waiting at pull");
        check(dut.stall, 1, "idle: pull is stalled");
        check(bus_log.size(), 0, "idle: no bus events");
        check(od_err + dir_err + read_err + stray_clk, 0, "idle: pin rules");
    endtask

    // 3. Write n bytes to the target, at integer divisor div.
    task automatic test_write(input int div, input int n);
        string what;
        what = $sformatf("write div %0d n %0d", div, n);
        reset_all(div[15:0] << 8, 0);
        fill_tmem(8'h00);
        en = 1;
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
        reset_all(div[15:0] << 8, 0);
        fill_tmem(8'h5A);
        en = 1;
        for (int i = 0; i < n; i++)
            wbuf[i] = 8'h20 + i[7:0] ^ 8'h5A;
        xfer_read(TGT_ADDR, 8'h20, n);
        run(what);
        check_bus(what);
        check(tstate, T_IDLE, {what, ": target saw the STOP"});
    endtask

    // 5. Write, then read back what was written, in two transactions.
    task automatic test_write_read(input [23:0] div, input string name);
        string what;
        what = {"write+read ", name};
        reset_all(div, 0);
        if (div[7:0] != 0)
            period_exp = 0;             // fractional divisor: bit length varies by a clock
        fill_tmem(8'hFF);
        en = 1;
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
        reset_all(24'h0100, 0);
        fill_tmem(8'h00);
        en = 1;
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
        int waits;
        what = $sformatf("stretch %0d", st);
        reset_all(24'h0100, st);
        fill_tmem(8'h33);
        en = 1;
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

    // 8. TX FIFO runs empty mid-transaction: the SM stalls at "pull" with SCL
    //    held low, the bus waits (no events, SDA steady), then carries on.
    task automatic test_tx_underrun();
        string what;
        int nlog;
        reg sda0;
        what = "TX underrun";
        reset_all(24'h0100, 0);
        fill_tmem(8'h00);
        en = 1;
        for (int i = 0; i < 4; i++)
            wbuf[i] = pattern[i];
        xfer_write(TGT_ADDR, 8'h60, 4);
        tx_gap_at = 3;                  // after START+addr, reg, data 0
        tx_gap_len = 1200;
        fork
            run(what);
            begin
                wait (in_gap);
                while (bus_log.size() < 4)    // START + 3 bytes sent, FIFO now empty
                    step(1);
                step(100);
                check(in_gap, 1, {what, ": host still pausing"});
                check(pc, A_ENTRY, {what, ": SM waits at pull"});
                check(scl, 0, {what, ": SCL held low while waiting"});
                nlog = bus_log.size();
                sda0 = sda;
                check(nlog, 4, {what, ": START + 3 bytes so far"});
                step(200);
                check(bus_log.size(), nlog, {what, ": nothing on the bus while waiting"});
                check(sda, sda0, {what, ": SDA steady"});
                check(scl, 0, {what, ": SCL still low"});
            end
        join
        check_bus(what);
        for (int i = 0; i < 4; i++)
            check(tmem[8'h60 + i], pattern[i], $sformatf("%s: target byte %0d", what, i));
    endtask

    // 9. RX FIFO full: the host doesn't read. After 4 bytes the SM stalls at
    //    "push block" with SCL low; nothing is lost when the host reads.
    task automatic test_rx_full();
        string what;
        what = "RX full";
        reset_all(24'h0100, 0);
        fill_tmem(8'h00);
        en = 1;
        for (int i = 0; i < 6; i++)
            wbuf[i] = pattern[6 + i];
        xfer_write(TGT_ADDR, 8'hA0, 6);   // 8 bytes on the bus
        rx_delay = 2000;
        fork
            run(what);
            begin
                step(1500);
                check(rx_cnt, 4, {what, ": RX FIFO full"});
                check(pc, A_PUSH, {what, ": SM waits at push"});
                check(dut.stall, 1, {what, ": push stalled"});
                check(scl, 0, {what, ": SCL held low"});
                check(bus_log.size(), 6, {what, ": START + 5 bytes, 5th waiting to push"});
            end
        join
        check_bus(what);
        for (int i = 0; i < 6; i++)
            check(tmem[8'hA0 + i], pattern[6 + i], $sformatf("%s: target byte %0d", what, i));
    endtask

    // 10. Bit timing: inside a byte SDA only changes while SCL is low (else
    //     the monitor would log a false START/STOP), SCL is high for exactly
    //     8 * div clocks, and data is stable from 4 * div clocks before SCL
    //     rises until SCL falls.
    int t_hi_err, t_setup_err;
    task automatic test_timing(input int div);
        string what;
        int rise_t, fall_t, sda_t;
        reg in_byte;
        what = $sformatf("timing div %0d", div);
        reset_all(div[15:0] << 8, 0);
        fill_tmem(8'h00);
        en = 1;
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
                        if (in_byte && fall_t - rise_t != 8 * div)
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
        test_program();
        test_idle();
        test_write(1, 1);
        test_write(1, 4);
        test_write(3, 3);
        test_read(1, 1);
        test_read(1, 5);
        test_read(3, 2);
        test_write_read(24'h0100, "div 1");
        test_write_read(24'h0280, "div 2.5");
        test_addr_nak();
        test_stretch(5);
        test_stretch(40);
        test_tx_underrun();
        test_rx_full();
        test_timing(1);
        test_timing(2);

        $display("SM I2C SystemVerilog test passed");
        $finish;
    end
`endif
endmodule
