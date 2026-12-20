# Testing the GDS with IRSIM in Docker

This guide extracts the transistors from the final GDS and simulates them in
IRSIM, a switch-level simulator. The test resets the chip, loads a program over
SPI and checks that data words echo back.

```
final GDS --Magic--> top.sim --clean_sim.py--> chip.sim --IRSIM + test.tcl--> PASSED / FAILED
```

**Status (2026-12-19): the chip test doesn't pass yet.** Reset and loading all
40 words over SPI work. The three echo replies and the final fault check come
back unknown (`X`) once the program starts running from the SRAM. The cause
hasn't been traced; see [If it fails](#if-it-fails). The same test passes on the
RTL in Icarus.

**What a pass would show:** the transistors and wires in the GDS behave like the
design. **What it can't show:** speed. The PDK has no IRSIM parameter file, so
the transistor values are rough estimates. Timing sign-off stays with
LibreLane's static timing analysis.

## Before you start

- Run every command in a terminal on your own machine, from the repository root,
  with Docker running. Don't use the dev container: it has no `docker` or `task`.
- The scripts are already in `test/irsim/`. Work files go in `runs/irsim/`,
  which git ignores.

| File in `test/irsim/` | What it does |
|---|---|
| `Dockerfile` | Builds the IRSIM image |
| `extract.tcl` | Tells Magic how to extract the transistors |
| `clean_sim.py` | Makes Magic's netlist usable in IRSIM and checks its wiring |
| `sg13cmos5l.prm` | Transistor parameters |
| `inv.sim`, `inv.tcl` | One-inverter test of the IRSIM setup |
| `test.tcl` | Chip test: SPI loopback |

You don't need every step each time:

| What changed | Start from |
|---|---|
| First time | Step 1 |
| RTL or hardening settings | Step 1, skipping steps 2 and 5 |
| `extract.tcl` | Step 3, skipping step 5 |
| `clean_sim.py` | Step 4, skipping step 5 |
| `sg13cmos5l.prm` | Step 5 |
| PIO program | Step 6 |
| `test.tcl` only | Step 7 |

## Step 1: Get an up-to-date GDS

The GDS must come from the current design. Check which clock period the last
local run used:

```bash
grep '"CLOCK_PERIOD"' src/config.json runs/wokwi/resolved.json
```

If the two values differ, or the RTL has changed since that run, harden again
(about 30 minutes):

```bash
task docker:harden
```

## Step 2: Build the IRSIM image (once)

This downloads Ubuntu packages, including `irsim` 9.7.104-1 and `xvfb`, a virtual
display. IRSIM opens a window even in batch mode, so it needs one.

```bash
docker build --platform linux/amd64 -t elec422-irsim test/irsim
```

## Step 3: Extract the transistors with Magic

Create the work folder:

```bash
mkdir -p runs/irsim
```

Run Magic (about a minute):

```bash
docker run --rm --platform linux/amd64 --user "$(id -u):$(id -g)" -e HOME=/tmp -e PDK_ROOT=/pdk -e PDK=ihp-sg13cmos5l -v elec422-protocol-emulator-pdk-cmos5l:/pdk:ro -v "$PWD":/workspace -w /workspace/runs/irsim ghcr.io/librelane/librelane:3.1.0.dev3 magic -dnull -noconsole -rcfile /pdk/ihp-sg13cmos5l/libs.tech/magic/ihp-sg13cmos5l.magicrc /workspace/test/irsim/extract.tcl < /dev/null > runs/irsim/extract.log 2>&1
```

Check the log. This must print `EXTRACT_DONE` and no `subscripts` or
`no such node` lines:

```bash
grep -E "EXTRACT_DONE|subscripts|no such node" runs/irsim/extract.log
```

## Step 4: Clean up the netlist

The last line must be `netlist OK`:

```bash
python3 test/irsim/clean_sim.py runs/irsim/top.sim runs/irsim/chip.sim
```

Run this again whenever `top.sim` or `clean_sim.py` changes, or IRSIM will use
the old netlist. The script:

- renames the supplies to `Vdd` and `Gnd`, which IRSIM expects
- renames pins such as `ui_in[0]` to `ui_in_0`, because Tcl reads `[0]` as a
  command
- drops about 250,000 filler transistors, leaving about 59,000
- joins SRAM wires that marker resistors split into pieces
- connects the outputs of the `tiehi` (constant 1) cells to `Vdd`, because IRSIM
  can't work them out
