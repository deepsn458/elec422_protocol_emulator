// Tiny Tapeout pin wrapper for pio_spi_top (SPI mode 0).
// ui_in:  [0] MOSI, [1] SCLK, [2] CS_N, [6:3] input GPIO, [7] clear fault
// uo_out: [0] MISO, [1] MISO OE, [2] program loaded, [3] fault,
//         [7:4] output GPIO
// uio:    eight bidirectional GPIO pins
`default_nettype none

module tt_um_deepsn458_pio_spi_top (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
    wire [15:0] pad_in = {4'b0000, uio_in, ui_in[6:3]};
    wire [15:0] pad_out;
    wire [15:0] pad_oe;
    wire miso, miso_oe, loaded, fault;
    wire [2:0] fault_cause;
    wire [7:0] irq_flags;
    reg clear_fault_q;

    always @(posedge clk) begin
        if (!rst_n) clear_fault_q <= 1'b0;
        else        clear_fault_q <= ui_in[7];
    end

    pio_spi_top u_pio (
        .clk(clk),
        .rst(~rst_n),
        .cpol(1'b0),
        .cpha(1'b0),
        .sclk(ui_in[1]),
        .cs_n(ui_in[2]),
        .mosi(ui_in[0]),
        .miso(miso),
        .miso_oe(miso_oe),
        .en(ena),
        .restart(1'b0),
        .clkdiv_restart(1'b0),
        .loaded(loaded),
        .pad_in(pad_in),
        .pad_out(pad_out),
        .pad_oe(pad_oe),
        .clr_fault(ui_in[7] & ~clear_fault_q),
        .fault(fault),
        .fault_cause(fault_cause),
        .irq_flags(irq_flags)
    );

    assign uo_out  = {pad_out[15:12], fault, loaded, miso_oe, miso};
    assign uio_out = pad_out[11:4];
    assign uio_oe  = pad_oe[11:4];

    wire _unused = &{fault_cause, irq_flags, pad_out[3:0], pad_oe[15:12], pad_oe[3:0], 1'b0};
endmodule

`default_nettype wire
