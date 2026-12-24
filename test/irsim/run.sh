#!/usr/bin/env bash
# Run the chip-level IRSIM tests on the transistors extracted from the final GDS.
#
# Usage, from the repository root, on the host (not in the dev container):
#   test/irsim/run.sh                  # all tests
#   test/irsim/run.sh spi uart         # some of them
#
# Redoes only what is out of date:
#   1. builds the elec422-irsim image if it is missing
#   2. extracts runs/irsim/top.sim with Magic if the GDS or extract.tcl is newer
#   3. runs clean_sim.py if top.sim or clean_sim.py is newer than chip.sim
#   4. runs the tests in parallel; logs go to runs/irsim/<test>.log and a
#      summary to runs/irsim/results.log
# Exits 1 if any test fails. Docs: docs/irsim.md.
set -u
cd "$(dirname "$0")/../.."

TESTS=(pio_spi_top spi uart i2c)
[ $# -gt 0 ] && TESTS=("$@")

IMAGE=elec422-irsim
LIBRELANE_IMAGE=ghcr.io/librelane/librelane:3.1.0.dev3
PDK_VOLUME=elec422-protocol-emulator-pdk-cmos5l
GDS=runs/wokwi/final/gds/tt_um_deepsn458_pio_spi_top.gds
OUT=runs/irsim

die() { echo "ERROR: $*" >&2; exit 2; }
newer() { [ ! -e "$2" ] || [ "$1" -nt "$2" ]; }   # $1 newer than $2, or $2 missing

for t in "${TESTS[@]}"; do
    [ -f "test/irsim/$t.tcl" ] || die "no test test/irsim/$t.tcl"
done
[ -f "$GDS" ] || die "$GDS not found: run task docker:harden first"
docker info > /dev/null 2>&1 || die "Docker isn't running"
mkdir -p "$OUT"

# 1. Image
if ! docker image inspect "$IMAGE" > /dev/null 2>&1; then
    echo "Building the $IMAGE image..."
    docker build --platform linux/amd64 -t "$IMAGE" test/irsim || die "image build failed"
fi

# 2. Extraction
if newer "$GDS" "$OUT/top.sim" || newer test/irsim/extract.tcl "$OUT/top.sim"; then
    echo "Extracting transistors with Magic (about a minute)..."
    docker run --rm --platform linux/amd64 --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -e PDK_ROOT=/pdk -e PDK=ihp-sg13cmos5l -v "$PDK_VOLUME":/pdk:ro \
        -v "$PWD":/workspace -w /workspace/$OUT "$LIBRELANE_IMAGE" \
        magic -dnull -noconsole -rcfile /pdk/ihp-sg13cmos5l/libs.tech/magic/ihp-sg13cmos5l.magicrc \
        /workspace/test/irsim/extract.tcl < /dev/null > "$OUT/extract.log" 2>&1
    grep -q EXTRACT_DONE "$OUT/extract.log" || die "extraction failed, see $OUT/extract.log"
fi

# 3. Netlist
if newer "$OUT/top.sim" "$OUT/chip.sim" || newer test/irsim/clean_sim.py "$OUT/chip.sim"; then
    python3 test/irsim/clean_sim.py "$OUT/top.sim" "$OUT/chip.sim" || die "clean_sim.py failed"
fi

# 4. Tests
cp test/irsim/*.tcl test/irsim/sg13cmos5l.prm "$OUT/"
cp test/top/programs/spi.hex test/top/programs/uart.hex test/top/programs/i2c.hex "$OUT/"
python3 src/assembler/pio_assembler.py test/integration/pio_programs/test_autopull_autopush_loopback.pio \
    -o "$OUT/loopback.hex" > /dev/null || die "assembler failed"
python3 src/assembler/pio_assembler.py test/integration/pio_programs/test_set_and_wrap.pio \
    -o "$OUT/set_and_wrap.hex" > /dev/null || die "assembler failed"

echo "Running ${TESTS[*]} (a few minutes)..."
for t in "${TESTS[@]}"; do
    echo "if {[catch {source $t.tcl} e]} {puts \"SCRIPT ERROR: \$e\"}; exit" |
        docker run --rm -i --init --platform linux/amd64 -v "$PWD/$OUT":/w -w /w "$IMAGE" \
        xvfb-run -a irsimexec -- ./sg13cmos5l.prm chip.sim > "$OUT/$t.log" 2>&1 &
done
wait

failed=0
summary="$OUT/results.log"
echo "IRSIM chip tests, $(date '+%Y-%m-%d %H:%M'), GDS from $(date -r "$GDS" '+%Y-%m-%d %H:%M')" > "$summary"
for t in "${TESTS[@]}"; do
    log="$OUT/$t.log"
    nok=$(grep -c '^ok ' "$log")
    nfail=$(grep -c '^FAIL ' "$log")
    if grep -q '^IRSIM TEST PASSED' "$log"; then
        printf '  PASS  %-12s %4d checks\n' "$t" "$nok" >> "$summary"
    else
        failed=$((failed + 1))
        # No result line: the run stopped early (script error, or killed).
        printf '  FAIL  %-12s %d of %d checks failed%s\n' "$t" "$nfail" $((nok + nfail)) \
            "$(grep -q '^IRSIM TEST FAILED' "$log" || echo ', stopped early')" >> "$summary"
        grep -E '^(FAIL |SCRIPT ERROR)|^Killed' "$log" | head -5 | sed 's/^/          /' >> "$summary"
    fi
done
echo "${#TESTS[@]} tests, $failed failed" >> "$summary"
cat "$summary"
[ $failed -eq 0 ]
