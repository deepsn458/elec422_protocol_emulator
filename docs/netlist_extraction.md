# How the transistor netlist is extracted from the GDS

This explains how the IRSIM tests get a transistor netlist from the final
layout, what each step changes, and why the result can be trusted. For how to
run the tests, see [irsim.md](irsim.md).

```
final GDS ──Magic──► top.sim ──clean_sim.py──► chip.sim + flops.tcl ──IRSIM + chip.tcl──► tests
            extract.tcl                         (SRAM removed)           (SRAM model, power-up)
```

Every step is a standard tool or a short script that does the same thing on
every run. Nothing in the flow uses AI or guesses: the same GDS always gives
the same netlist.

| Step | Tool | Input | Output | Runs in |
|---|---|---|---|---|
| 1. Extract | Magic, with `test/irsim/extract.tcl` | `runs/wokwi/final/gds/tt_um_deepsn458_pio_spi_top.gds` | `runs/irsim/top.sim` | LibreLane image |
| 2. Clean up | `test/irsim/clean_sim.py` | `top.sim` | `runs/irsim/chip.sim`, `runs/irsim/flops.tcl` | your machine (Python 3.8+) |
| 3. Simulate | IRSIM, with `test/irsim/chip.tcl` | `chip.sim`, `flops.tcl` | pass/fail per check | IRSIM image |

`test/irsim/run.sh` runs all three, redoing a step only when its inputs changed.

## Step 1: Magic extracts the transistors

Magic is the layout tool LibreLane uses for LVS, so this is the same extractor
that sign-off trusts. It works from the shapes in the GDS alone:

- **Transistors:** wherever polysilicon crosses diffusion, Magic records a
  transistor: n or p, its gate, source and drain, and its width and length.
- **Wires:** it follows metal shapes and the vias between layers to work out
  which transistor terminals are connected, and names each net.
- **Names:** a net gets the name of a label in the layout if it has one. The
  chip's pins (`ui_in[0]`, `uo_out[3]`, `VPWR` …) and the SRAM's pins are
  labeled. Other nets get a name from a cell pin (`sg13cmos5l_buf_1_94/A`) or
  from their position (`a_120_44#`).

The settings in `extract.tcl`, and why:

| Setting | Why |
|---|---|
| `source .../read_sram_gds.tcl` | The PDK's setup for reading the SRAM's layers correctly |
| `gds flatglob {RM_IHPSG13_1P_[A-Z]*}` and `RSC_IHPSG13_*` | Flattens the SRAM's sub-cells. Without this, the extracted netlist loses the SRAM's word lines. |
| The SRAM's top cell (`RM_IHPSG13_1P_64x16_c2`) is **not** flattened | Its pins keep their names, e.g. `RM_IHPSG13_1P_64x16_c2_0/A_DOUT<3>`, so step 2 can find and remove the SRAM |
| `extract style ngspice(lvs)` | The default style writes SPICE subcircuits, which leaves the `.sim` file empty |
| `ext2sim labels on` | Keeps the label names in the output |

`top.sim` is a text file with one line per item:

| Line | Meaning | Example |
|---|---|---|
| `n` / `p` | A transistor: gate, source, drain, length, width (in 5 nm units), position | `n sg13cmos5l_inv_1_4/A VGND sg13cmos5l_inv_1_4/Y 26 148 63394 40186 ...` |
| `=` | Two names for the same net | `= sg13cmos5l_buf_1_94/A RM_IHPSG13_1P_64x16_c2_0/A_DOUT<0>` |
| `r` | A resistor. All 3,185 are marker resistors inside the SRAM, which are really wires. | |
| `x` | An antenna diode (96) | |

The current GDS gives about 312,000 transistors. Most are filler and decap
cells.

## Step 2: clean_sim.py makes it usable in IRSIM

The script reads `top.sim` and writes `chip.sim`. Each change is mechanical:

| Change | Why |
|---|---|
| Renames `VPWR`/`VGND` to `Vdd`/`Gnd` | IRSIM's names for the supplies |
| Renames `ui_in[0]` to `ui_in_0`, and the SRAM pins to `sram_dout_0`, `sram_addr_0`, `sram_wen` … | Tcl reads `[0]` as a command. The short SRAM names are what the test scripts use. |
| Joins every pair of names on an `=` or `r` line into one net | They are the same wire |
| Ties the outputs of `tiehi` (constant 1) cells to `Vdd` | A `tiehi` cell makes its 1 with a feedback loop that settles at power-up in silicon, but stays unknown (X) in IRSIM |
| Drops transistors whose terminals are all supplies | Filler, decap and dummy devices. About 253,000. |
| **Removes the SRAM:** every transistor touching a net inside the SRAM (about 12,400, including all 1,024 bit cells) | IRSIM can't simulate the SRAM. See below. |
| Halves every size and writes `units: 1` | IRSIM needs whole units of 0.01 µm and truncates Magic's 5 nm units to 0 |
| Writes `flops.tcl`: the D input net of each of the 451 flip-flops | For the power-up step in the tests |

