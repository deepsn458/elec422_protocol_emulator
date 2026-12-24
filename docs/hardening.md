# Hardening flow (ihp-sg13cmos5l)

"Hardening" turns the RTL into a manufacturable layout (GDS) for one Tiny Tapeout tile.
LibreLane runs the whole chain: synthesis (Yosys), floorplan, power grid, placement, clock
tree, routing, and sign-off checks (STA, DRC, LVS), then writes the GDS.

The design targets the **IHP SG13CMOS5L** PDK (`ihp-sg13cmos5l`), the process the project is
required to use, on a **6x4 tile** (1289.28 x 710.64 µm). It contains one IHP SRAM hard macro,
`RM_IHPSG13_1P_64x16_c2`, which holds the PIO program memory.

## Running it

```bash
task docker:build      # once, and after changing .devcontainer/Dockerfile
task docker:harden     # or: make harden
task docker:view-gds   # open the final layout in KLayout (WSLg/X11)
task docker:render-gds # write a browser-viewable SVG
task docker:magic-setup # once per XQuartz session: let Docker draw on the X server
task docker:magic      # open Magic with the cmos5l technology
task docker:magic-gds  # open Magic with the final GDS loaded
```

See [magic.md](magic.md) for setting up Magic, including the one-time XQuartz setup on macOS.

Results go to `runs/wokwi/`; the final views are in `runs/wokwi/final/`.
The SVG is `runs/wokwi/viewer/layout.svg`. KLayout opens the GDS with the
CMOS5L technology and layer palette; zoom to the bottom-left corner to see
the SRAM and its Metal4 power stripes. The SVG is useful for a quick whole-tile
view, while KLayout lets you toggle layers and inspect the macro pins.

## What `task docker:harden` does, step by step

| # | Step | Runs in | What happens |
|---|------|---------|--------------|
| 1 | `docker:pdk` | dev image, as root | Installs the PDK into the PDK volume on first use. It checks out IHP-Open-PDK at commit `2bbec75`, the commit Tiny Tapeout pins, and writes `ihp-sg13cmos5l/SOURCES`. Later runs see the marker and skip this step. |
| 2 | `make harden-config` | dev image | Checks that `tt/` matches the pinned tools in the image, saving any stale or modified copy under `runs/tt-backups/` before replacing it. Then runs `tt_tool.py --ihp --create-user-config`, which reads `info.yaml` and writes `src/user_config.json`. It merges that file with `src/config.json` into `src/config_merged.json`. |
| 3 | `rm -rf runs/wokwi` and `mkdir -p runs/wokwi` | dev image | Starts from an empty run folder, the way CI does. LibreLane would otherwise resume an old run and reload its stale configs. `--force-run-dir` needs the folder to exist. Running this in the container also handles Docker Desktop's mounted-directory ownership. |
| 4 | `chown` of the PDK volume | dev image, as root | LibreLane runs as your host user, so that user must own the volume. |
| 5 | LibreLane | `ghcr.io/librelane/librelane:3.1.0.dev3` | Runs `python3 -m librelane --manual-pdk --pdk ihp-sg13cmos5l ... src/config_merged.json` from the repository root. That root is on the Python path, which is how the project plugin (below) gets loaded. |
| 6 | `make harden-warnings` | dev image | `tt_tool.py --ihp --print-warnings`: prints the synthesis and clock warnings. |

The LibreLane version, PDK commit and tools branch all match Tiny Tapeout's
`tt-gds-action@ihp-cmos5l`, so a local run should behave like CI.

## Files and directories

### Build setup

| Path | Role |
|------|------|
| `Taskfile.yml` | Defines the Docker tasks: `docker:build`, `docker:run`, `docker:pdk`, `docker:harden`, the GDS viewers (`docker:render-gds`, `docker:view-gds`) and Magic (`docker:magic-setup`, `docker:magic`, `docker:magic-gds`). Its variables pin the PDK name, the IHP PDK commit (`IHP_PDK_REV`), the LibreLane image and the PDK volume name. |
| `Makefile` (root) | `make harden` calls `task docker:harden`. `harden-config` and `harden-warnings` call `tt_tool.py` with `--ihp`. On the `ihp-sg13cmos5l` tools branch, `--ihp` means cmos5l, and there is no `--pdk` option. |
| `.devcontainer/Dockerfile` | The dev image (`elec422-protocol-emulator:dev`). It contains Icarus, Verilator, Python, tt-support-tools (branch `ihp-sg13cmos5l`, cloned to `/ttsetup/tt-support-tools`) and `librelane==3.1.0.dev3`. It also sets `PDK=ihp-sg13cmos5l`. |
| `.devcontainer/copy_tt_support_tools.sh` | Keeps `./tt` at the exact image revision; backs up an existing different copy under `runs/tt-backups/`. |
| `tt/` (gitignored) | Local copy of the pinned tt-support-tools: `tt_tool.py`, tile DEF templates in `tt/tech/ihp-sg13cmos5l/def/`, and precheck. |
| Docker volume `elec422-protocol-emulator-pdk-cmos5l` | The PDK, a plain IHP-Open-PDK checkout. It is mounted at `/home/vscode/ttsetup/pdk`. LibreLane's PDK downloader (ciel) can't fetch cmos5l, which is why `--manual-pdk` is used. The old `elec422-protocol-emulator-pdk` volume (sg13g2) is no longer used. |

