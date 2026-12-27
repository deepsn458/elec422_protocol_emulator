# Timing iterations on `src/config.json`

This file records each round of changes to the hardening config made to gain setup slack. Each iteration lists what changed, why, and the results once a harden has run.

All changes go in the editable section of `src/config.json`, above the "DO NOT CHANGE ANYTHING BELOW THIS POINT" line. In the file they sit under the comment `=== Timing iteration 1 ===`. The defaults listed are from LibreLane 3.1.0.dev3 (`ghcr.io/librelane/librelane:3.1.0.dev3`).

## Baseline (before iteration 1)

Harden of Dec 23, 16:55, `CLOCK_PERIOD` 30 ns (33.3 MHz):

| Metric | Value |
|---|---|
| Worst setup slack, slow corner (`nom_slow_1p08V_125C`) | +0.90 ns |
| Worst hold slack | +0.12 ns |
| Max-cap violations | 3, on SRAM `A_DOUT[8]`, `[6]`, `[11]` |
| DRC / LVS / antenna | clean |
| Synthesis | 4,501 cells, 60,588 µm² |
| Utilization | about 10% |

The critical path is the single-cycle loop from SRAM output back to SRAM address:

| Segment | Delay |
|---|---|
| `A_CLK` → `A_DOUT` (SRAM read) | 5.36 ns |
| Decode, stall and next-address logic → `A_ADDR` | about 22 ns |
| Hold-fix `dlygate` cells | about 1.3 ns |
| **Arrival** | **about 29.5 ns** |

The logic is mostly slow `nor3`/`nor4` gates and weak `buf_1` fanout chains. At this period the resizer barely changed anything, because timing already passed its target margin.

## Iteration 1

**Goal:** measure how much setup slack the tool settings alone gain, with the clock period left at 30 ns so the slack can be compared directly with the baseline.

| Variable | Before (default) | Iteration 1 | Why |
|---|---|---|---|
| `SYNTH_STRATEGY` | `"AREA 0"` | `"DELAY 4"` | Uses ORFS's delay script for ABC: 5 rounds of restructuring for depth (`&syn2`, `&if -g`, `&synch2`, `&nf`), then fanout buffering and gate sizing against `CLOCK_PERIOD`. `AREA 0` maps for area and only considers delay in the final `&nf` remap. |
| `PL_TIMING_DRIVEN` | `0` | `1` | Global placement weights critical nets so their cells sit closer together. |
| `RUN_POST_GRT_DESIGN_REPAIR` | `0` | `1` | Repairs max-cap, slew and fanout again after global routing, using routed wire lengths instead of placement estimates. This may also fix the max-cap violations on SRAM `A_DOUT`. |
| `RUN_POST_GRT_RESIZER_TIMING` | `0` | `1` | Runs a second setup/hold resize pass after global routing. |
| `PL_RESIZER_SETUP_SLACK_MARGIN` | `0.05` ns | `0.4` ns | The resizer keeps upsizing and buffering until each path has this much slack, not just slack above zero. |
| `GRT_RESIZER_SETUP_SLACK_MARGIN` | `0.025` ns | `0.2` ns | Same, for the pass after global routing. |
| `MAX_FANOUT_CONSTRAINT` | `10` | `6` | High-fanout nets get buffered sooner, which targets the weak `buf_1` chains on the critical path. |

**Unchanged on purpose:**

- `CLOCK_PERIOD` stays at 30, so slack is directly comparable with the baseline. Its comment still mentions 40 ns and a 20 ns failure; update it when the period changes. `info.yaml` `clock_hz` (25000000) should be 33333333 to match 30 ns.
- `IO_DELAY_CONSTRAINT` stays at its 20% default. Lowering it would only make the `uio_in[1]` input path pass on paper.
- Hold margins are unchanged. If hold slack goes negative, raise `GRT_RESIZER_HOLD_SLACK_MARGIN` first.

**Risks to check:**

- Faster gates shorten some paths, which can create hold violations.
- `DELAY 4` and the extra buffering increase area. There's plenty of space at about 10% utilization.
- Timing-driven placement and the extra resizer passes make the harden take longer.

### How to evaluate

