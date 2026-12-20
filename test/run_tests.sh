#!/usr/bin/env bash
# Run every SystemVerilog testbench in modules/, integration/ and top/, and
# write the pass/fail results to a log file.
#
#   ./run_tests.sh                    run everything
#   ./run_tests.sh modules top        run only these folders
#   LOG=my.log ./run_tests.sh         choose the log file
#
# Summary:         ../sim_outputs/test_results.log (also shown in the terminal)
# Full output:     ../sim_outputs/test_logs/<folder>_<name>.log
# Exit status:     0 if every test passed, 1 otherwise
#
# Needs make, python3 and Icarus Verilog (iverilog, vvp).
#
# A test passes only if make succeeds, no ERROR/FATAL or "failed" line is
# printed, and the testbench prints a pass message. make's exit status is not
# enough: $error does not make the simulator return a failure.

invoked_from=$PWD
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
for tool in make python3 iverilog vvp; do
    command -v "$tool" > /dev/null || { echo "error: $tool not found" >&2; exit 1; }
done

out_dir=$(cd .. && pwd)/sim_outputs
log=${LOG:-$out_dir/test_results.log}
[[ $log = /* ]] || log=$invoked_from/$log
mkdir -p "$out_dir/test_logs" || exit 1

suites=("$@")
[ $# -gt 0 ] || suites=(modules integration top)

target_prefix() {
    case $1 in
        modules)     echo sim_tb_ ;;
        integration) echo sim_int_ ;;
        top)         echo sim_top_ ;;
        *)           return 1 ;;
    esac
}
for suite in "${suites[@]}"; do
    target_prefix "$suite" > /dev/null ||
        { echo "error: unknown folder '$suite' (use modules, integration or top)" >&2; exit 1; }
done

: > "$log" || exit 1
say() { printf "$@" | tee -a "$log"; }

error_lines='^(ERROR|FATAL):|[1-9][0-9]* (case|check|test)(\(s\)|s)? failed|[[:space:]]FAIL([[:space:]]|$)|error:|^make.*\*\*\*'
pass_lines='(tests?|tests? .*) passed|^PASS'

say 'Test results, %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
say 'Branch %s, commit %s\n' "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)" \
    "$(git describe --always --dirty 2>/dev/null || echo unknown)"

total_pass=0
total_fail=0
stats=
failed_tests=()

for suite in "${suites[@]}"; do
    prefix=$(target_prefix "$suite")
    pass=0
    fail=0
    say '\n%s\n' "$suite"
    for tb in "$suite"/tb_*.sv; do
        [ -e "$tb" ] || continue
        name=$(basename "$tb" .sv)
        name=${name#tb_}
        test_log=$out_dir/test_logs/${suite}_$name.log
        start=$SECONDS
        # -B recompiles, so results never come from an old build, or from one
        # made by a different Icarus version (the dev container's, for example).
        make -B "$prefix$name" > "$test_log" 2>&1 < /dev/null
        status=$?
        reason=
        if [ $status -ne 0 ]; then
            reason="make failed"
        elif grep -qE "$error_lines" "$test_log"; then
            reason="errors reported"
        elif ! grep -qE "$pass_lines" "$test_log"; then
            reason="no pass message"
        fi
        if [ -z "$reason" ]; then
            pass=$((pass + 1))
            say '  PASS  %-20s %3ds\n' "$name" $((SECONDS - start))
        else
            fail=$((fail + 1))
            failed_tests+=("$suite/$name")
            say '  FAIL  %-20s %3ds  %s\n' "$name" $((SECONDS - start)) "$reason"
        fi
    done
    total_pass=$((total_pass + pass))
    total_fail=$((total_fail + fail))
    stats+=$(printf '  %-12s %6d %6d %6d' "$suite" $pass $fail $((pass + fail)))$'\n'
done

if [ ${#failed_tests[@]} -gt 0 ]; then
    say '\nFailures (first 5 error lines each)\n'
    for t in "${failed_tests[@]}"; do
        test_log=$out_dir/test_logs/${t/\//_}.log
        say '\n  %s\n' "$t"
        grep -E "$error_lines" "$test_log" | head -n 5 | sed 's/^/    /' | tee -a "$log"
        say '    Full output: %s\n' "$test_log"
    done
fi

say '\nSummary\n  %-12s %6s %6s %6s\n' folder passed failed total
say '%s' "$stats"
say '  %-12s %6d %6d %6d\n' total $total_pass $total_fail $((total_pass + total_fail))
echo
echo "Log: $log"

[ $total_fail -eq 0 ] && [ $total_pass -gt 0 ]
