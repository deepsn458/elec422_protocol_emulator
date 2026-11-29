`timescale 1ns/1ps
`default_nettype none

// Mode-0, 8-bit SPI test using the real SM, GPIO controller, FIFOs, and slave.
// The SM datapath is 16 bits; the SPI slave transfers eight bits per selection.
// Compile with the first-word fall-through version of fifo.sv.
// Run from the directory containing spi_controller.hex, or use +HEX=<path>.
module tb_sm_spi;
    localparam int W = 16;
    localparam int MISO_P = 4;
    localparam int MOSI_P = 5;
    localparam int SCK_P = 6;
    localparam int CSN_P = 7;
    localparam int WAIT_PULL = 2;
    localparam int WAIT_PUSH = 10;
    localparam int GUARD_CYCLES = 20000;

    logic clk = 0;
    always #5 clk = ~clk;

    logic rst = 1;
    logic en = 0;
    wire [5:0] mem_addr;
    wire read_en;
    logic [15:0] imem [0:63];
    logic [15:0] instr;
    string hex_path;

    // The SRAM interface registers the next-PC address on the input clock.
    always @(posedge clk)
        if (read_en)
            instr <= imem[mem_addr];

    logic host_tx_we = 0;
    logic [W-1:0] host_tx_wdata = 0;
    wire [W-1:0] tx_data;
    wire [2:0] tx_wptr, tx_rptr;
    wire [2:0] tx_level = tx_wptr - tx_rptr;
    wire tx_empty = (tx_wptr == tx_rptr);
    wire tx_full = (tx_level == 4);
    wire tx_pop;

    fifo #(.DEPTH(4), .DATA_WIDTH(W)) u_tx_fifo (
        .clk(clk), .rst(rst),
        .d_in(host_tx_wdata), .w_en(host_tx_we), .r_en(tx_pop),
        .d_out(tx_data), .wptr(tx_wptr), .rptr(tx_rptr)
    );

    logic host_rx_re = 0;
    wire [W-1:0] rx_data, host_rx_data;
    wire [2:0] rx_wptr, rx_rptr;
    wire [2:0] rx_level = rx_wptr - rx_rptr;
    wire rx_empty = (rx_wptr == rx_rptr);
    wire rx_full = (rx_level == 4);
    wire rx_push;

    fifo #(.DEPTH(4), .DATA_WIDTH(W)) u_rx_fifo (
        .clk(clk), .rst(rst),
        .d_in(rx_data), .w_en(rx_push), .r_en(host_rx_re),
        .d_out(host_rx_data), .wptr(rx_wptr), .rptr(rx_rptr)
    );

    wire [W-1:0] pins_we, pins_wdata, dirs_we, dirs_wdata, pins_re;
    wire [W-1:0] gpio_in, pad_out, pad_oe;
    logic [W-1:0] pad_in;
    wire gpio_fault, gpio_fault_sticky;
    wire [2:0] fault_cause;
    wire [7:0] irq_set, irq_clr;

    sm_no_smx_instr #(.SM_ID(2'd0), .DATA_WIDTH(W)) dut (
        .clk(clk), .external_rst(rst), .en(en),
        .restart(1'b0), .clkdiv_restart(1'b0),
        .imem_loaded(1'b1), // Test the SM after the host has loaded its memory.
        .mem_addr(mem_addr), .read_en(read_en), .instr(instr),
        .tx_data(tx_data), .tx_empty(tx_empty), .tx_level(tx_level), .tx_pop(tx_pop),
        .rx_data(rx_data), .rx_full(rx_full), .rx_level(rx_level), .rx_push(rx_push),
        .gpio_in(gpio_in), .pins_re(pins_re),
        .pins_we(pins_we), .pins_wdata(pins_wdata),
        .dirs_we(dirs_we), .dirs_wdata(dirs_wdata),
        .irq_flags(8'd0), .irq_set(irq_set), .irq_clr(irq_clr)
    );

    gpio_controller #(
        .IN_ONLY(16'h000F), .BIDIR(16'h0FF0), .OUT_ONLY(16'hF000),
        .DATA_WIDTH(W), .SAFE_OUT(16'h0080)) u_gpio (
        .clk(clk), .rst(rst),
        .pins_we(pins_we), .pins_wdata(pins_wdata),
        .dirs_we(dirs_we), .dirs_wdata(dirs_wdata), .pins_re(pins_re),
        .gpio_in(gpio_in), .gpio_fault(gpio_fault),
        .clr_fault(1'b0), .fault(gpio_fault_sticky), .fault_cause(fault_cause),
        .pad_in(pad_in), .pad_out(pad_out), .pad_oe(pad_oe)
    );

    // Deselect the test peripheral until its CS output driver is enabled.
    wire spi_cs_n = pad_oe[CSN_P] ? pad_out[CSN_P] : 1'b1;
    wire spi_sck = pad_oe[SCK_P] ? pad_out[SCK_P] : 1'b0;
    wire spi_mosi = pad_oe[MOSI_P] ? pad_out[MOSI_P] : 1'b0;
    wire slave_miso, slave_miso_oe, slave_rx_valid;
    wire [7:0] slave_rx_data;
    logic [7:0] slave_tx_data = 0;
    logic loopback = 0;

    spi_slave #(.DATA_WIDTH(8)) u_slave (
        .clk(clk), .rst(rst), .cpol(1'b0), .cpha(1'b0),
        .sclk(spi_sck), .cs_n(spi_cs_n), .mosi(spi_mosi),
        .miso(slave_miso), .miso_oe(slave_miso_oe),
        .tx_data(slave_tx_data), .rx_data(slave_rx_data),
        .rx_valid(slave_rx_valid), .loaded()
    );

    // Model pad feedback and the external peripheral's MISO connection.
    always_comb begin
        pad_in = pad_out & pad_oe;
        pad_in[MISO_P] = loopback ? spi_mosi :
                        (slave_miso_oe ? slave_miso : 1'b0);
    end

    task automatic step(input int cycles);
        repeat (cycles) begin
            @(posedge clk);
            #1; // Observe registered results before changing host inputs.
        end
    endtask

    task automatic check(input logic [31:0] got, input logic [31:0] expected,
                         input string description);
        if (got !== expected)
            $fatal(1, "%s: got %h, expected %h", description, got, expected);
    endtask

    // Each FIFO word carries the next transmitted byte in its upper half.
    task automatic tx_put(input logic [7:0] data);
        int waited;
        waited = 0;
        while (tx_full) begin
            step(1);
            if (++waited > GUARD_CYCLES)
                $fatal(1, "TX FIFO remained full");
        end
        host_tx_wdata = {data, 8'd0};
        host_tx_we = 1;
        step(1);
        host_tx_we = 0;
    endtask

    // Capture the visible FIFO head before the clock edge that consumes it.
    task automatic rx_get(output logic [7:0] data);
        int waited;
        waited = 0;
        while (rx_empty) begin
            step(1);
            if (++waited > GUARD_CYCLES)
                $fatal(1, "RX FIFO timed out");
        end
        check(host_rx_data[15:8], 0, "RX word upper byte");
        data = host_rx_data[7:0];
        host_rx_re = 1;
        step(1);
        host_rx_re = 0;
    endtask

    // Monitor the physical SPI bus and the peripheral's independently decoded
    // MOSI bytes. Count enabled SM cycles to support fractional clock division.
    bit checking = 0;
    int sm_cycles = 0;
    int frame_count = 0;
    int slave_count = 0;
    int pull_stalls = 0;
    int push_stalls = 0;
    logic [7:0] wire_bytes [0:63];
    logic [7:0] slave_bytes [0:63];
    bit previous_cs = 1;
    bit previous_sck = 0;
    bit previous_mosi = 0;
    int bit_count = 0;
    int last_edge = 0;
    int selected_at = 0;
    logic [7:0] sampled_byte = 0;

    always @(posedge clk) begin
        if (checking && !rst) begin
            if (dut.ce)
                sm_cycles = sm_cycles + 1;
            if (tx_pop && tx_empty)
                $fatal(1, "TX FIFO underflow");
            if (rx_push && rx_full)
                $fatal(1, "RX FIFO overflow");
            if (host_tx_we && tx_full)
                $fatal(1, "Host wrote a full TX FIFO");
            if (host_rx_re && rx_empty)
                $fatal(1, "Host read an empty RX FIFO");
            if (gpio_fault || gpio_fault_sticky)
                $fatal(1, "GPIO fault, cause=%b", fault_cause);
            if (dut.pc >= 32)
                $fatal(1, "Execution entered config memory, PC=%0d", dut.pc);
            if (irq_set != 0 || irq_clr != 0)
                $fatal(1, "Unexpected IRQ activity");
            if (dut.active && dut.stall) begin
                if (dut.pc == WAIT_PULL)
                    pull_stalls = pull_stalls + 1;
                else if (dut.pc == WAIT_PUSH)
                    push_stalls = push_stalls + 1;
                else
                    $fatal(1, "Unexpected stall at PC=%0d", dut.pc);
                if (!spi_cs_n || spi_sck)
                    $fatal(1, "Blocking FIFO operation did not leave SPI idle");
            end
            if (slave_rx_valid) begin
                if (slave_count == 64)
                    $fatal(1, "Too many slave words");
                slave_bytes[slave_count] = slave_rx_data;
                slave_count = slave_count + 1;
            end
        end

        #2; // GPIO registers have now applied the current SM instruction.
        if (checking && !rst) begin
            if (previous_cs && !spi_cs_n) begin
                if (spi_sck)
                    $fatal(1, "Mode 0 requires SCK low at chip selection");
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
                bit_count = bit_count + 1;
                if (bit_count > 8)
                    $fatal(1, "More than eight SPI bits");
                last_edge = sm_cycles;
            end
            if (!spi_cs_n && previous_sck && !spi_sck) begin
                check(sm_cycles - last_edge, 3, "SCK high cycles");
                last_edge = sm_cycles;
            end
            if (!spi_cs_n && previous_sck && spi_sck &&
                previous_mosi != spi_mosi)
                $fatal(1, "MOSI changed during the high clock phase");
            if (!previous_cs && spi_cs_n) begin
                check(bit_count, 8, "Bits per chip selection");
                check(spi_sck, 0, "SCK low at chip deselection");
                check(sm_cycles - last_edge, 2, "CS hold after final falling edge");
                if (frame_count == 64)
                    $fatal(1, "Too many SPI frames");
                wire_bytes[frame_count] = sampled_byte;
                frame_count = frame_count + 1;
            end
            if (spi_cs_n && spi_sck)
                $fatal(1, "SCK high while SPI idle");
            previous_cs = spi_cs_n;
            previous_sck = spi_sck;
            previous_mosi = spi_mosi;
        end
    end

    // Load exactly 32 code slots and eight config halfwords, low half first.
    // Divider sweeps replace only CLKDIV in the already assembled memory image.
    task automatic reset_all(input logic [23:0] divisor);
        logic [31:0] divider_word;
        checking = 0;
        rst = 1;
        en = 0;
        host_tx_we = 0;
        host_tx_wdata = 0;
        host_rx_re = 0;
        loopback = 0;
        slave_tx_data = 0;
        for (int address = 0; address < 64; address++)
            imem[address] = 16'hA042;
        $readmemh(hex_path, imem, 0, 39);
        check({imem[35], imem[34]}, 32'h4000A100, "EXECCTRL image");
        check({imem[37], imem[36]}, 32'h10800000, "SHIFTCTRL image");
        check({imem[39], imem[38]}, 32'h70121885, "PINCTRL image");
        divider_word = {divisor, 8'd0};
        {imem[33], imem[32]} = divider_word;
        step(3);
        rst = 0;
        step(8);
        check(dut.pc, 0, "PC after boot");
        check(dut.clkdiv, divider_word, "Loaded CLKDIV");
        check(dut.execctrl, 32'h4000A100, "Loaded EXECCTRL");
        check(dut.shiftctrl, 32'h10800000, "Loaded SHIFTCTRL");
        check(dut.pinctrl, 32'h70121885, "Loaded PINCTRL");
        sm_cycles = 0;
        frame_count = 0;
        slave_count = 0;
        pull_stalls = 0;
        push_stalls = 0;
        bit_count = 0;
        previous_cs = 1;
        previous_sck = 0;
        previous_mosi = 0;
        checking = 1;
        en = 1;
    endtask

    task automatic wait_idle();
        int waited;
        waited = 0;
        while (dut.pc != WAIT_PULL || !tx_empty ||
               pad_oe[7:4] !== 4'b1110) begin
            step(1);
            if (++waited > GUARD_CYCLES)
                $fatal(1, "SM did not return to idle");
        end
        check(pad_oe[7:4], 4'b1110, "MISO input and three SPI outputs");
        check(spi_cs_n, 1, "Idle CS_N");
        check(spi_sck, 0, "Idle SCK");
    endtask

    logic [7:0] pattern [0:7];
    logic [7:0] response [0:7];

    // Checks the first `count` frames against `pattern`. (Icarus can't pass
    // an unpacked array to a task, so the expected bytes come from the
    // module-level array; every test sends `pattern`.)
    task automatic check_frames(input int count);
        check(frame_count, count, "Completed chip selections");
        check(slave_count, count, "Slave-decoded words");
        for (int index = 0; index < count; index++) begin
            check(wire_bytes[index], pattern[index], $sformatf("MOSI byte %0d", index));
            check(slave_bytes[index], pattern[index], $sformatf("Slave byte %0d", index));
        end
    endtask

    task automatic test_full_duplex(input logic [23:0] divisor);
        logic [7:0] received;
        reset_all(divisor);
        wait_idle();
        step(40);
        check(frame_count, 0, "Empty TX FIFO generates no SPI frames");
        check(pull_stalls > 0, 1, "Empty TX FIFO blocks PULL");
        for (int index = 0; index < 8; index++) begin
            slave_tx_data = response[index];
            tx_put(pattern[index]);
            rx_get(received);
            check(received, response[index], $sformatf("Independent MISO byte %0d", index));
        end
        wait_idle();
        step(12);
        check_frames(8);
        check(rx_level, 0, "No extra receive words");
        $display("PASS full_duplex divisor=%h", divisor);
    endtask

    task automatic test_loopback();
        logic [7:0] received;
        reset_all(24'h000400);
        loopback = 1;
        wait_idle();
        // Concurrent host writes and reads exercise FIFO pointer wrapping.
        fork
            begin
                for (int index = 0; index < 8; index++)
                    tx_put(pattern[index]);
            end
            begin
                for (int index = 0; index < 8; index++) begin
                    rx_get(received);
                    check(received, pattern[index], $sformatf("Loopback byte %0d", index));
                end
            end
        join
        wait_idle();
        step(12);
        check_frames(8);
        check(rx_level, 0, "Loopback RX drained");
        $display("PASS queued_loopback");
    endtask

    task automatic test_rx_full();
        logic [7:0] received;
        int waited;
        int frames_while_full;
        reset_all(24'h000400);
        slave_tx_data = 8'h96;
        wait_idle();
        for (int index = 0; index < 5; index++)
            tx_put(pattern[index]);
        waited = 0;
        while (push_stalls == 0) begin
            step(1);
            if (++waited > GUARD_CYCLES)
                $fatal(1, "SM did not block at PUSH with full RX FIFO");
        end
        check(rx_full, 1, "RX FIFO full at blocked PUSH");
        check(dut.pc, WAIT_PUSH, "Blocked PUSH address");
        check(frame_count, 5, "Fifth wire transfer completed before PUSH stall");
        check(dut.isr_q, 16'h0096, "Pending fifth byte retained in ISR");
        frames_while_full = frame_count;
        step(80);
        check(frame_count, frames_while_full, "No new transfer while RX full");
        check(rx_level, 4, "Full RX FIFO holds four words");
        check(push_stalls > 0, 1, "Full RX FIFO blocks PUSH");
        for (int index = 0; index < 5; index++) begin
            rx_get(received);
            check(received, 8'h96, $sformatf("RX-full retained byte %0d", index));
        end
        wait_idle();
        tx_put(pattern[5]);
        rx_get(received);
        check(received, 8'h96, "Transfer after RX-full recovery");
        wait_idle();
        step(12);
        check_frames(6);
        check(rx_level, 0, "RX-full recovery drained all words");
        $display("PASS rx_full_block_and_recover");
    endtask

    initial begin
        if (!$value$plusargs("HEX=%s", hex_path))
            hex_path = "spi_controller.hex";
        if ($test$plusargs("DUMP")) begin
            $dumpfile("tb_sm_spi.vcd");
            $dumpvars(0, tb_sm_spi);
        end
        pattern[0] = 8'h55; pattern[1] = 8'h00;
        pattern[2] = 8'hFF; pattern[3] = 8'h01;
        pattern[4] = 8'h80; pattern[5] = 8'hA5;
        pattern[6] = 8'h3C; pattern[7] = 8'hC3;
        response[0] = 8'h96; response[1] = 8'h69;
        response[2] = 8'hF0; response[3] = 8'h0F;
        response[4] = 8'h7E; response[5] = 8'h81;
        response[6] = 8'h33; response[7] = 8'hCC;

        test_full_duplex(24'h000400); // Default divider 4.
        test_full_duplex(24'h000200); // Divider 2.
        test_full_duplex(24'h000280); // Fractional divider 2.5.
        test_loopback();
        test_rx_full();
        $display("SM SPI SystemVerilog tests passed");
        $finish;
    end

    initial begin
        #10000000;
        $fatal(1, "Global SPI test timeout");
    end
endmodule

`default_nettype wire