1. Rename the baseline run so it isn't overwritten, e.g. `mv runs/wokwi runs/wokwi_baseline_30ns`, then run `task docker:harden`.
2. Compare with the baseline:
   - Setup and hold slack per corner: `runs/wokwi/*-openroad-stapostpnr/summary.rpt`
   - Cell count and area: `runs/wokwi/06-yosys-synthesis/reports/stat.rpt`
   - Max-cap and slew violations: same `summary.rpt`
   - DRC, LVS and antenna: `runs/wokwi/final/metrics.csv` and the step reports
3. The synthesis script that actually ran is written into the synthesis step folder, e.g. `runs/wokwi/06-yosys-synthesis/DELAY_4.abc`.
4. Run `test/irsim/run.sh` on the new GDS to confirm the layout still works.

### Results

Harden of Dec 25, 23:10, `CLOCK_PERIOD` 30 ns. The flow completed. Its STA step is now `59-openroad-stapostpnr`, two steps later than before, because of the two added after-routing resizer steps. The baseline run was overwritten by this one, so the baseline numbers come from the section above.

| Metric | Baseline | Iteration 1 |
|---|---|---|
| Worst setup slack, slow corner | +0.90 ns | **+6.03 ns** |
| Worst setup slack, typ / fast | n/a | +13.67 / +17.29 ns |
| Critical path arrival, slow corner | about 29.5 ns | 24.34 ns |
| Worst hold slack | +0.12 ns | +0.11 ns (fast corner) |
| Max-cap violations | 3 (SRAM `A_DOUT[8]`, `[6]`, `[11]`) | 1 (SRAM `A_DOUT[15]`, 0.003 pF over) |
| Max-slew violations | 0 | 11, all from 2 nets: `_08029_` (0.25 ns over) and `_06327_` (0.02 ns over) |
| Max-fanout violations (informational) | n/a | 36, mostly clock-tree leaf buffers with 15–17 loads against the new limit of 6 |
| Synthesis cells / area | 4,501 / 60,588 µm² | 5,968 / 75,175 µm² (+24%) |
| Utilization | about 10% | 11.3% |
| KLayout DRC / LVS / antenna / routing DRC | clean | clean (all 0) |
| IRSIM tests | 4/4 pass | 4/4 pass |

**Notes:**

- The tool settings alone gave about 5.1 ns more setup slack at the slow corner. The path now takes about 24.3 ns, which suggests a period of about 25 ns (40 MHz) may pass.
- The worst path is still SRAM `A_CLK` → `A_DOUT` → logic → flip-flop. It ends with two hold-fix `dlygate4sd3_1` cells (about 1.3 ns) and includes chains of `buf_8` repeaters.
- The new slew and max-cap violations are small, but they should be cleaned up in the next iteration.
- The fanout violations come from lowering `MAX_FANOUT_CONSTRAINT`. The flow doesn't fail on them.

### Next steps

`DELAY 4` beat the baseline, so iteration 2 keeps it. The remaining ideas are carried into iteration 2 and its next steps below.

## Iteration 2

**Goal:** clear the new slew and max-cap violations, and gain more setup slack at the same 30 ns period. In `src/config.json` the changes are under `=== Timing iteration 2 ===`, plus two existing lines marked `Iteration 2:`.

| Variable | Iteration 1 | Iteration 2 | Why |
|---|---|---|---|
| `DESIGN_REPAIR_MAX_SLEW_PCT` | `20` (default) | `30` | The repair steps before routing leave a 30% slew margin instead of 20%, so the routed result stays under the limit. Targets the 11 slew violations on `_08029_` and `_06327_`. |
| `DESIGN_REPAIR_MAX_CAP_PCT` | `20` (default) | `30` | Same, for capacitance. Targets the violation on SRAM `A_DOUT[15]`. |
| `GRT_DESIGN_REPAIR_MAX_SLEW_PCT` | `10` (default) | `25` | Slew margin for the repair after global routing (enabled in iteration 1). |
| `GRT_DESIGN_REPAIR_MAX_CAP_PCT` | `10` (default) | `25` | Capacitance margin for the repair after global routing. |
| `PL_TARGET_DENSITY_PCT` | `60` | `70` | Packs placed cells closer, so wires on the critical path are shorter and need fewer `buf_8` repeaters. Teammates' notes say values up to 80 have worked. |
| `PL_RESIZER_SETUP_SLACK_MARGIN` | `0.4` ns | `2.0` ns | At 30 ns, iteration 1 already had +6 ns of slack, so the resizer stopped early. A larger target makes it upsize the 1× gates on the critical path (`o21ai_1`, `a221oi_1`, `nand2_1`). |
| `GRT_RESIZER_SETUP_SLACK_MARGIN` | `0.2` ns | `1.0` ns | Same, for the resize after global routing. |

