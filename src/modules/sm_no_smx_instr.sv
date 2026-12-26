// sm - one PIO state machine (RP2040 datasheet, chapter 3)
//      instructions are only going to be executed from instruction memory
// Glue logic around the state machine's datapath blocks:
//   * decode   - instruction fields, delay/side-set split, IRQ index
//   * isr      - input shift register  (IN, PUSH, autopush, MOV ISR, OUT ISR)
//   * osr      - output shift register (OUT, PULL, autopull, MOV OSR)
//   * regfile  - scratch registers X (reg 1) and Y (reg 2); reg 0 reads 0
//   * clockdiv - 16.8 fractional clock divider -> clock enable 'tick'
//   * program_counter - the PC register
//   * usb_rx_check - CRC16 check of received USB packets (IN/MOV source 4)
//
// The instruction memory (64 x 16-bit words) lives outside this module:
//   * mem_addr / read_en / instr: the memory is a synchronous SRAM (the IHP
//     64x16 macro): it registers mem_addr on a clock edge and outputs that
//     word after the edge. So mem_addr is the NEXT PC (the value the PC loads
//     on that same edge), and instr is always the word at the current PC,
//     with no lost cycles. Holding the PC (stall, delay, disabled, clock
//     divider) re-reads the same address. During rst, mem_addr is 32 and
//     read_en is high, so the first config word is ready on the first cycle
//     after rst falls; rst must be high for at least one clock edge. read_en
//     is always 1; connect it to the SRAM's A_REN.
//   * Memory map:
//       0-31   program
//       32-33  CLKDIV    [15:0], [31:16]
//       34-35  EXECCTRL  [15:0], [31:16]
//       36-37  SHIFTCTRL [15:0], [31:16]
//       38-39  PINCTRL   [15:0], [31:16]
//   * Boot: rst puts the PC at 32. For the next 8 cycles the SM loads one
//     word per cycle into its config registers, then branches to 0 and runs
//     the program. Nothing executes during boot, even with en high, and the
//     clock divider is held so its first tick is on the PC = 0 cycle. Only
//     rst reboots; SM_RESTART keeps the loaded config.
//   * branch_en / branch_addr (internal): tell the PC what to load next.
//     branch_addr always holds the next PC, so stalls, delay cycles and
//     disabled cycles hold the PC by "branching" to the current address, and
//     wrap is a branch to WRAP_BOTTOM. During a run the PC stays in 0-31
//     (31 wraps to 0), so pc[5] is high only during boot.
//
// One instruction runs per enabled cycle. An instruction that cannot finish
// (WAIT not met, blocking PUSH/PULL on a full/empty FIFO, autopush/autopull
// stall, IRQ WAIT) stalls: it has no effect except side-set, and runs again
// on the next enabled cycle. Delay cycles start after it completes.
//
// GPIO fault: when the GPIO controller raises gpio_fault (a pin access the
// pin cannot do), the PC branches to FAULT_VEC (EXECCTRL[23:19]) on that
// cycle, whether the instruction completed, stalled or was in its delay.
// The delay counter and any pending IRQ WAIT are cleared; other effects of
// the faulting instruction (X/Y, ISR/OSR, FIFOs) still happen. Blocking the
// pins themselves is the GPIO controller's job.
//
// Instruction word: [15:13] opcode, [12:8] delay/side-set, [7:5] arg1,
// [4:0] arg2. The configuration registers use the RP2040 SMx_CLKDIV,
// SMx_EXECCTRL, SMx_SHIFTCTRL and SMx_PINCTRL bit layouts.
//
// Differences from RP2040: OUT_STICKY, INLINE_OUT_EN and FJOIN are not
// implemented (EXECCTRL[23:19] holds FAULT_VEC instead of OUT_EN_SEL), and SM_RESTART also clears the OSR contents (RP2040 keeps
// them). SHIFTCTRL[15:0] (reserved on RP2040) goes out on host_cfg, and IN
// and MOV source 4 (reserved on RP2040) read the USB receive checker, which
// watches every IN PINS, 1 with D+ at IN_BASE and D- at IN_BASE + 1:
//   IN  source 4: {CRC good, zeros, samples mod 16}
//   MOV source 4: all ones if the CRC is good, else 0; restarts the checker
// There is no SMx_INSTR (forced instruction) port, and OUT EXEC /
// MOV EXEC are not supported: every instruction comes from instruction memory.