- converts sizes from 5 nm to 10 nm units, because IRSIM truncates anything
  smaller to 0

## Step 5: Check IRSIM on one inverter

This shows that IRSIM starts and accepts the parameter file. It takes a few
seconds:

```bash
echo 'if {[catch {source inv.tcl} e]} {puts "SCRIPT ERROR: $e"}; exit' | docker run --rm -i --init --platform linux/amd64 -v "$PWD/test/irsim":/w:ro -w /w elec422-irsim xvfb-run -a irsimexec -- ./sg13cmos5l.prm inv.sim
```

Don't go on until it prints `INVERTER TEST PASSED`. The `Unexpected first line`
message is harmless.

## Step 6: Make the program image

The chip test uses the loopback program, which sends every word back to the host:

```bash
python3 src/assembler/pio_assembler.py test/integration/pio_programs/test_autopull_autopush_loopback.pio -o runs/irsim/program.hex
```

## Step 7: Run the chip test

Copy the test and the parameters next to the netlist:

```bash
cp test/irsim/test.tcl test/irsim/sg13cmos5l.prm runs/irsim/
```

Run it (about 20 seconds):

```bash
echo 'if {[catch {source test.tcl} e]} {puts "SCRIPT ERROR: $e"}; exit' | docker run --rm -i --init --platform linux/amd64 -v "$PWD/runs/irsim":/w -w /w elec422-irsim xvfb-run -a irsimexec -- ./sg13cmos5l.prm chip.sim 2>&1 | tee runs/irsim/irsim.log
```

Show the results without the time messages:

```bash
grep -E "^(ok|FAIL|IRSIM TEST|SCRIPT ERROR)" runs/irsim/irsim.log
```

The chip passes only if the last line is `IRSIM TEST PASSED`. For now, expect
four `FAIL` lines, as described under Status.

## Writing your own test

Only two things are specific to a test: the PIO program and the Tcl script.

1. In step 6, assemble your own `.pio` file instead of the loopback program.
   Keep the output name `runs/irsim/program.hex`.
2. Create `test/irsim/<name>.tcl` by copying `test.tcl`. Keep everything up to
   the `loaded after 40 words` check, which resets the chip and loads the
   program. Replace the echo checks after it with your own.
3. In step 7, use `<name>.tcl` in place of `test.tcl` in both commands.

These are available in the script:

| Command | What it does |
|---|---|
| `h pin`, `l pin` | Drive an input high or low, e.g. `h ui_in_3` |
| `cycles n` | Run `n` clock cycles of 40 ns (25 MHz) |
| `spi_word 0x1234` | Send a 16-bit word and return the 16 reply bits |
| `to_bits 0x1234` | Turn a word into bits, to compare with a reply |
| `query node` | Read a node: 0, 1, or -1 for unknown (`X`) |
| `check "name" got want` | Print `ok` or `FAIL` and count failures |

Change inputs only between `cycles` calls, when the clock is low.

## If it fails

| What you see | Likely cause | What to do |
|---|---|---|
| The command never finishes | `--init` is missing from `docker run`, so `xvfb-run` waits forever | Find the container with `docker ps`, stop it with `docker stop <id>`, and add `--init` |
| `Bad transistor width=0 or length=0`, or `loaded after 39 words` is -1 | `chip.sim` is from an older `clean_sim.py` | Run step 4 again |
| `SCRIPT ERROR` | A mistake in the Tcl script, or a missing file | Read the message, then check the copy command in step 7 |
| `loaded after reset` is -1 | Reset or clock isn't reaching the flip-flops | Check the pin names in `chip.sim`, then run `printx` to list unknown nodes |
| `loaded after 40 words` isn't 1 | The SPI loading logic isn't working. It doesn't use the SRAM. | Run `query` on nodes along the SPI path |
| `loaded` is right but replies are `X` or wrong | Probably the SRAM. **This is the current state.** | See below |

**The SRAM is the main suspect.** It uses sense amplifiers and self-timed pulses,
which depend on voltages and delays that IRSIM's switch model only approximates.
This extraction also leaves out wire capacitance, which the bit lines rely on.
If only the checks after loading fail, the simulation model is a more likely
cause than a chip bug, but this hasn't been confirmed. Two ways forward:

1. Use IRSIM for the logic only, and drive the SRAM's outputs from the test.
2. Check the whole chip with a gate-level simulation that uses IHP's SRAM model.
   LVS already shows that the layout matches that netlist.
