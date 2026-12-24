"""Turn Magic's .sim file into one IRSIM can use, and check its wiring.

Usage: clean_sim.py top.sim chip.sim

The SRAM macro is removed (bypassed). IRSIM can't simulate its sense
amplifiers and self-timed pulses, so the test scripts model it instead
(see chip.tcl). Its pin nets stay in the netlist under short names:
sram_clk, sram_wen, sram_ren, sram_addr_0..5, sram_din_0..15 (read by the
model) and sram_dout_0..15 (driven by the model).
"""
import os
import re
import sys
from collections import defaultdict

SRAM = "RM_IHPSG13_1P_64x16_c2_0/"      # Magic's name for the SRAM instance
SRAM_BITS = 64 * 16
SRAM_PINS = (["sram_clk", "sram_wen", "sram_ren"]
             + [f"sram_addr_{i}" for i in range(6)]
             + [f"sram_din_{i}" for i in range(16)])
SRAM_OUTS = [f"sram_dout_{i}" for i in range(16)]
INPUTS = ["clk", "rst_n", "ena"] + [f"{b}_{i}" for b in ("ui_in", "uio_in") for i in range(8)]
OUTPUTS = [f"{b}_{i}" for b in ("uo_out", "uio_out", "uio_oe") for i in range(8)]
KEEP = {"Vdd": 0, "Gnd": 0, **{p: 1 for p in INPUTS + OUTPUTS + SRAM_PINS + SRAM_OUTS}}
parent = {}


def rename(net):
    net = {"VPWR": "Vdd", "VGND": "Gnd"}.get(net, net)
    # SRAM pin, e.g. RM_IHPSG13_1P_64x16_c2_0/A_DOUT<3> -> sram_dout_3
    m = re.fullmatch(re.escape(SRAM) + r"A_([A-Z]+)(?:<(\d+)>)?", net)
    if m:
        return "sram_" + m[1].lower() + (f"_{m[2]}" if m[2] else "")
    # Tcl reads [0] as a command, so ui_in[0] -> ui_in_0.
    return re.sub(r"[\[<](\d+)[\]>]", r"_\1", net)


def find(net):
    parent.setdefault(net, net)
    while parent[net] != net:
        parent[net] = parent[parent[net]]
        net = parent[net]
    return net


def join(a, b):
    a, b = find(a), find(b)
    if a != b:
        # Keep supply and pin names as the name of the joined net.
        if KEEP.get(b, 2) < KEEP.get(a, 2):
            a, b = b, a
        parent[b] = a


def bit_cells(devices):
    """Count cross-coupled inverter pairs (SRAM bit cells)."""
    inverters = defaultdict(set)
    for kind, g, a, b in devices:
        rail = "Vdd" if kind == "p" else "Gnd"
        for out, src_net in ((a, b), (b, a)):
            if src_net == rail:
                inverters[g, out].add(kind)
    return sum(1 for (g, o), k in inverters.items()
               if g < o and len(k) == 2 and len(inverters.get((o, g), ())) == 2)


def main(src, dst):
    devices = []
    with open(src) as f:
        if f.readline().split()[:3] != ["|", "units:", "0.5"]:
            sys.exit("expected a .sim file that starts with '| units: 0.5'")
        for line in f:
            t = line.split()
            if t[0] in ("n", "p"):
                devices.append((t[0], [rename(x) for x in t[1:4]], t[4:6]))
            elif t[0] in ("=", "r"):          # alias, or SRAM marker resistor
                join(rename(t[1]), rename(t[2]))
            elif t[0] != "x":                 # x = antenna diodes, dropped
                sys.exit(f"unexpected line: {line}")

    # tiehi cells make a constant 1 with a feedback loop that IRSIM can't
    # resolve from power-up, so connect the nets they pull high to Vdd.
    for kind, nets, _ in devices:
        gate, a, b = map(find, nets)
        if kind == "p" and re.match(r"sg13cmos5l_tiehi_\d+/a_", gate) and "Vdd" in (a, b):
            join(a, b)

    # Nets inside the SRAM: any net with an SRAM name that isn't a pin or a supply.
    supplies = {"Vdd", "Gnd"}
    keep_roots = supplies | {find(p) for p in SRAM_PINS + SRAM_OUTS}
    inside = {find(n) for n in list(parent) if n.startswith(SRAM)} - keep_roots

    kept, sram = [], []
    for kind, nets, size in devices:
        gate, a, b = map(find, nets)
        if {gate, a, b} <= supplies or (a == b and a in supplies):
            continue                          # filler, decap or dummy device
        if inside & {gate, a, b}:
            sram.append((kind, gate, a, b))   # inside the SRAM: bypassed
            continue
        kept.append((kind, gate, a, b, size))

    with open(dst, "w") as f:
        # IRSIM needs a whole number of 0.01 um per unit, so go from 5 nm to 10 nm.
        f.write("| units: 1 tech: ihp-sg13cmos5l format: MIT\n")
        for kind, gate, a, b, size in kept:
            f.write(" ".join([kind, gate, a, b, *(f"{float(x) / 2:g}" for x in size)]) + "\n")

    # The D input of every flip-flop. Flip-flops power up unknown (X) in IRSIM,
    # and some are never reset (e.g. the FIFO memories), so the tests give
    # them all a random starting value before reset (init_flops in chip.tcl).
    flops = sorted({m[1] for n in parent
                    if (m := re.match(r"(sg13cmos5l_dfrbpq_\d+_\d+)/D$", n))})
    with open(os.path.join(os.path.dirname(dst) or ".", "flops.tcl"), "w") as f:
        f.write(f"# D inputs of the {len(flops)} flip-flops. Written by clean_sim.py.\n")
        f.write("set flop_d {\n" + "".join(f"    {find(i + '/D')}\n" for i in flops) + "}\n")

    # Wiring checks.
    nets = {n for _, g, a, b, _ in kept for n in (g, a, b)}
    driven = {n for _, _, a, b, _ in kept for n in (a, b)} | supplies
    undriven = {g for _, g, _, _, _ in kept} - driven
    logic_bits = bit_cells([d[:4] for d in kept])
    sram_bits = bit_cells(sram)

    errors = []
    if find("Vdd") == find("Gnd"):
        errors.append("Vdd and Gnd are shorted")
    if missing := [p for p in INPUTS + OUTPUTS + SRAM_PINS + SRAM_OUTS if p not in nets]:
        errors.append(f"pins missing: {missing}")
    if extra := undriven - set(INPUTS + SRAM_OUTS):
        errors.append(f"{len(extra)} internal gates have no driver, e.g. {sorted(extra)[:3]}")
    if driven_outs := [p for p in SRAM_OUTS if p in driven]:
        errors.append(f"SRAM outputs still driven inside the netlist: {driven_outs[:3]}")
    if left := sorted(n for n in nets if n.startswith(SRAM)):
        errors.append(f"{len(left)} SRAM nets left, e.g. {left[:3]}")
    if sram_bits != SRAM_BITS:
        errors.append(f"removed {sram_bits} SRAM bit cells, expected {SRAM_BITS}")
    if logic_bits:
        errors.append(f"{logic_bits} bit cells left outside the SRAM")
    print(f"{len(devices)} transistors read, {len(kept)} kept, "
          f"{len(sram)} removed with the SRAM ({sram_bits} bit cells)")
    if errors:
        sys.exit("FAILED: " + "; ".join(errors))
    print("netlist OK")


main(*sys.argv[1:])