**Unchanged on purpose:**

- `CLOCK_PERIOD` stays at 30 ns, so slack can be compared with iteration 1.
- `SYNTH_STRATEGY` stays at `DELAY 4`.
- `MAX_FANOUT_CONSTRAINT` stays at 6. Its fanout violations are informational.
- Hold margins are unchanged. Hold slack is only +0.11 ns, so removing the hold delay cells on the critical path isn't safe.

**Risks to check:**

- More upsizing means more area and more load on earlier gates. Check hold slack, which could drop below zero.
- Higher density can cause routing congestion or a global placement failure (`GPL-0302`). Check `route__drc_errors` and the routing step logs.
- The harden will take longer.

### How to evaluate

Same as iteration 1. Before hardening, rename the iteration 1 run so it's kept, e.g. `mv runs/wokwi runs/wokwi_iter1_30ns`, then run `task docker:harden`. Afterwards run `test/irsim/run.sh`.

### Results

Harden of Dec 26, 11:18, `CLOCK_PERIOD` 30 ns. The flow completed. The iteration 1 run is kept in `runs/wokwi_iter1`.

| Metric | Iteration 1 | Iteration 2 |
|---|---|---|
| Worst setup slack, slow corner | +6.03 ns | **+7.66 ns** |
| Worst setup slack, typ / fast | +13.67 / +17.29 ns | +14.79 / +17.95 ns |
| Critical path arrival, slow corner | 24.34 ns | 23.34 ns |
| Worst hold slack | +0.11 ns | +0.13 ns (fast corner) |
| Max-cap violations | 1 | 0 |
| Max-slew violations | 11 (2 nets) | 5 (1 net: `_08029_`, 0.77 ns over) |
| Max-fanout violations (informational) | 36 | 37 |
| Synthesis cells / area | 5,968 / 75,175 µm² | 5,968 / 75,175 µm² (synthesis unchanged) |
| Utilization | 11.3% | 11.3% |
| KLayout DRC / LVS / antenna / routing DRC | clean | clean (all 0) |
| IRSIM tests | 4/4 pass | 4/4 pass (268 checks; run Dec 26, 18:45, on the 11:18 GDS) |

Worst path, slow corner (SRAM `A_DOUT[6]` → logic → SRAM address input):

| Part | Delay |
|---|---|
| SRAM clock-to-output | 5.38 ns |
| 22 logic gates (mostly 1×: `o21ai`, `a22oi`, `nand`, `nor4`) | 13.9 ns |
| 16 buffers (12 `buf_8`, 4 `buf_1`) | 3.0 ns |
| 2 hold-fix `dlygate4sd3_1` cells before the SRAM address pin | 1.5 ns |
| SRAM setup + clock uncertainty | about 0.65 ns |

**Notes:**

- Iteration 2 gained 1.6 ns of setup slack. Iteration 1 gained 5.1 ns, so tuning at 30 ns is giving back much less each round.
- Synthesis is identical to iteration 1, so all of the gain came from placement and resizing.
- The max-cap violation is gone. The slew violations are down to one net, `_08029_`, but that net got worse: 0.77 ns over, up from 0.25. It should be looked at before tapeout.
- With about 23.3 ns of arrival plus 0.65 ns of setup and uncertainty, a period of about 24 ns should pass now. With the period lowered, the tools may reach about 22 ns. Below about 21 ns needs RTL changes.

### Next steps