After the changes it checks the wiring, and stops with `FAILED` if any check
fails:

- `Vdd` and `Gnd` aren't shorted together.
- Every Tiny Tapeout pin and every SRAM pin is present.
- Every transistor gate is driven by something, except the chip's inputs and
  the SRAM outputs (the test drives those).
- Nothing inside the netlist still drives an SRAM output.
- No SRAM net is left, and exactly 64 × 16 bit cells were removed, none left.

A good run prints:

```
312443 transistors read, 47018 kept, 12389 removed with the SRAM (1024 bit cells)
netlist OK
```

### Why the SRAM is removed

IRSIM models each transistor as a switch, and each node as 0, 1 or unknown (X).
The SRAM depends on things a switch model can't represent: sense amplifiers
that read a small voltage difference, a self-timed access pulse, and a
pass-transistor XOR gate that IRSIM briefly turns into X. Tested on its own,
with both the layout extraction and IHP's own transistor netlist, the SRAM
writes correctly but always reads back X in IRSIM. That is a limit of the
simulator, not of the SRAM or this design.

So the logic around the SRAM (about 47,000 transistors) is simulated as
transistors, and the SRAM is replaced by a model in the test script. The SRAM
itself is covered elsewhere:

- IHP designed and characterized the macro.
- LVS shows the layout matches the netlist, so the SRAM is connected correctly.
- The RTL and gate-level simulations use IHP's model of it.
- Static timing analysis uses its timing data.

## Step 3: what the test scripts add

`chip.tcl`, which every test loads, adds two things the netlist alone can't
provide:

**The SRAM model.** At each rising clock edge it reads `sram_wen`, `sram_ren`,
the address and the data-in nets from the transistors, and drives the
`sram_dout` nets. It follows IHP's behavioral model
(`RM_IHPSG13_1P_core_behavioral.v`):

| Inputs at the rising edge | Result |
|---|---|
| WEN = 1 | `mem[addr] = din`. If REN = 1 too, `dout = din`. |
| REN = 1, WEN = 0 | `dout = mem[addr]` |
| neither | `dout` unchanged |

The outputs start unknown (X), as in the real SRAM. If an enable or a write
address is X, the model reports it and makes `dout` X. After the program is
loaded over SPI, the test checks that the model's memory holds all 40 words.
That checks the transistor-level load path that writes the SRAM.

**Power-up values for the flip-flops.** In silicon every flip-flop powers up as
0 or 1. In IRSIM it powers up as X, and some flip-flops are never reset, such
as the FIFO memories (`fifo.sv` has no reset on `mem`). IRSIM is also more
pessimistic than silicon: an X can leak through logic that should hide it. So
before reset, `init_flops` forces each flip-flop's D input to a random 0 or 1,
clocks once, and releases it. Then the normal reset runs. The seed is fixed
(`flop_seed`, default 1) so runs repeat exactly. Set it before `source
chip.tcl` to try other power-up states.

The clock runs at 40 ns per cycle. The transistor parameters in
`sg13cmos5l.prm` are rough estimates, because the PDK has no IRSIM parameter
file, so **these tests don't check timing**. Timing sign-off is LibreLane's
static timing analysis.

## Why the results can be trusted

- **Same tools as sign-off.** Magic extracts the netlist here, and Magic plus
  netgen extract and compare the same GDS for LVS during hardening.
- **Mechanical changes only.** Apart from removing the SRAM, `clean_sim.py`
  only renames nets, joins nets Magic reports as connected, ties `tiehi`
  outputs to `Vdd` and drops devices connected only to supplies. Its checks
  stop the flow if the result looks wrong.
- **The tests can fail.** With 10 flip-flops stuck at 1 after loading, the
  loopback test failed 4 of its 6 replies.
- **The power-up state doesn't matter.** The tests pass with another
  `flop_seed`, as they should, since reset must set every flip-flop that
  matters.

What it doesn't show:

- **Timing:** see above.
- **The SRAM's own transistors:** they're replaced by the model.
- **Analog effects:** IRSIM has no voltages, leakage or charge sharing beyond
  its switch model. That would need an analog simulator such as ngspice.

## Files

| File | Kept in git | What it is |
|---|---|---|
| `test/irsim/extract.tcl` | yes | Magic script for step 1 |
| `test/irsim/clean_sim.py` | yes | Step 2 |
| `test/irsim/chip.tcl` | yes | Shared test helpers: clock, SRAM model, power-up, SPI host, program load |
| `test/irsim/sg13cmos5l.prm` | yes | IRSIM transistor parameters (rough) |
| `test/irsim/Dockerfile` | yes | IRSIM image |
| `runs/irsim/top.sim` | no | Magic's netlist |
| `runs/irsim/chip.sim` | no | Netlist for IRSIM |
| `runs/irsim/flops.tcl` | no | Flip-flop D nets, for `init_flops` |
| `runs/irsim/extract.log` | no | Magic's log |
