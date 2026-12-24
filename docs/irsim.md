# Testing the GDS with IRSIM in Docker

These tests simulate the transistors extracted from the final GDS in IRSIM, a
switch-level simulator. They load PIO programs over SPI, as a host would, and
check the chip's pins. How the netlist is made is explained in
[netlist_extraction.md](netlist_extraction.md).

**Status (2026-12-23): all 4 tests pass** (268 checks) on the GDS hardened at a
30 ns clock period.

**What a pass shows:** the logic in the GDS (about 47,000 transistors) behaves
like the design. **What it can't show:** timing, because the transistor values
are rough estimates; and the SRAM's own transistors, which IRSIM can't simulate
and the tests replace with a model. Timing sign-off stays with LibreLane's
static timing analysis, and the SRAM is covered by IHP and LVS.

## Quick start

Run this from the repository root, in a terminal on your own machine, with
Docker running. Don't use the dev container: it has no `docker`.

```bash
test/irsim/run.sh
```

It takes about 10 minutes the first time and about 9 after that. It redoes
only what's out of date:

1. builds the `elec422-irsim` image, if it's missing
2. extracts `runs/irsim/top.sim` with Magic, if the GDS or `extract.tcl` changed
3. runs `clean_sim.py`, if `top.sim` or `clean_sim.py` changed
4. runs the tests in parallel

The summary is printed and saved to `runs/irsim/results.log`:

```
IRSIM chip tests, 2026-12-23 18:56, GDS from 2026-12-23 16:55
  PASS  pio_spi_top    19 checks
  PASS  spi            76 checks
  PASS  uart           84 checks
  PASS  i2c            89 checks
4 tests, 0 failed
```

The script exits 1 if any test fails. Each test's full output is in
`runs/irsim/<test>.log`. To run some tests only, name them:

```bash
test/irsim/run.sh spi uart
```

The GDS must come from the current design. If the RTL or `src/config.json`
changed since the last harden, run `task docker:harden` first (about 30
minutes).

## The tests

All four reset the chip, give every flip-flop a random power-up value, load
the program over SPI (mode 0) and check that the SRAM received all 40 words.
They check pins only.

| Test | Program | Ported from | What it checks | Time |
|---|---|---|---|---|
| `pio_spi_top` | `test_autopull_autopush_loopback`, `test_set_and_wrap` | `test/integration/tb_pio_spi_top.sv` | Each SPI frame returns the previous word. GPIO 4 becomes the only uio output and toggles every cycle. | 1 min |
| `spi` | `test/top/programs/spi.hex` | `test/top/tb_spi.sv` | SPI controller on GPIO 4-7 with a peripheral model: idle bus, full duplex at divisors 4 and 2, loopback at 4 and 1 with 4 bytes in flight, RX FIFO full. Checks every byte and the SCK/CS timing in clocks. | 3 min |
| `uart` | `test/top/programs/uart.hex` | `test/top/tb_uart.sv` | UART TX on GPIO 6 and RX on GPIO 2: exact bit timing and gaps, RX at 12 start offsets, full duplex, loopback at divisors 3 and 2.5, framing error, RX FIFO full | 4 min |
| `i2c` | `test/top/programs/i2c.hex` | `test/top/tb_i2c.sv` | I2C controller on GPIO 4-5 with a target model at 0x50: writes, reads with repeated START, divisor 2.5, address NAK, clock stretching. Checks the bus log, open-drain use and the SCL period. | 3 min |

They cover less than the SystemVerilog versions: SPI mode 0 only (the Tiny
Tapeout wrapper ties CPOL and CPHA to 0), no internal probes such as the PC or
FIFO levels, fewer divisors, and some tests left out. Each `.tcl` file lists
its differences at the top.

## Files

| File in `test/irsim/` | What it does |
|---|---|
| `run.sh` | Runs the whole flow |
| `Dockerfile` | Builds the IRSIM image |
| `extract.tcl` | Tells Magic how to extract the transistors |
| `clean_sim.py` | Makes Magic's netlist usable in IRSIM, removes the SRAM and checks the wiring |
| `sg13cmos5l.prm` | Transistor parameters (rough estimates) |
| `chip.tcl` | Shared helpers: clock, SRAM model, power-up, SPI host, program load, checks |
| `pio_spi_top.tcl`, `spi.tcl`, `uart.tcl`, `i2c.tcl` | The tests |
| `inv.sim`, `inv.tcl` | One-inverter check of the IRSIM setup |

Work files go in `runs/irsim/`, which git ignores.

## Writing your own test

1. Create `test/irsim/<name>.tcl`. Start it with `source chip.tcl` and end it
   with `finish`.