- Stop tuning at 30 ns. Further settings changes are worth at most 1–2 ns there.
- **Iteration 3:** lower `CLOCK_PERIOD` to 24 or 25 ns, so `DELAY 4` and the resizer aim at the real target. Update `info.yaml` `clock_hz` to match (40000000 for 25 ns, 41666667 for 24 ns). Then try 23 and 22, and stop when slow-corner setup slack goes negative.
- Fix the slew violation on `_08029_`.
- If `DELAY 4` does worse at the shorter period, try `"SYNTH_STRATEGY": "DELAY 1"`.
- Below about 21 ns the design will need RTL changes. For example, registering the SRAM output or the next-address mux breaks the single-cycle SRAM → logic → `A_ADDR` loop.

## Iteration 3

**Goal:** lower the clock period, so synthesis and the resizer aim for a real target instead of stopping once 30 ns passes.

| Variable | Iteration 2 | Iteration 3 | Why |
|---|---|---|---|
| `CLOCK_PERIOD` | `30` ns (33.3 MHz) | `23` ns (43.5 MHz) | Iteration 2's worst path arrived at 23.3 ns, so 23 ns tests whether the tools can close a period just below it. |

All other settings are the same as iteration 2. The run is kept in `runs/wokwi_iter3`.

### Results

Harden of Dec 26, 21:18, `CLOCK_PERIOD` 23 ns. The flow completed.

| Metric | Iteration 2 (30 ns) | Iteration 3 (23 ns) |
|---|---|---|
| Worst setup slack, slow corner | +7.66 ns | **+2.04 ns** |
| Worst setup slack, typ / fast | +14.79 / +17.95 ns | +9.29 / +12.46 ns |
| Critical path arrival, slow corner | 23.34 ns | 21.32 ns |
| Worst hold slack | +0.13 ns | +0.12 ns (fast corner) |
| Max-cap violations | 0 | 1 (SRAM `A_DOUT[8]`, 0.0085 pF over) |
| Max-slew violations | 5 (1 net) | 15 (3 nets; see below) |
| Max-fanout violations (informational) | 37 | 33 |
| Synthesis cells / area | 5,968 / 75,175 µm² | 5,968 / 75,175 µm² (synthesis unchanged) |
| Utilization | 11.3% | 11.3% |
| KLayout DRC / LVS / antenna / routing DRC | clean | clean (all 0) |
| IRSIM tests | 4/4 pass | 4/4 pass (268 checks; run Dec 26, 21:51) |

The `results.log` header for the IRSIM run shows an empty "GDS from" date, because `runs/wokwi` was renamed before the run finished. The netlist it tested (`runs/irsim/top.sim`, extracted at 21:43) was extracted from this run's GDS.

Worst path, slow corner (SRAM `A_DOUT` → logic → flip-flop `_10558_`):

| Part | Iteration 2 | Iteration 3 |
|---|---|---|
| SRAM clock-to-output | 5.38 ns | 5.24 ns |
| Logic gates | 13.9 ns (22 cells) | 11.7 ns (21 cells) |
| Buffers | 3.0 ns (16 cells) | 4.1 ns (18 cells) |
| Hold-fix delay cells | 1.5 ns (2 cells) | 0.65 ns (1 cell) |

Slew violations, slow corner:

| Net (driver) | Over the limit |
|---|---|
| `_06327_` | 0.48 ns |
| `_07908_` | 0.39 ns |
| `_08029_` | 0.14 ns (0.77 ns in iteration 2) |

**Notes:**

- The path got 2 ns faster at the shorter period. The resizer upsized logic gates (−2.2 ns) and the critical path moved to an endpoint with fewer hold-fix cells (−0.85 ns), at the cost of more buffering (+1.1 ns).
- Synthesis is still identical to iteration 1, so `DELAY 4` didn't change its output for the shorter period. All the gain came from placement and resizing.
- With +2.04 ns of slack at 23 ns, about 21 ns looks reachable with settings alone.
- The slew and max-cap violations are small but should be cleared before tapeout, e.g. with larger `DESIGN_REPAIR_MAX_SLEW_PCT` / `GRT_DESIGN_REPAIR_MAX_SLEW_PCT` and `..._MAX_CAP_PCT` margins.
- `info.yaml` `clock_hz` is still 25000000. It should match the final period (43478261 for 23 ns, 47619048 for 21 ns).

### Next steps

- **Iteration 4:** `CLOCK_PERIOD` 21 ns. Stop at the last period with positive slow-corner setup slack.
- Clear the slew and max-cap violations.
- Below about 21 ns the design will need RTL changes, such as registering the SRAM output or the next-address mux.