### Design inputs

| Path | Role |
|------|------|
| `info.yaml` | Tiny Tapeout project info: the top module `tt_um_deepsn458_pio_spi_top`, the tile size `6x4`, and the list of source files LibreLane synthesises. |
| `src/project.v` | The Tiny Tapeout wrapper. It maps `ui_in`, `uo_out` and `uio` to the SPI host link, the GPIOs and the status pins, and instantiates `pio_spi_top`. |
| `src/pio_spi_top.sv`, `src/modules/*.sv` | The PIO design. `pio_spi_top.sv` instantiates the SRAM as `u_imem`. After synthesis flattens the design, it is called `u_pio.u_imem`. |
| `src/modules/sram_64x16_bb.sv` | Empty `(* blackbox *)` declaration of `RM_IHPSG13_1P_64x16_c2`. Synthesis keeps the SRAM as a black-box instance, and the floorplan then puts the real macro there. Simulations define `FUNCTIONAL` and use the IHP model instead. |

### Configuration

| Path | Role |
|------|------|
| `src/config.json` | The project's LibreLane config: the Tiny Tapeout defaults plus the SRAM settings. Each change from the template has a `//` comment. See "The SRAM macro" below. |
| `src/user_config.json` (generated, gitignored) | Written by `tt_tool`: design name, Verilog files, die area, tile DEF template, power pin names and top routing layer. |
| `src/config_merged.json` (generated, gitignored) | `config.json` plus `user_config.json`. This is the file LibreLane actually runs with. |
| `src/pdn_cfg.tcl` | LibreLane 3.1.0.dev3's power-grid (PDN) script with its per-macro grid removed. On this tile that grid would be empty and fail with PDN-0233. |

### The SRAM macro: project plugin

| Path | Role |
|------|------|
| `librelane_plugin_pio_sram.py` | LibreLane plugin, loaded automatically because its name starts with `librelane_plugin_` and LibreLane runs from the repo root. It defines `Project.ExtendPowerStripes`, which runs `odb_stripes.py`. It defines `Project.DiodesOnSramPins`, which runs `odb_sram_diodes.py` and then a detailed placement. It also patches LibreLane's netgen step: netgen writes the SRAM's `\VDD!` pin names into invalid JSON, which would otherwise crash LVS. |
| `odb_stripes.py` | Runs right after `OpenROAD.GeneratePDN`. It replaces the tile stripes crossing the SRAM with full-height Metal4 stripes along the SRAM's own `VDD!`/`VDDARRAY!`/`VSS!` columns, then tidies the result so each stripe is one full-height box (required by the Tiny Tapeout pin check). |
| `odb_sram_diodes.py` | Runs before global routing (after `OpenROAD.ResizerTimingPostCTS`). It puts an antenna diode (`sg13cmos5l_antennanp`) on every SRAM input pin, because the SRAM LEF has no antenna data for the normal antenna repair to use. |