2. Load a program with `load_program <file>.hex`, optionally with a clock
   divisor: `load_program my.hex 0x0300` (16.8 fixed point, so 0x0300 is 3).
   Put the `.hex` file in `runs/irsim/`, or add a copy line to `run.sh`.
3. Drive the pins and check them with the helpers below.
4. Run `test/irsim/run.sh <name>`.

| Helper | What it does |
|---|---|
| `cycles n` | Run `n` clock cycles of 40 ns |
| `spi_word 0x1234` | Send a 16-bit SPI frame; returns the reply as a number, or `X` |
| `bit node`, `bus prefix n` | Read a node (0, 1 or X), or `n` nodes as a number, e.g. `bus uio_oe 8` |
| `drive node v` | Drive an input: 0, 1 or X |
| `check "name" got want` | Print `ok` or `FAIL`, and count failures |
| `lappend hooks myproc` | Run `myproc` once per cycle, late in the high phase. Use it for device models and bus monitors; see `spi.tcl`. |

Pins: `ui_in_0` MOSI, `ui_in_1` SCLK, `ui_in_2` CS_N, `ui_in_3`-`6` GPIO 0-3,
`ui_in_7` clear fault; `uo_out_0` MISO, `uo_out_2` loaded, `uo_out_3` fault,
`uo_out_4`-`7` GPIO 12-15; `uio_*_0`-`7` GPIO 4-11. Change inputs between
`cycles` calls or in a hook, not while the clock is high.

## Running the steps by hand

`run.sh` does all of this. Use these when you want to look at one step.

Extract (from the repository root):

```bash
mkdir -p runs/irsim
```

```bash
docker run --rm --platform linux/amd64 --user "$(id -u):$(id -g)" -e HOME=/tmp -e PDK_ROOT=/pdk -e PDK=ihp-sg13cmos5l -v elec422-protocol-emulator-pdk-cmos5l:/pdk:ro -v "$PWD":/workspace -w /workspace/runs/irsim ghcr.io/librelane/librelane:3.1.0.dev3 magic -dnull -noconsole -rcfile /pdk/ihp-sg13cmos5l/libs.tech/magic/ihp-sg13cmos5l.magicrc /workspace/test/irsim/extract.tcl < /dev/null > runs/irsim/extract.log 2>&1
```

Clean up. The last line must be `netlist OK`:

```bash
python3 test/irsim/clean_sim.py runs/irsim/top.sim runs/irsim/chip.sim
```

Check IRSIM on one inverter. It must print `INVERTER TEST PASSED`; the
`Unexpected first line` message is harmless:

```bash
echo 'if {[catch {source inv.tcl} e]} {puts "SCRIPT ERROR: $e"}; exit' | docker run --rm -i --init --platform linux/amd64 -v "$PWD/test/irsim":/w:ro -w /w elec422-irsim xvfb-run -a irsimexec -- ./sg13cmos5l.prm inv.sim
```

Run one test by hand after `run.sh` has copied the files, e.g. `spi`:

```bash
echo 'if {[catch {source spi.tcl} e]} {puts "SCRIPT ERROR: $e"}; exit' | docker run --rm -i --init --platform linux/amd64 -v "$PWD/runs/irsim":/w -w /w elec422-irsim xvfb-run -a irsimexec -- ./sg13cmos5l.prm chip.sim
```

## If it fails

| What you see | Likely cause | What to do |
|---|---|---|
| A command never finishes | `--init` is missing from `docker run`, so `xvfb-run` waits forever | Find the container with `docker ps`, stop it with `docker stop <id>`, and add `--init` |
| `Killed` in a test log, and `stopped early` in the summary | Docker ran out of memory | Run fewer tests at once, e.g. `run.sh spi`, or give Docker more memory |
| `clean_sim.py` prints `FAILED: ... pins missing: [sram_...]` | `top.sim` came from the old `extract.tcl`, which flattened the SRAM | Delete `runs/irsim/top.sim` and run again |
| `clean_sim.py` prints another `FAILED` | The layout or extraction changed in a way the script doesn't expect | Read the message; it names the nets |
| `SRAM words that differ from the image` isn't 0 | The SPI load path into the SRAM is wrong | Look at the `SRAM word` lines above it in the log |
| `SRAM  cycle ...: an enable is unknown` after loading | X is reaching the SRAM controls | Run `printx` in IRSIM to list unknown nodes |
| Replies are `X` | X is spreading from somewhere | Try another `flop_seed`; if every seed gives X, look for a missing reset |
| `SCRIPT ERROR` | A mistake in a Tcl script, or a missing file | Read the message |