`default_nettype none

module sm_no_smx_instr #(
  parameter logic [1:0] SM_ID = 2'd0,     // state machine number, for IRQ rel
  // Width of X, Y, ISR, OSR, the FIFO words and the GPIO buses. Must be a
  // power of two from 8 to 32 (5-bit instruction fields address up to 32).
  parameter int DATA_WIDTH = 16,
  // Width of tx_level / rx_level: $clog2(FIFO depth) + 1, at most 4.
  parameter int LEVEL_WIDTH = 3
) (
  input  logic        clk,
  input  logic        external_rst,                 // synchronous, active high

  // CTRL register
  input  logic        en,                  // SM_ENABLE
  input  logic        restart,             // SM_RESTART, one-cycle pulse
  input  logic        clkdiv_restart,      // CLKDIV_RESTART, one-cycle pulse

  input logic imem_loaded,                 // signal from SPI SLAVE, latched signal

  // Instruction memory: program at 0-31, config words at 32-39
  output logic [5:0]  mem_addr,            // next PC (synchronous memory read)
  output logic        read_en,
  input  logic [15:0] instr,               // memory[PC]: registered read of mem_addr

  // TX FIFO (host -> SM), first-word fall-through
  input  logic [DATA_WIDTH-1:0] tx_data,   // oldest word, valid when !tx_empty
  input  logic        tx_empty,
  input  logic [LEVEL_WIDTH-1:0] tx_level, // words held (MOV STATUS)
  output logic        tx_pop,

  // RX FIFO (SM -> host)
  output logic [DATA_WIDTH-1:0] rx_data,
  input  logic        rx_full,
  input  logic [LEVEL_WIDTH-1:0] rx_level,
  output logic        rx_push,

  // GPIO: DATA_WIDTH-bit write masks and data for pin levels and directions
  input  logic [DATA_WIDTH-1:0] gpio_in,
  // GPIOs this cycle's instruction reads (IN PINS, WAIT GPIO/PIN, JMP PIN),
  // for the GPIO controller's read check. MOV x, PINS reads all pins and is
  // not reported: pins that cannot be read just read as 0.
  output logic [DATA_WIDTH-1:0] pins_re,
  output logic [DATA_WIDTH-1:0] pins_we,
  output logic [DATA_WIDTH-1:0] pins_wdata,
  output logic [DATA_WIDTH-1:0] dirs_we,
  output logic [DATA_WIDTH-1:0] dirs_wdata,
  // From the GPIO controller: this cycle's pin access targets a pin that
  // cannot do it. Must be the per-cycle (combinational) fault, not a sticky
  // flag, or the SM would be held at FAULT_VEC.
  input  logic        gpio_fault,

  // SHIFTCTRL[15:0]: host interface options, used by the top level
  output logic [15:0] host_cfg,

  // IRQ flags shared by all state machines
  input  logic [7:0]  irq_flags,
  output logic [7:0]  irq_set,
  output logic [7:0]  irq_clr
);

  // Counts (bit counts, thresholds, pin counts) run 0..DATA_WIDTH and need
  // CW bits; pin numbers and isr/osr shift amounts need DW_BITS bits.
  localparam int DW_BITS = $clog2(DATA_WIDTH);
  localparam int CW      = DW_BITS + 1;
  localparam logic [CW-1:0] FULL = DATA_WIDTH;
  localparam logic [DATA_WIDTH-1:0] ONE = 1;

  // Config words in instruction memory
  localparam logic [5:0] CFG_BASE = 6'd32;
  localparam logic [5:0] CFG_LAST = 6'd39;

  // OUT destinations
  localparam logic [2:0] OUT_PINS    = 3'd0;
  localparam logic [2:0] OUT_X       = 3'd1;
  localparam logic [2:0] OUT_Y       = 3'd2;
  localparam logic [2:0] OUT_PINDIRS = 3'd4;
  localparam logic [2:0] OUT_PC      = 3'd5;
  localparam logic [2:0] OUT_ISR     = 3'd6;
  localparam logic [2:0] OUT_EXEC    = 3'd7;

  // MOV destinations
  localparam logic [2:0] MOV_PINS = 3'd0;
  localparam logic [2:0] MOV_X    = 3'd1;
  localparam logic [2:0] MOV_Y    = 3'd2;
  localparam logic [2:0] MOV_EXEC = 3'd4;
  localparam logic [2:0] MOV_PC   = 3'd5;
  localparam logic [2:0] MOV_ISR  = 3'd6;
  localparam logic [2:0] MOV_OSR  = 3'd7;

  // SET destinations
  localparam logic [2:0] SET_PINS    = 3'd0;
  localparam logic [2:0] SET_X       = 3'd1;
  localparam logic [2:0] SET_Y       = 3'd2;
  localparam logic [2:0] SET_PINDIRS = 3'd4;

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  // Low n bits set, n = 0..DATA_WIDTH (1 << DATA_WIDTH is 0, so 0 - 1 gives
  // all ones).
  function automatic logic [DATA_WIDTH-1:0] lowmask(input logic [CW-1:0] n);
    lowmask = (ONE << n) - ONE;
  endfunction

  // Rotate left by s: maps bit 0 to GPIO s, wrapping after the last GPIO.
  function automatic logic [DATA_WIDTH-1:0] rotl(input logic [DATA_WIDTH-1:0] v,
                                                 input logic [DW_BITS-1:0] s);
    rotl = (v << s) | (v >> (FULL - CW'(s)));
  endfunction

  // Rotate right by s: GPIO s becomes bit 0.
  function automatic logic [DATA_WIDTH-1:0] rotr(input logic [DATA_WIDTH-1:0] v,
                                                 input logic [DW_BITS-1:0] s);
    rotr = (v >> s) | (v << (FULL - CW'(s)));
  endfunction

  function automatic logic [DATA_WIDTH-1:0] bitrev(input logic [DATA_WIDTH-1:0] v);
    logic [DATA_WIDTH-1:0] r;
    for (int i = 0; i < DATA_WIDTH; i++)
      r[i] = v[DATA_WIDTH - 1 - i];
    bitrev = r;
  endfunction

  // Count clamped to DATA_WIDTH.
  function automatic logic [CW-1:0] clampw(input logic [5:0] n);
    clampw = (n > FULL) ? FULL : n[CW-1:0];
  endfunction

  // 5-bit count/threshold field where 0 encodes 32, clamped to DATA_WIDTH.
  function automatic logic [CW-1:0] count32(input logic [4:0] n);
    count32 = (n == 5'd0) ? FULL : clampw({1'b0, n});
  endfunction

  //Reset logic: hold the sm in reset for an extra cycle after loaded is
  //asserted so the sramr reads from addr 32 one cycle after reset is cleared
  logic loaded_q;
  logic rst;
  assign rst = external_rst || !loaded_q;

  always_ff @ (posedge clk)
      loaded_q <= imem_loaded;

  // ---------------------------------------------------------------------------
  // Configuration registers, loaded from memory 32-39 at boot
  // ---------------------------------------------------------------------------

  logic [31:0] clkdiv, execctrl, shiftctrl, pinctrl;
  logic [5:0]  pc;
  logic        booting;          // PC is in 32-39: loading config

  assign booting = pc[5];

  always_ff @(posedge clk) begin
    if (rst) begin               // RP2040 reset values until boot loads them
      clkdiv    <= 32'h0001_0000;
      execctrl  <= 32'h0001_F000;
      shiftctrl <= 32'h000C_0000;
      pinctrl   <= 32'h1400_0000;
    end else if (booting) begin  // low half at the even address
      case (pc[2:0])
        3'd0: clkdiv[15:0]     <= instr;
        3'd1: clkdiv[31:16]    <= instr;
        3'd2: execctrl[15:0]   <= instr;
        3'd3: execctrl[31:16]  <= instr;
        3'd4: shiftctrl[15:0]  <= instr;
        3'd5: shiftctrl[31:16] <= instr;
        3'd6: pinctrl[15:0]    <= instr;
        3'd7: pinctrl[31:16]   <= instr;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // Configuration fields
  // ---------------------------------------------------------------------------

  logic        side_en, side_pindir;
  logic [DW_BITS-1:0] jmp_pin;
  logic [4:0]  wrap_top, wrap_bottom;
  logic [4:0]  fault_vec;
  logic        status_sel;
  logic [3:0]  status_n;
  logic [CW-1:0] pull_thresh, push_thresh;
  logic        out_dir, in_dir, autopull, autopush;
  logic [2:0]  sideset_count, set_count;
  logic [CW-1:0] out_count;
  logic [DW_BITS-1:0] in_base, sideset_base, set_base, out_base;
  logic [15:0] div_int;
  logic [7:0]  div_frac;

  assign side_en       = execctrl[30]; // if 1, the MSB of the delay/side-set field is used to enable/disable side set
  assign side_pindir   = execctrl[29]; // if 1, side-set data is asserted to pin dirs instead of pin values
  assign jmp_pin       = execctrl[24 +: DW_BITS]; // the gpio number to use as the jmp pin (mod DATA_WIDTH)
  assign fault_vec     = execctrl[23:19]; // GPIO fault handler address (RP2040 OUT_EN_SEL, unused here)
  assign wrap_top      = execctrl[16:12]; // after reaching this address, execution is wrapped to wrap_bottom 
  assign wrap_bottom   = execctrl[11:7]; // after reaching wrap_top, execution is wrapped to this instruction
  assign status_sel    = execctrl[4]; // if 1, use tx fifo level for comparison for MOV X, STATUS instr. Else use rx level
  assign status_n      = execctrl[3:0]; // The actual tx/rx fifo level to use as comparison

  assign pull_thresh   = count32(shiftctrl[29:25]); //num bits shifted out of osr before autopull or conditional pull will take place
  assign push_thresh   = count32(shiftctrl[24:20]); // same as above but for isr
  assign out_dir       = shiftctrl[19]; //left or right direction for output shift dir
  assign in_dir        = shiftctrl[18]; //same as above for isr
  assign autopull      = shiftctrl[17]; // enable or disable autopull
  assign autopush      = shiftctrl[16]; //enable or disable autopush
  assign host_cfg      = shiftctrl[15:0]; // host interface options (pio_spi_top)

  assign sideset_count = (pinctrl[31:29] > 3'd5) ? 3'd5 : pinctrl[31:29]; //num bits to be used as sideset (max 5)
  assign set_count     = (pinctrl[28:26] > 3'd5) ? 3'd5 : pinctrl[28:26]; //how many pins are asserted by set (max 5)
  assign out_count     = clampw(pinctrl[25:20]); //num pins assered by OUT or MOV instructions (max DATA_WIDTH)
  // Pin numbers are 5-bit fields; only the low DW_BITS bits are used (mod DATA_WIDTH).
  assign in_base       = pinctrl[15 +: DW_BITS]; // base pin for input
  assign sideset_base  = pinctrl[10 +: DW_BITS];
  assign set_base      = pinctrl[5  +: DW_BITS];
  assign out_base      = pinctrl[0  +: DW_BITS];

  assign div_int       = clkdiv[31:16];
  assign div_frac      = clkdiv[15:8];

  // Instruction fields from u_decode
  logic [2:0] arg1;
  logic [4:0] arg2;
  logic [5:0] bit_count;         // IN/OUT bit count, 1..32

  // IN/OUT bit count clamped to DATA_WIDTH, and the isr/osr encoding of it
  // (DW_BITS bits, 0 = DATA_WIDTH).
  logic [CW-1:0]      io_count;
  logic [DW_BITS-1:0] io_n;

  assign io_count = clampw(bit_count);
  assign io_n     = io_count[DW_BITS-1:0];

  // ---------------------------------------------------------------------------
  // Submodules
  // ---------------------------------------------------------------------------

  logic        tick;

  // Program counter. pc_en is always high: the SM holds the PC on stalled,
  // delayed and disabled cycles by branching to the current address. Reset
  // puts it at CFG_BASE to start the boot.
  logic        branch_en;          // 1 = PC loads branch_addr
  logic [5:0]  branch_addr;        // next PC

  program_counter #(
    .MEM_ADDR_WIDTH  (6),
    .BYTE_INCREMENT  (1),
    .SRAM_BYTE_WIDTH (1),
    .MEM_START_OFFSET(CFG_BASE)
  ) u_pc (
    .clk        (clk),
    .rst_n      (!rst),
    .pc_en      (1'b1),
    .branch_en  (branch_en),
    .branch_addr(branch_addr),
    .pc         (pc),
    .next_pc    (mem_addr),
    .read_en    ()
  );

  // Always read, including during rst: the read on the last rst edge is
  // what puts the first config word (address 32) on instr when rst falls.
  // (u_pc's read_en is low during rst, which would leave instr stale.)
  assign read_en = 1'b1;

  clockdiv u_clockdiv (
    .clk      (clk),
    .rst      (rst | clkdiv_restart | booting),
    .div_int  (div_int),
    .div_frac (div_frac),
    .tick     (tick)
  );

  // Scratch registers. Port 1 always reads X, port 2 always reads Y.
  // The regfile writes on the rising clock edge.
  logic        xy_we;
  logic [1:0]  xy_addr;
  logic [DATA_WIDTH-1:0] xy_wdata;
  logic [DATA_WIDTH-1:0] x, y;

  regfile #(
    .REG_WIDTH (DATA_WIDTH),
    .NUMREGS   (3)
  ) u_xy (
    .clk       (clk),
    .w_en      (xy_we),
    .src_reg_1 (2'd1),
    .src_reg_2 (2'd2),
    .dest_reg  (xy_addr),
    .w_data    (xy_wdata),
    .r_data_1  (x),
    .r_data_2  (y)
  );

  // ISR. Its synchronous reset also serves as the PUSH / autopush clear.
  logic        isr_clear, isr_load, isr_shift;
  logic [CW-1:0]         isr_load_cnt;
  logic [DATA_WIDTH-1:0] isr_din;
  logic [DATA_WIDTH-1:0] isr_q, isr_shift_q;
  logic [CW-1:0]         isr_cnt, isr_shift_cnt;

  isr #(
    .DATA_WIDTH (DATA_WIDTH)
  ) u_isr (
    .clk       (clk),
    .rst       (rst | restart | isr_clear),
    .ce        (1'b1),
    .load      (isr_load),
    .load_cnt  (isr_load_cnt),
    .shift     (isr_shift),
    .n         (io_n),
    .dir       (in_dir),
    .din       (isr_din),
    .q         (isr_q),
    .cnt       (isr_cnt),
    .shift_q   (isr_shift_q),
    .shift_cnt (isr_shift_cnt)
  );

  logic        osr_load, osr_shift;
  logic [DATA_WIDTH-1:0] osr_din;
  logic [DATA_WIDTH-1:0] osr_q, out_data;
  logic [CW-1:0]         osr_cnt, osr_shift_cnt;

  osr #(
    .DATA_WIDTH (DATA_WIDTH)
  ) u_osr (
    .clk       (clk),
    .rst       (rst | restart),
    .ce        (1'b1),
    .load      (osr_load),
    .shift     (osr_shift),
    .n         (io_n),
    .dir       (out_dir),
    .din       (osr_din),
    .q         (osr_q),
    .shifted   (out_data),
    .cnt       (osr_cnt),
    .shift_cnt (osr_shift_cnt)
  );

  // ---------------------------------------------------------------------------
  // Instruction source and execution enable
  // ---------------------------------------------------------------------------

  logic [4:0]  delay_cnt;      // delay cycles left after the last instruction
  logic        irq_waiting;    // IRQ WAIT has set its flag, waiting for clear

  logic        ce;             // program execution enable for this cycle
  logic        active;         // an instruction is executing this cycle
  logic        stall;          // ...but cannot complete
  logic        done;           // ...and completes

  assign ce          = en & tick & !booting;
  assign active      = ce && (delay_cnt == 5'd0);
  assign done        = active && !stall;

  // ---------------------------------------------------------------------------
  // Decode
  // ---------------------------------------------------------------------------

  logic       is_jmp, is_wait, is_in, is_out, is_push, is_pull, is_mov, is_irq, is_set;
  logic       blk, if_flag;      // PUSH/PULL Block and IfFull/IfEmpty bits
  logic       irq_clr_bit, irq_wait_bit;
  logic [1:0] mov_op;
  logic [2:0] mov_srcsel;        // MOV source
  logic [1:0] wait_src;          // WAIT source
  logic       wait_pol;          // WAIT polarity
  logic [4:0] delay;
  logic       ss_valid;          // instruction performs a side-set
  logic [2:0] ss_bits;           // side-set data bits, 0..5
  logic [4:0] ss_value;          // side-set data, right-aligned
  logic [2:0] irq_idx;
  logic [7:0] irq_bit;

  decode #(
    .SM_ID (SM_ID)
  ) u_decode (
    .ins           (instr),
    .sideset_count (sideset_count),
    .side_en       (side_en),
    .arg1          (arg1),
    .arg2          (arg2),
    .bit_count     (bit_count),
    .is_jmp        (is_jmp),
    .is_wait       (is_wait),
    .is_in         (is_in),
    .is_out        (is_out),
    .is_push       (is_push),
    .is_pull       (is_pull),
    .is_mov        (is_mov),
    .is_irq        (is_irq),
    .is_set        (is_set),
    .blk           (blk),
    .if_flag       (if_flag),
    .irq_clr_bit   (irq_clr_bit),
    .irq_wait_bit  (irq_wait_bit),
    .mov_op        (mov_op),
    .mov_srcsel    (mov_srcsel),
    .wait_src      (wait_src),
    .wait_pol      (wait_pol),
    .delay         (delay),
    .ss_valid      (ss_valid),
    .ss_bits       (ss_bits),
    .ss_value      (ss_value),
    .irq_idx       (irq_idx),
    .irq_bit       (irq_bit)
  );

  // Side-set data and mask, mapped onto the GPIOs from SIDESET_BASE.
  logic [DATA_WIDTH-1:0] ss_mask, ss_data;

  assign ss_mask = rotl(lowmask(CW'(ss_bits)), sideset_base);
  assign ss_data = rotl(DATA_WIDTH'(ss_value), sideset_base) & ss_mask;

  // ---------------------------------------------------------------------------
  // USB receive checker
  // ---------------------------------------------------------------------------

  logic [DATA_WIDTH-1:0] in_pins;  // GPIOs rotated so IN_BASE is bit 0
  logic       usb_crc_good;
  logic [3:0] usb_sample_cnt;
  logic [DATA_WIDTH-1:0] usb_status;

  usb_rx_check u_usb_rx_check (
    .clk        (clk),
    .rst        (rst | restart),
    .clear      (done && is_mov && mov_srcsel == 3'd4),
    .sample     (done && is_in && arg1 == 3'd0 && io_count == CW'(1)),
    .dp         (in_pins[0]),
    .dm         (in_pins[1]),
    .crc_good   (usb_crc_good),
    .sample_cnt (usb_sample_cnt)
  );

  always_comb begin
    usb_status = '0;
    usb_status[3:0] = usb_sample_cnt;
    usb_status[DATA_WIDTH-1] = usb_crc_good;
  end

  // ---------------------------------------------------------------------------
  // Operands
  // ---------------------------------------------------------------------------

  logic [DATA_WIDTH-1:0] status;
  logic [DATA_WIDTH-1:0] in_src, mov_src, mov_val;

  assign in_pins = rotr(gpio_in, in_base);
  assign status  = (4'(status_sel ? rx_level : tx_level) < status_n) ? '1 : '0;

  always_comb begin
    case (arg1)                  // IN source
      3'd0:    in_src = in_pins;
      3'd1:    in_src = x;
      3'd2:    in_src = y;
      3'd4:    in_src = usb_status;
      3'd6:    in_src = isr_q;
      3'd7:    in_src = osr_q;
      default: in_src = '0;      // NULL, reserved
    endcase

    case (mov_srcsel)
      3'd0:    mov_src = in_pins;
      3'd1:    mov_src = x;
      3'd2:    mov_src = y;
      3'd4:    mov_src = {DATA_WIDTH{usb_crc_good}};
      3'd5:    mov_src = status;
      3'd6:    mov_src = isr_q;
      3'd7:    mov_src = osr_q;
      default: mov_src = '0;     // NULL, reserved
    endcase

    case (mov_op)
      2'd1:    mov_val = ~mov_src;
      2'd2:    mov_val = bitrev(mov_src);
      default: mov_val = mov_src;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Conditions and stalls
  // ---------------------------------------------------------------------------

  // The regfile writes X/Y at the rising edge that ends the instruction, so
  // JMP X--/Y-- still tests the value from before the decrement.
  logic jmp_cond;
  always_comb begin
    case (arg1)
      3'd0:    jmp_cond = 1'b1;                     // always
      3'd1:    jmp_cond = (x == '0);                // !X
      3'd2:    jmp_cond = (x != '0);                // X--
      3'd3:    jmp_cond = (y == '0);                // !Y
      3'd4:    jmp_cond = (y != '0);                // Y--
      3'd5:    jmp_cond = (x != y);                 // X!=Y
      3'd6:    jmp_cond = gpio_in[jmp_pin];         // PIN
      default: jmp_cond = (osr_cnt < pull_thresh);  // !OSRE
    endcase
  end

  logic wait_bit;
  always_comb begin
    case (wait_src)
      2'd0:    wait_bit = gpio_in[arg2[DW_BITS-1:0]];
      2'd1:    wait_bit = in_pins[arg2[DW_BITS-1:0]];
      2'd2:    wait_bit = irq_flags[irq_idx];
      default: wait_bit = wait_pol;                 // reserved: never waits
    endcase
  end

  // Pins read by this cycle's instruction (stalled WAITs keep reading).
  always_comb begin
    pins_re = '0;
    if (active) begin
      if (is_in && arg1 == 3'd0)                    // IN PINS, n
        pins_re = rotl(lowmask(io_count), in_base);
      else if (is_wait && wait_src == 2'd0)         // WAIT GPIO idx
        pins_re = ONE << arg2[DW_BITS-1:0];
      else if (is_wait && wait_src == 2'd1)         // WAIT PIN idx
        pins_re = rotl(ONE << arg2[DW_BITS-1:0], in_base);
      else if (is_jmp && arg1 == 3'd6)              // JMP PIN
        pins_re = ONE << jmp_pin;
    end
  end

  logic in_push;      // IN reaches the autopush threshold
  logic out_empty;    // OUT with autopull finds the OSR already empty
  logic out_refill;   // OUT with autopull empties the OSR and refills it
  logic push_skip;    // PUSH IFFULL below threshold: no-op
  logic pull_skip;    // PULL IFEMPTY (or autopull) with data left: no-op

  assign in_push    = autopush && (isr_shift_cnt >= push_thresh);
  assign out_empty  = autopull && (osr_cnt >= pull_thresh);
  assign out_refill = autopull && (osr_shift_cnt >= pull_thresh) && !tx_empty;
  assign push_skip  = if_flag && (isr_cnt < push_thresh);
  assign pull_skip  = (if_flag || autopull) && (osr_cnt < pull_thresh);

  always_comb begin
    case (1'b1)
      is_wait: stall = (wait_bit != wait_pol);
      is_in:   stall = in_push && rx_full;
      is_out:  stall = out_empty;
      is_push: stall = !push_skip && blk && rx_full;
      is_pull: stall = !pull_skip && blk && tx_empty;
      is_irq:  stall = !irq_clr_bit && irq_wait_bit && (!irq_waiting || irq_flags[irq_idx]);
      default: stall = 1'b0;     // JMP, MOV, SET never stall
    endcase
  end

  // ---------------------------------------------------------------------------
  // Datapath control
  // ---------------------------------------------------------------------------

  // ISR
  assign isr_shift    = done && is_in && !in_push;
  assign isr_clear    = done && ((is_in && in_push) || (is_push && !push_skip));
  assign isr_load     = done && ((is_mov && arg1 == MOV_ISR) || (is_out && arg1 == OUT_ISR));
  assign isr_load_cnt = is_out ? io_count : '0;
  assign isr_din      = is_in  ? in_src :
                        is_mov ? mov_val : out_data;

  assign rx_push = done && ((is_in && in_push) || (is_push && !push_skip && !rx_full));
  assign rx_data = is_in ? isr_shift_q : isr_q;

  // OSR. Autopull refills on a stalled OUT, together with the OUT that
  // empties the OSR, or on any other enabled cycle (background refill).
  logic osr_busy, pull_fifo, pull_x, mov_osr, bg_refill;

  assign osr_busy  = active && (is_out || is_pull || (is_mov && arg1 == MOV_OSR));
  assign pull_fifo = done && is_pull && !pull_skip && !tx_empty;
  assign pull_x    = done && is_pull && !pull_skip &&  tx_empty;   // noblock: OSR = X
  assign mov_osr   = done && is_mov && arg1 == MOV_OSR;
  assign bg_refill = ce && !osr_busy && out_empty && !tx_empty;

  assign tx_pop    = (active && is_out && out_empty && !tx_empty)
                   || (done && is_out && out_refill)
                   || pull_fifo
                   || bg_refill;
  assign osr_shift = done && is_out;
  assign osr_load  = tx_pop || pull_x || mov_osr;
  assign osr_din   = mov_osr ? mov_val :
                     pull_x  ? x       : tx_data;

  // Scratch registers
  always_comb begin
    xy_we    = 1'b0;
    xy_addr  = 2'd0;
    xy_wdata = '0;
    if (done) begin
      if (is_jmp && arg1 == 3'd2) begin                        // X--
        xy_we = 1'b1;  xy_addr = 2'd1;  xy_wdata = x - ONE;
      end else if (is_jmp && arg1 == 3'd4) begin               // Y--
        xy_we = 1'b1;  xy_addr = 2'd2;  xy_wdata = y - ONE;
      end else if ((is_out || is_mov || is_set) && (arg1 == 3'd1 || arg1 == 3'd2)) begin
        xy_we    = 1'b1;
        xy_addr  = (arg1 == 3'd1) ? 2'd1 : 2'd2;
        xy_wdata = is_out ? out_data :
                   is_mov ? mov_val  : DATA_WIDTH'(arg2);
      end
    end
  end

  // Pins. OUT and MOV use the OUT mapping, SET the SET mapping. Side-set
  // happens on every active cycle, stalled or not, and wins on overlap.
  // os_pins: output enable signal asserted when instr is a MOV, OUT, or SET
  // os_dirs: pin direction enable
  // os_data: re-maps the bits to the gpio base
  logic        os_pins, os_dirs;
  logic [DATA_WIDTH-1:0] os_raw, os_mask, os_data;
  logic [DATA_WIDTH-1:0] side_pins_m, side_dirs_m, os_pins_m, os_dirs_m;

  assign os_pins = done && ((is_out && arg1 == OUT_PINS) || (is_mov && arg1 == MOV_PINS) ||
                            (is_set && arg1 == SET_PINS));
  assign os_dirs = done && ((is_out && arg1 == OUT_PINDIRS) || (is_set && arg1 == SET_PINDIRS));
  assign os_raw  = is_set ? DATA_WIDTH'(arg2) :
                   is_out ? out_data : mov_val;
  assign os_mask = rotl(lowmask(is_set ? CW'(set_count) : out_count),
                        is_set ? set_base : out_base);
  assign os_data = rotl(os_raw, is_set ? set_base : out_base) & os_mask;

  assign side_pins_m = (active && ss_valid && !side_pindir) ? ss_mask : '0;
  assign side_dirs_m = (active && ss_valid &&  side_pindir) ? ss_mask : '0;
  assign os_pins_m   = os_pins ? os_mask : '0;
  assign os_dirs_m   = os_dirs ? os_mask : '0;

  assign pins_we    = os_pins_m | side_pins_m;
  assign pins_wdata = (os_data & os_pins_m & ~side_pins_m) | (ss_data & side_pins_m);
  assign dirs_we    = os_dirs_m | side_dirs_m;
  assign dirs_wdata = (os_data & os_dirs_m & ~side_dirs_m) | (ss_data & side_dirs_m);

  // IRQ flags. IRQ (set) raises its flag on the first cycle only; IRQ WAIT
  // then stalls until the flag clears. WAIT 1 IRQ clears the flag it saw.
  assign irq_set = (active && is_irq && !irq_clr_bit && !irq_waiting) ? irq_bit : 8'd0;
  assign irq_clr = (done && ((is_irq && irq_clr_bit) ||
                             (is_wait && wait_src == 2'd2 && wait_pol))) ? irq_bit : 8'd0;

  // ---------------------------------------------------------------------------
  // Program counter control
  // ---------------------------------------------------------------------------

  logic       jump;
  logic [4:0] jump_addr;

  assign jump = done && ((is_jmp && jmp_cond) || (is_out && arg1 == OUT_PC) ||
                         (is_mov && arg1 == MOV_PC));
  assign jump_addr = is_jmp ? arg2 :
                     is_out ? out_data[4:0] : mov_val[4:0];
  // Boot steps through 32-39, then branches to 0. After that, only a
  // completed instruction moves the PC on. Wrap applies when that
  // instruction is at WRAP_TOP and does not jump. Run-time targets are
  // 5 bits, so the PC stays in 0-31: the PC's own increment is used except
  // at 31, which branches to 0 instead of stepping into the config words.
  always_comb begin
    if (booting) begin
      branch_en   = (pc == CFG_LAST);
      branch_addr = (pc == CFG_LAST) ? 6'd0 : pc + 6'd1;
    end else if (gpio_fault) begin
      // Abort the program: wins over jumps, wrap, stalls and delay.
      branch_en   = 1'b1;
      branch_addr = {1'b0, fault_vec};
    end else if (jump) begin
      branch_en   = 1'b1;
      branch_addr = {1'b0, jump_addr};
    end else if (done && pc[4:0] == wrap_top) begin
      branch_en   = 1'b1;
      branch_addr = {1'b0, wrap_bottom};
    end else if (done) begin
      branch_en   = (pc[4:0] == 5'd31);
      branch_addr = {1'b0, pc[4:0] + 5'd1};
    end else begin
      branch_en   = 1'b1;        // hold
      branch_addr = pc;
    end
  end

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------

  always_ff @(posedge clk) begin
    // A GPIO fault abandons the instruction: no delay, no pending IRQ WAIT.
    if (rst || restart || gpio_fault) begin
      delay_cnt    <= '0;
      irq_waiting  <= 1'b0;
    end else begin
      // Delay starts after the instruction completes.
      if (done)
        delay_cnt <= delay;
      else if (ce && delay_cnt != 5'd0)
        delay_cnt <= delay_cnt - 5'd1;

      if (active && is_irq && !irq_clr_bit && irq_wait_bit)
        irq_waiting <= stall;
     end
    end
endmodule

`default_nettype wire