`odb_stripes.py`, `odb_sram_diodes.py` and the plugin's parts are adapted from
[kdp1965/ihp-um-janestreet-prism](https://github.com/kdp1965/ihp-um-janestreet-prism)
(Apache-2.0). Its write-up is at
<https://kdp1965.github.io/ihp-um-janestreet-prism/ihp_sram_macro.html>.

### Outputs

| Path | Role |
|------|------|
| `runs/wokwi/` (gitignored) | One numbered folder per LibreLane step, each with its logs and reports, e.g. `06-yosys-synthesis/`, `13-openroad-floorplan/`. It is deleted at the start of every `docker:harden`; rename it first if you want to keep a run. |
| `runs/wokwi/final/` | Final views: `gds/`, `lef/`, the netlist `nl/`, `pnl/`, `spef/`, and `metrics.json`. |
| `runs/wokwi/viewer/layout.svg` | Browser-viewable SVG rendered from the final GDS by `task docker:render-gds`. |

### CI and gate-level test

| Path | Role |
|------|------|
| `.github/workflows/gds.yaml` | On every push, it runs `TinyTapeout/tt-gds-action@ihp-cmos5l` with `pdk: ihp-sg13cmos5l`, which does the same `tt_tool.py --harden` from the repo root, so the plugin applies there too. It then runs the `precheck`, `gl_test` and `viewer` jobs from the same branch. |
| `test/Makefile` | For the gate-level test (`GATES=yes`), it compiles the final netlist (`test/gate_level_netlist.v`, copied in by CI) with the cmos5l cell models: `sg13cmos5l_io.v`, `sg13cmos5l_stdcell.v` and `sg13cmos5l_udp.v`, plus the SRAM model. |

## The SRAM macro: why it needs special handling

The tile's power grid is a single layer of vertical **Metal4** stripes (`FP_PDN_MULTILAYER 0`).
TopMetal1 belongs to Tiny Tapeout's chip-level grid. The SRAM's power pins are also Metal4
columns: `VDD!` (periphery and the middle band), `VDDARRAY!` (bit-cell arrays) and `VSS!`. They
repeat every 11.24 µm, and VDD and VSS columns are 5.62 µm apart. With no higher layer to drop
vias from, the only way to power the SRAM is to run the tile's Metal4 stripes directly over those
columns. The standard power-grid step cuts its stripes around macros instead, so a project step
does it.

The SRAM settings in `src/config.json`:

| Setting | Value | Why |
|---------|-------|-----|
| `MACROS.RM_IHPSG13_1P_64x16_c2` | GDS, LEF, CDL and timing libs from `pdk_dir::libs.ref/sg13cmos5l_sram/`; instance `u_pio.u_imem` at (3.36, 3.78), `FS` | `sg13cmos5l_sram` is a symlink to `ihp-sg13g2/libs.ref/sg13g2_sram`. The fast corner uses the −55 °C library, the closest one IHP provides. Bottom-left of the core, flipped so the pin edge faces up. Placing it at x = 3.36 + 11.24k keeps its columns on the stripe grid. |
| `PDN_MACRO_CONNECTIONS` | `VDD!`, `VDDARRAY!` → `VPWR`; `VSS!` → `VGND` | Connects the macro's supply pins to the tile's supply nets. |
| `FP_PDN_VPITCH` / `VWIDTH` / `VSPACING` / `VOFFSET` | 44.96 / 2.1 / 3.52 / 6.15 | Puts the stripes on the SRAM's column grid (4 × 11.24 µm pitch, 5.62 µm VPWR–VGND), with the first VPWR stripe on the SRAM's first VDD column (x = 9.03 µm). |
| `PDN_CFG` | `dir::pdn_cfg.tcl` | The PDN script without the empty macro grid. |
| `ERROR_ON_PDN_VIOLATIONS` | 0 | The PDN connectivity check runs before `ExtendPowerStripes` connects the SRAM. LVS is the real check. |
| `FP_MACRO_HORIZONTAL_HALO` / `VERTICAL_HALO` | 2.0 / 0.48 | Keeps cells away from the SRAM edge (the NW.b rule). |
| `ROUTING_OBSTRUCTIONS` | Metal2–4 over the SRAM body | Keeps signal wires off the macro and leaves its pin strip free. |
| `RUN_KLAYOUT_DRC` / `KLAYOUT_DRC_RUNSET` / `RUN_MAGIC_DRC` | 1 / `ihp-sg13cmos5l.drc` / 0 | Magic DRC doesn't understand the SRAM bit cells, so DRC runs on IHP's KLayout deck instead. |
| `ERROR_ON_ILLEGAL_OVERLAPS` | 0 | Magic reads the SRAM from its LEF, whose Metal4 obstruction has a bar at the `VDD!`/`VDDARRAY!` break that the stripes cross. The real layout has no metal there. |
| `DIODE_CELL` | `sg13cmos5l_antennanp/A` | Diode used by `Project.DiodesOnSramPins`. |
| `meta.substituting_steps` | `+OpenROAD.GeneratePDN` → `Project.ExtendPowerStripes`; `+OpenROAD.ResizerTimingPostCTS` → `Project.DiodesOnSramPins` | Inserts the plugin steps into LibreLane's Classic flow. |

## Problems hit so far and their fixes

| Symptom | Cause | Fix |
|---------|-------|-----|
| `Directory 'runs/wokwi' does not exist` | `--force-run-dir` needs the folder. | `docker:harden` creates it. |
| PDK volume permission errors | The volume was owned by the image user, but LibreLane runs as the host user. | `chown` step in `docker:harden`. |
| Yosys syntax error at `sm_no_smx_instr.sv:157` | Yosys's SystemVerilog reader doesn't accept `return` in functions (Icarus and Verilator do). | Assign to the function name instead of using `return`. |
| `shallow.lock: File exists` in `docker:pdk` | Two PDK installs ran at the same time. | Rerun. The PDK had already installed. |
| `tt_tool.py: unrecognized arguments: --pdk` | The tools branch `ihp-sg13cmos5l` uses `--ihp`. | Makefile uses `--ihp`. |
| Paths into `ciel/ihp-sg13g2/...` don't exist | LibreLane resumed the old sg13g2 run in `runs/wokwi`. | `docker:harden` empties the run folder first. |
| ORD-2013 `LEF master RM_IHPSG13_1P_64x16_c2 not found` | No `MACROS` entry, and no way to power the macro. | The SRAM settings and plugin above. |
| Detailed routing crash: `AssertionError: Could not match violation line '<?xml ...'` | Two `docker:harden` runs at once. Both use `runs/wokwi`, so the second one's `rm -rf` deleted the first run's folder, and both wrote into the same step folder. | Run only one harden at a time (check `docker ps` first), then rerun from scratch. |

## Status (local run with the SRAM macro, 2026-12-12)

The flow completes (`Flow complete`, 74 steps) and writes
`runs/wokwi/final/gds/tt_um_deepsn458_pio_spi_top.gds`. The latest run used `CLOCK_PERIOD` 40 ns
(25 MHz). It was a clean run from an empty `runs/wokwi` and took about 23 minutes. The 2026-12-06
runs at 20 ns failed setup timing at the slow corner; see open item 1.

| Check | Result |
|-------|--------|
| LVS (netgen) | Clean: 0 errors, 0 unmatched nets, pins or devices |
| KLayout DRC (`ihp-sg13cmos5l.drc`) | 0 errors |
| Detailed routing DRC | 0 |
| Antenna | 0 violating nets; 39 antenna cells, including the SRAM pin diodes |
| Power connectivity / IR drop (step `58-openroad-irdropreport`) | VPWR and VGND fully connected. Worst-case IR drop is 0.068 mV on VPWR. |
| `ExtendPowerStripes` | Replaced 6 tile stripes per net with 7 on the SRAM's own columns: array L 2 pairs, band 2, array R 3 |
| Magic illegal overlap | 16. This is expected and waived (`ERROR_ON_ILLEGAL_OVERLAPS 0`): it is the LEF obstruction bar the stripes cross. |
| Hold timing | Met at all corners (worst +0.116 ns, fast corner) |
| Setup timing, typ corner (1.20 V, 25 °C) | Met: +4.71 ns at `CLOCK_PERIOD` 40 ns |
| Setup timing, fast corner (1.32 V, −40 °C) | Met: +7.21 ns |
| Setup timing, slow corner (1.08 V, 125 °C) | Met: +0.153 ns, 0 violating endpoints (at 20 ns it failed: −4.55 ns worst, 68 endpoints) |
| Max capacitance | 4 small violations on SRAM `A_DOUT[*]` pins at every corner |
| Max fanout | 45 warnings at every corner |
| Max slew | 0 |
| Utilization | About 10 % of the 6x4 tile (5812 standard cells, 453 sequential cells, 1 macro) |

Expected warnings, not problems:
- **`PSM-0038` / `PSM-0069` unconnected-power messages.** All of them (about 1000) come from step
  `21-openroad-generatepdn`, which runs before `Project.ExtendPowerStripes` connects the SRAM. The
  final IR-drop step reports none. The two `PSM-0069 Check connectivity failed on VPWR/VGND`
  lines in `runs/wokwi/error.log` are these. They don't stop the flow, because
  `ERROR_ON_PDN_VIOLATIONS` is 0, and LVS confirms the final connections.
- **The `FP_PDN_*` / `FP_IO_*` "deprecated" warnings** come from Tiny Tapeout's template settings.

### Open items

1. **Slow-corner setup margin is thin (resolved by lowering the clock).** The register file
   (`src/modules/regfile.sv`) and the `x_nz_q` / `y_nz_q` flags (`src/modules/sm_no_smx_instr.sv`)
   are clocked on `negedge clk`. So the path from SRAM `A_DOUT` through instruction decode to the
   register write has only half a clock period. At 20 ns (10 ns half period) the slow corner failed
   by 4.55 ns. At 40 ns (20 ns half period) it meets timing, but only by +0.15 ns: the resizer stops
   optimizing once a path meets its constraint, so the data now arrives at about 20.1 ns instead
   of 14.8 ns. To get real margin, change the RTL so these registers write on the rising edge.
2. **Clock speed (resolved).** `info.yaml` now says `clock_hz: 25000000`, matching `CLOCK_PERIOD` 40.
3. **The 4 max-capacitance violations on SRAM outputs** are small and could be fixed with output
   buffering. The 45 max-fanout warnings are worth a look at the same time.
4. **Not yet run:** the Tiny Tapeout precheck, the gate-level test against the final netlist, and
   a CI run on GitHub.
