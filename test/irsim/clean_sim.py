"""Turn Magic's .sim file into one IRSIM can use, and check its wiring.

Usage: clean_sim.py top.sim chip.sim
"""
import re
import sys
from collections import defaultdict

SRAM_BITS = 64 * 16
INPUTS = ["clk", "rst_n", "ena"] + [f"{b}_{i}" for b in ("ui_in", "uio_in") for i in range(8)]
OUTPUTS = [f"{b}_{i}" for b in ("uo_out", "uio_out", "uio_oe") for i in range(8)]
KEEP = {"Vdd": 0, "Gnd": 0, **{p: 1 for p in INPUTS + OUTPUTS}}
parent = {}


def rename(net):
    net = {"VPWR": "Vdd", "VGND": "Gnd"}.get(net, net)
    return re.sub(r"\[(\d+)\]", r"_\1", net)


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


def main(src, dst):
    devices = []
    with open(src) as f:
        if f.readline().split()[:3] != ["|", "units:", "0.5"]:
            sys.exit("expected a .sim file that starts with '| units: 0.5'")
        for line in f:
            t = line.split()
            if t[0] in ("n", "p"):
                devices.append((t[0], [rename(x) for x in t[1:4]], t[4:]))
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

    supplies = {"Vdd", "Gnd"}
    kept = []
    for kind, nets, rest in devices:
        gate, a, b = map(find, nets)
        if {gate, a, b} <= supplies or (a == b and a in supplies):
            continue                          # filler, decap or dummy device
        kept.append((kind, gate, a, b, rest))

    with open(dst, "w") as f:
        # IRSIM needs a whole number of 0.01 um per unit, so go from 5 nm to 10 nm.
        f.write("| units: 1 tech: ihp-sg13cmos5l format: MIT\n")
        for kind, gate, a, b, rest in kept:
            size = [f"{float(x) / 2:g}" for x in rest[:2]]
            f.write(" ".join([kind, gate, a, b, *size]) + "\n")

    # Wiring checks.
    nets = {n for _, g, a, b, _ in kept for n in (g, a, b)}
    driven = {n for _, _, a, b, _ in kept for n in (a, b)} | supplies
    undriven = {g for _, g, _, _, _ in kept} - driven
    inverters = defaultdict(set)
    for kind, g, a, b, _ in kept:
        rail = "Vdd" if kind == "p" else "Gnd"
        for out, src_net in ((a, b), (b, a)):
            if src_net == rail:
                inverters[g, out].add(kind)
    bits = sum(1 for (g, o), k in inverters.items()
               if g < o and len(k) == 2 and len(inverters.get((o, g), ())) == 2)

    errors = []
    if find("Vdd") == find("Gnd"):
        errors.append("Vdd and Gnd are shorted")
    if missing := [p for p in INPUTS + OUTPUTS if p not in nets]:
        errors.append(f"pins missing: {missing}")
    if extra := undriven - set(INPUTS):
        errors.append(f"{len(extra)} internal gates have no driver, e.g. {sorted(extra)[:3]}")
    if bits != SRAM_BITS:
        errors.append(f"found {bits} SRAM bit cells, expected {SRAM_BITS}")
    print(f"{len(devices)} transistors read, {len(kept)} kept, {bits} SRAM bit cells")
    if errors:
        sys.exit("FAILED: " + "; ".join(errors))
    print("netlist OK")


main(*sys.argv[1:])