## Iteration 4

**Goal:** test whether the design closes at 21 ns (47.6 MHz).

| Variable | Iteration 3 | Iteration 4 |
|---|---|---|
| `CLOCK_PERIOD` | `23` ns | `21` ns |

All other settings are the same as iterations 2 and 3. The run is in `runs/wokwi`.

### Results

Harden of Dec 26, 22:47, `CLOCK_PERIOD` 21 ns. The flow completed.

| Metric | Iteration 3 (23 ns) | Iteration 4 (21 ns) |
|---|---|---|
| Worst setup slack, slow corner | +2.04 ns | **+0.04 ns** |
| Worst setup slack, typ / fast | +9.29 / +12.46 ns | +7.69 / +10.86 ns |
| Critical path arrival, slow corner | 21.32 ns | 21.32 ns (same path) |
| Worst hold slack | +0.12 ns | +0.12 ns |
| Max-cap violations | 1 (SRAM `A_DOUT[8]`) | 1 (same) |
| Max-slew violations | 15 (3 nets) | 15 (same nets) |
| Synthesis cells / area | 5,968 / 75,175 µm² | 5,968 / 75,175 µm² |
| Utilization | 11.3% | 11.3% |
| KLayout DRC / LVS / antenna / routing DRC | clean | clean (all 0) |
| IRSIM tests | 4/4 pass | 4/4 pass (268 checks; run Dec 26, 23:06, on the 22:47 GDS) |

**Notes:**

- **21 ns passes, but with almost no margin.** Slow-corner setup slack is +0.04 ns. The typical corner has +7.7 ns.
- **The layout is identical to iteration 3.** `final/def` and `final/nl` have the same checksums. Only the clock in the timing constraints changed, so every slack moved by exactly 2 ns.
- **Why the resizer didn't react:** both setup-repair steps logged `RSZ-0098 No setup violations found`, at margins of 2.0 ns and 1.0 ns, in iterations 3 and 4. The resizer judges setup before two things that slow the path down later:
  - the 581 hold-fix buffers added in the same step, right after setup repair (+10.3% area);
  - real routing parasitics. At the typical corner, mid-flow STA (`47-openroad-stamidpnr-3`) estimated +9.45 ns, against +7.69 ns after routing.

  So the setup-margin increase in iteration 2 most likely did nothing. Its 1.6 ns gain probably came from the higher placement density and the bigger repair margins.
- **Lower periods won't pass with these settings.** Since the layout doesn't change with the period, about 21 ns is the floor for this configuration.

### Next steps

- If 21 ns is the target, the +0.04 ns margin is too thin to rely on. Either use 22 ns (about +1 ns of slack), or make the resizer actually repair setup. That means much larger setup margins (for example 5 ns before routing and 3 ns after), so its early estimate shows violations.
- Clear the slew and max-cap violations.
- Going faster needs RTL changes; see the RTL bottleneck below.
- Set `info.yaml` `clock_hz` to match the period you choose (47619048 for 21 ns, 45454545 for 22 ns).

### RTL bottleneck (worst path at 21 ns)

The worst path starts at the SRAM output `u_pio.instr[5]` and ends at `u_pio.u_gpio.out_q[14]`. In the RTL that is:

1. **SRAM read, 5.2 ns.** The instruction goes straight from the SRAM into decode. There is no instruction register.
2. **Decode and stall** (`modules/sm_no_smx_instr.sv`). `instr[7:5]` is the destination field (`arg1`), compared to build `os_pins`. Every write is gated by `done = active && !stall`, and `stall` depends on the `WAIT` pin mux, FIFO flags and OSR counters.
3. **Pin masks.** `os_mask = rotl(lowmask(count), base)` is a barrel rotate. `pins_we = os_pins_m | side_pins_m`.
4. **GPIO fault check** (`modules/gpio_controller.sv`). `gpio_fault` OR-reduces all 20 bits of `pins_we`, `dirs_we` and `pins_re`, then gates the write enable of every `out_q` and `oe_q` bit.

The earlier critical path, SRAM → next-PC logic → SRAM `A_ADDR`, goes through the same decode and stall logic. It is only slightly shorter.
