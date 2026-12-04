#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export NO_COLOR=1

# shellcheck source=tests/lib.sh
source "$ROOT_DIR/tests/lib.sh"
# shellcheck source=tests/fixtures/make-fake-root.sh
source "$ROOT_DIR/tests/fixtures/make-fake-root.sh" "$TMP"

CSV_HEADER='step,phase,elapsed_s,stapm_w,slow_w,fast_w,temp_c,tctl_c,tccd_c,pkg_w,bzy_mhz,busy_pct,fan_rpm,gpu_w,gpu_limit_w,gpu_temp_c,gpu_util_pct,throughput,gpu_clock_mhz'
CSV_HEADER_V1="${CSV_HEADER%,gpu_clock_mhz}"
cp "$STATE/last-apply.env" "$TMP/known-last-apply.env"
cp "$PROFILES/balanced-plus.conf" "$TMP/known-balanced-plus.conf"
cp "$ETC/config.conf" "$TMP/known-config.conf"

reset_machine() {
    cp "$TMP/known-last-apply.env" "$STATE/last-apply.env"
    cp "$TMP/known-balanced-plus.conf" "$PROFILES/balanced-plus.conf"
    cp "$TMP/known-config.conf" "$ETC/config.conf"
    printf '55000\n' > "$HWMON/hwmon0/temp1_input"
    printf '65000\n' > "$HWMON/hwmon0/temp3_input"
    printf '63000\n' > "$HWMON/hwmon0/temp4_input"
    printf '3000\n' > "$HWMON/hwmon1/fan1_input"
    printf '0\n' > "$POWER_SUPPLY/BAT0/power_now"
    LEGION_BENCH_ENV=()
    : > "$LOG"
}

short_run() {
    local out="$1"
    shift
    run_bench run --ladder stapm --from 65 --to 65 \
        --workload none --soak 1 --cool 0 --interval 1 --out "$out" "$@"
}

package_source() {
    run_bench doctor 2>/dev/null | awk '$2 == "Package-power" { print $3 }' || true
}

assert_restored_once() {
    assert_eq '1' "$(grep -c -- '--tctl-temp=72' "$LOG" || true)" \
        'the previously applied profile was not restored exactly once'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" \
        'the restored profile was not recorded'
    assert_eq '' "$(find "$PROFILES" -maxdepth 1 -name 'powerbench-*.conf' -print)" \
        'a scratch profile was left behind'
}

write_report() {
    local out="$1" temperature="$2" power="$3" early_temperature="${4:-55}" early_power="${5:-30}"
    local elapsed t p
    printf '%s\n' "$CSV_HEADER" > "$out"
    for (( elapsed = 5; elapsed <= 600; elapsed += 5 )); do
        t="$early_temperature" p="$early_power"
        if (( elapsed > 480 )); then t="$temperature"; p="$power"; fi
        printf 'stapm-65,load,%s,65,70,80,85,%s,65,%s,4200,99,3000,140.5,175,72,98,,2100\n' \
            "$elapsed" "$t" "$p" >> "$out"
    done
    printf 'stapm-65,summary,600,65,70,80,85,%s,65,%s,4200,99,3000,140.5,175,72,98,,2100\n' \
        "$temperature" "$power" >> "$out"
}

# One completed step: 120 load samples at 5 s and a summary at 600 s. The clock argument
# is ",MHz" for the current header and empty for the 0.3.0 one.
write_gpu_step() {
    local out="$1" step="$2" stapm="$3" tctl="$4" pkg="$5" gpu_w="$6" gpu_limit="$7" gpu_util="$8"
    local throughput="$9" clock="${10}" elapsed
    for (( elapsed = 5; elapsed <= 600; elapsed += 5 )); do
        printf '%s,load,%s,%s,%s,%s,85,%s,80.0,%s,4200,99,3000,%s,%s,72,%s,%s\n' "$step" "$elapsed" \
            "$stapm" "$(( stapm + 5 ))" "$(( stapm + 15 ))" "$tctl" "$pkg" "$gpu_w" "$gpu_limit" "$gpu_util" \
            "$clock" >> "$out"
    done
    printf '%s,summary,600,%s,%s,%s,85,%s,80.0,%s,4200,99,3000,%s,%s,72,%s,%s%s\n' "$step" \
        "$stapm" "$(( stapm + 5 ))" "$(( stapm + 15 ))" "$tctl" "$pkg" "$gpu_w" "$gpu_limit" "$gpu_util" \
        "$throughput" "$clock" >> "$out"
}

# A two-step stapm ladder, 65/70/80 W then 85/90/100 W at 85 C, with window Tctl 70.0
# and 76.5 C. Arguments after the file: GPU W, limit W, busy % and throughput per step.
write_gpu_report() {
    local out="$1" header="$2" clock=',2100'
    [[ "$header" == "$CSV_HEADER" ]] || clock=''
    printf '%s\n' "$header" > "$out"
    write_gpu_step "$out" stapm-65 65 70.0 64.5 "$3" "$4" "$5" "$6" "$clock"
    write_gpu_step "$out" stapm-85 85 76.5 84.5 "$7" "$8" "$9" "${10}" "$clock"
}

gpu_verdict_line() {
    awk '$0 == "GPU VERDICT" { getline; sub(/^  /, ""); print; exit }' <<<"$1"
}

reset_machine

printf 'Test 1: a temperature sweep preserves all last-applied wattages\n'
sed -i 's/^ACTIVE_PROFILE=.*/ACTIVE_PROFILE=quiet/' "$ETC/config.conf"
sed -i -e 's/^STAPM_W=.*/STAPM_W=64/' -e 's/^SLOW_W=.*/SLOW_W=73/' \
    -e 's/^FAST_W=.*/FAST_W=89/' "$PROFILES/balanced-plus.conf" "$STATE/last-apply.env"
output="$(run_bench run --ladder temp --from 85 --to 90 --dry-run \
    --out "$TMP/temp-dry.csv" 2>&1)"
assert_contains '--stapm 64 --slow 73 --fast 89 --temp 85' "$output" \
    'the temperature sweep changed the running profile wattage'
assert_contains '--stapm 64 --slow 73 --fast 89 --temp 90' "$output" \
    'the second temperature step changed the running profile wattage'
assert_contains 'apply balanced-plus' "$output" 'the boot selection was used as the restoration profile'
assert_eq '' "$(<"$LOG")" 'dry-run invoked a privileged helper'
[[ ! -e "$TMP/temp-dry.csv" ]] || { printf 'FAIL: dry-run created an output file\n' >&2; exit 1; }
reset_machine

printf 'Test 2: doctor recognises command-mode turbostat output on stderr\n'
output="$(run_bench doctor 2>&1 || true)"
assert_contains 'Tctl' "$output" 'doctor did not report Tctl'
assert_contains 'k10temp' "$output" 'doctor did not name the k10temp hwmon'
assert_contains '55.0 C' "$output" 'doctor did not read the fixture temperature'
assert_contains 'Package-power' "$output" 'doctor did not report a package-power source'
assert_contains 'turbostat' "$output" 'doctor did not prefer turbostat'
assert_contains 'nvidia-smi, read only' "$output" 'doctor did not report the GPU as read only'
assert_contains "balanced-plus" "$output" 'doctor did not read the profile from the CLI'

printf 'Test 3: battery draw is never used as CPU package power\n'
LEGION_BENCH_ENV=(LEGION_FAKE_NO_TURBOSTAT=1)
assert_eq 'ryzenadj' "$(package_source)" 'ryzenadj was not the second choice'
LEGION_BENCH_ENV=(LEGION_FAKE_NO_TURBOSTAT=1 LEGION_FAKE_RYZENADJ_EMPTY_TABLE=1)
printf '45000000\n' > "$POWER_SUPPLY/BAT0/power_now"
assert_contains 'FAIL Package-power' "$(run_bench doctor 2>&1 || true)" \
    'battery-only telemetry was accepted as CPU package power'
run_bench sample --duration 1 --interval 1 --out "$TMP/battery.csv" >/dev/null 2>&1
assert_eq '' "$(awk -F, 'NR == 2 { print $10 }' "$TMP/battery.csv")" \
    'battery draw was recorded as CPU package power'
reset_machine

printf 'Test 4: a missing k10temp gives a diagnostic failure\n'
mv "$HWMON/hwmon0/name" "$HWMON/hwmon0/name.hidden"
assert_exit 2 'doctor did not exit 2 when a temperature source is missing' run_bench doctor
mv "$HWMON/hwmon0/name.hidden" "$HWMON/hwmon0/name"

printf 'Test 5: sampling reads reordered turbostat columns and keeps the CSV interface\n'
run_bench sample --duration 2 --interval 1 --out "$TMP/sample.csv" >/dev/null 2>&1
assert_eq "$CSV_HEADER" "$(head -n1 "$TMP/sample.csv")" 'the CSV header changed'
assert_eq '2' "$(grep -c ',sample,' "$TMP/sample.csv")" 'sample did not emit one row per interval'
assert_eq '55.0,65.0,30.0,4200,99.0' \
    "$(awk -F, 'NR == 2 { print $8 "," $9 "," $10 "," $11 "," $12 }' "$TMP/sample.csv")" \
    'real command-mode telemetry was not read by column name'

printf 'Test 6: a power dry-run changes no files or hardware\n'
: > "$LOG"
output="$(run_bench run --ladder stapm --from 65 --to 85 --step 10 --dry-run \
    --out "$TMP/dry.csv" 2>&1)"
assert_contains 'DRY-RUN' "$output" 'dry-run did not print the plan'
assert_contains '--stapm 85 --slow 90 --fast 100' "$output" 'dry-run did not print the final step'
assert_eq '' "$(<"$LOG")" 'dry-run invoked a privileged helper'
[[ ! -e "$TMP/dry.csv" ]] || { printf 'FAIL: dry-run created an output file\n' >&2; exit 1; }

printf 'Test 7: temperature steps restore the running profile and remove their scratch profile\n'
sed -i 's/^ACTIVE_PROFILE=.*/ACTIVE_PROFILE=quiet/' "$ETC/config.conf"
run_bench run --ladder temp --from 85 --to 90 --workload none \
    --soak 1 --cool 0 --interval 1 --out "$TMP/temp.csv" >/dev/null 2>&1
assert_file_contains 'ryzenadj --stapm-limit=70000 --slow-limit=75000 --fast-limit=85000 --tctl-temp=85' \
    "$LOG" 'the first temperature step changed CPU power limits'
assert_file_contains 'ryzenadj --stapm-limit=70000 --slow-limit=75000 --fast-limit=85000 --tctl-temp=90' \
    "$LOG" 'the second temperature step changed CPU power limits'
assert_restored_once
assert_eq 'quiet' "$(sed -n 's/^ACTIVE_PROFILE=//p' "$ETC/config.conf")" \
    'the benchmark changed the boot profile selection'
reset_machine

printf 'Test 8: scratch profiles preserve all optional policy settings\n'
run_cli configure balanced-plus --power-profile performance --min-mhz 1300 --max-mhz 4000 \
    --boost off --epp power --apply >/dev/null 2>&1
: > "$LOG"
printf -v policy_command \
    'grep -Fxq 1300000 %q && grep -Fxq 4000000 %q && grep -Fxq 0 %q && grep -Fxq power %q && printf checked > %q && sleep 300' \
    "$SYSFS/cpufreq/policy0/scaling_min_freq" "$SYSFS/cpufreq/policy0/scaling_max_freq" \
    "$SYSFS/cpufreq/boost" "$SYSFS/cpufreq/policy0/energy_performance_preference" "$TMP/policy-checked"
short_run "$TMP/policy.csv" --workload-cmd "$policy_command" >/dev/null 2>&1
assert_file_contains 'checked' "$TMP/policy-checked" 'the trial changed live frequency, boost, or EPP policy'
assert_eq '1' "$(grep -c '^powerprofilesctl set ' "$LOG" || true)" \
    'the trial changed the platform policy before restoration'
assert_restored_once
reset_machine

printf 'Test 9: unsafe restoration state is rejected before any writes\n'
for condition in missing-state failed-apply rejected-apply missing-profile invalid-profile edited-profile incomplete-state; do
    reset_machine
    case "$condition" in
        missing-state) rm "$STATE/last-apply.env" ;;
        failed-apply) sed -i 's/^RESULT=.*/RESULT=failed/' "$STATE/last-apply.env" ;;
        rejected-apply) sed -i 's/^VERIFIED=.*/VERIFIED=no/' "$STATE/last-apply.env" ;;
        missing-profile) rm "$PROFILES/balanced-plus.conf" ;;
        invalid-profile) printf 'TEMP_C=invalid\n' >> "$PROFILES/balanced-plus.conf" ;;
        edited-profile) sed -i 's/^BOOST=.*/BOOST=off/' "$PROFILES/balanced-plus.conf" ;;
        incomplete-state) sed -i '/^FAST_W=/d' "$STATE/last-apply.env" ;;
    esac
    assert_fails "$condition was accepted for a live run" short_run "$TMP/refused.csv"
    assert_fails "$condition was accepted for a dry-run" short_run "$TMP/refused.csv" --dry-run
    assert_eq '' "$(<"$LOG")" "$condition caused a hardware write"
    [[ ! -e "$TMP/refused.csv" ]] || { printf 'FAIL: rejected run created output\n' >&2; exit 1; }
done
reset_machine

printf 'Test 10: a successful apply with unavailable readback remains restorable\n'
sed -i 's/^VERIFIED=.*/VERIFIED=unknown/' "$STATE/last-apply.env"
short_run "$TMP/unknown.csv" --dry-run >/dev/null 2>&1
reset_machine

printf 'Test 11: a scratch-name collision cannot overwrite a saved profile\n'
cp "$PROFILES/quiet.conf" "$PROFILES/powerbench-taken.conf"
cp "$PROFILES/quiet.conf" "$TMP/known-taken.conf"
LEGION_BENCH_ENV=(LEGION_POWERBENCH_PROFILE_NAME=powerbench-taken)
assert_fails 'a colliding scratch name was accepted' short_run "$TMP/collision.csv"
assert_fails 'a dry-run accepted a colliding scratch name' short_run "$TMP/collision.csv" --dry-run
cmp "$TMP/known-taken.conf" "$PROFILES/powerbench-taken.conf"
assert_eq '' "$(<"$LOG")" 'a scratch-name collision caused a hardware write'
rm -f "$PROFILES/powerbench-taken.conf"
reset_machine

printf 'Test 12: the final two minutes determine sustained power limits\n'
write_report "$TMP/power.csv" 55 64.5 84.5 30
output="$(run_bench report "$TMP/power.csv")"
assert_contains 'power limited by your own cap' "$output" 'warmup values diluted the sustained power limit'
assert_contains '64.5' "$output" 'the sustained package-power average was wrong'
assert_contains '55.0' "$output" 'the sustained temperature average was wrong'

printf 'Test 13: the final two minutes determine thermal limits\n'
write_report "$TMP/thermal.csv" 84.5 40 55 64.5
output="$(run_bench report "$TMP/thermal.csv")"
assert_contains 'thermally limited' "$output" 'the sustained thermal limit was not recognised'
refute_contains 'raise STAPM' "$output" 'a thermally limited machine was told to raise power'

printf 'Test 14: neither cap binding is inconclusive\n'
write_report "$TMP/neither.csv" 55 30
output="$(run_bench report "$TMP/neither.csv")"
assert_contains 'inconclusive' "$output" 'unbound caps produced a guessed limiter'
refute_contains 'a current or firmware limit' "$output" 'the report invented an unmeasured limiter'

printf 'Test 15: missing and invalid telemetry are inconclusive\n'
overflowing_decimal="$(printf '%0400d' 0 | tr '0' '9')"
for value in '' bad NaN inf -1 1e309 "$overflowing_decimal"; do
    write_report "$TMP/blind.csv" 55 "$value"
    output="$(run_bench report "$TMP/blind.csv")"
    assert_contains 'inconclusive' "$output" 'invalid package power produced a limiter verdict'
    write_report "$TMP/blind.csv" "$value" 64.5
    output="$(run_bench report "$TMP/blind.csv")"
    assert_contains 'inconclusive' "$output" 'invalid temperature produced a limiter verdict'
done
write_report "$TMP/sparse.csv" 55 64.5
awk -F, 'NR == 1 || $3 == 600' "$TMP/sparse.csv" > "$TMP/sparse-tail.csv"
assert_contains 'inconclusive' "$(run_bench report "$TMP/sparse-tail.csv")" \
    'a single final reading produced a sustained verdict'

printf 'Test 16: a short soak cannot establish sustained performance\n'
short_run "$TMP/short.csv" >/dev/null 2>&1
output="$(run_bench report "$TMP/short.csv")"
assert_contains 'inconclusive' "$output" 'a one-second run produced a sustained verdict'
assert_restored_once
reset_machine

printf 'Test 17: report rejects missing files and files without load samples\n'
printf 'step,phase\nidle,sample\n' > "$TMP/empty.csv"
assert_fails 'report accepted a file with no load phase' run_bench report "$TMP/empty.csv"
assert_fails 'report accepted a missing file' run_bench report "$TMP/does-not-exist.csv"

printf 'Test 18: invalid numeric arguments are rejected before creating output\n'
for option in '--from text' '--from 1+2' '--to 199' '--step 0' '--step -1' '--soak 0' \
    '--cool -1' '--interval 0' '--interval 1.5' '--temp NaN' '--temp 101'; do
    read -r flag value <<< "$option"
    assert_fails "$option was accepted" short_run "$TMP/invalid.csv" "$flag" "$value"
    [[ ! -e "$TMP/invalid.csv" ]] || { printf 'FAIL: invalid arguments created output\n' >&2; exit 1; }
done
assert_fails 'a run without a ladder was accepted' run_bench run --from 65 --to 75
assert_fails 'an unknown ladder was accepted' run_bench run --ladder volts --from 1 --to 2
assert_fails 'an inverted range was accepted' run_bench run --ladder stapm --from 85 --to 65
assert_fails 'an unknown workload was accepted' short_run "$TMP/invalid.csv" --workload unknown
assert_fails 'a temp ladder accepted a second temperature setting' \
    run_bench run --ladder temp --from 85 --to 90 --temp 85
assert_fails 'sample accepted a zero interval' run_bench sample --duration 1 --interval 0 --out "$TMP/invalid.csv"
assert_fails 'sample accepted invalid duration' run_bench sample --duration bad --out "$TMP/invalid.csv"
assert_eq '' "$(<"$LOG")" 'a rejected command still invoked a hardware helper'
[[ ! -e "$TMP/invalid.csv" ]] || { printf 'FAIL: rejected command created output\n' >&2; exit 1; }

printf 'Test 19: invalid sensor values are omitted from sampled telemetry\n'
printf 'not-a-temperature\n' > "$HWMON/hwmon0/temp1_input"
LEGION_BENCH_ENV=(LEGION_FAKE_PKG_W=NaN LEGION_FAKE_GPU_W=-1)
run_bench sample --duration 1 --interval 1 --out "$TMP/invalid-telemetry.csv" >/dev/null 2>&1
assert_eq ',,' "$(awk -F, 'NR == 2 { print $8 "," $10 "," $14 }' "$TMP/invalid-telemetry.csv")" \
    'invalid sensor readings were emitted as measurements'
reset_machine

printf 'Test 20: custom workload log numbers are never guessed as throughput\n'
short_run "$TMP/custom.csv" --workload-cmd "printf 'pid 1234 elapsed 500 score 42\\n'; sleep 300" >/dev/null 2>&1
assert_eq '' "$(awk -F, '$2 == "summary" { print $18 }' "$TMP/custom.csv")" \
    'a custom workload log number was guessed as throughput'
reset_machine

printf 'Test 21: stress-ng throughput uses the real-time metrics column\n'
LEGION_BENCH_ENV=(LEGION_POWERBENCH_STRESS_NG_BIN="$FAKEBIN/stress-ng")
short_run "$TMP/stress.csv" --workload cpu >/dev/null 2>&1
assert_eq '1200.50' "$(awk -F, '$2 == "summary" { print $18 }' "$TMP/stress.csv")" \
    'stress-ng throughput did not use bogo ops per real elapsed second'
reset_machine

printf 'Test 22: every power step runs with zero cooldown\n'
run_bench run --ladder stapm --from 65 --to 85 --step 10 --workload none \
    --soak 1 --cool 0 --interval 1 --out "$TMP/nocool.csv" >/dev/null 2>&1
assert_eq '3' "$(grep -c ',summary,' "$TMP/nocool.csv")" 'zero cooldown ended the ladder early'
assert_restored_once
reset_machine

printf 'Test 23: a failing workload restores the previous profile\n'
assert_fails 'a failed workload was reported as successful' short_run "$TMP/failed-load.csv" --workload-cmd 'exit 7'
assert_restored_once
reset_machine

printf 'Test 24: a failing apply restores the previous profile\n'
LEGION_BENCH_ENV=(LEGION_FAKE_RYZENADJ_FAIL_TEMP=85)
assert_fails 'a failed apply was reported as successful' short_run "$TMP/failed-apply.csv"
assert_restored_once
reset_machine

printf 'Test 25: expiry and interrupts stop workload descendants and restore once\n'
for signal_name in none SIGINT SIGTERM; do
    reset_machine
    python3 - "$BENCH_CLI" "$TMP" "$signal_name" "${BENCH_ENV[@]}" <<'PY'
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time

bench, root, signal_name, *environment = sys.argv[1:]
env = os.environ | dict(item.split("=", 1) for item in environment)
root = Path(root)
leader_file = root / f"{signal_name}.leader"
child_file = root / f"{signal_name}.child"
command = (
    f"printf '%s\\n' \"$$\" > {shlex.quote(str(leader_file))}; "
    f"sleep 300 & printf '%s\\n' \"$!\" > {shlex.quote(str(child_file))}; wait"
)
process = subprocess.Popen(
    [bench, "run", "--ladder", "stapm", "--from", "65", "--to", "65",
     "--workload-cmd", command, "--soak", "1" if signal_name == "none" else "30",
     "--cool", "0", "--interval", "1", "--out", str(root / f"{signal_name}.csv")],
    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
)
pids = []


def alive(pid):
    try:
        return Path(f"/proc/{pid}/stat").read_text().split(") ", 1)[1][0] != "Z"
    except FileNotFoundError:
        return False


try:
    deadline = time.monotonic() + 15
    while not (leader_file.exists() and child_file.exists() and child_file.stat().st_size):
        if process.poll() is not None or time.monotonic() >= deadline:
            raise AssertionError(f"{signal_name}: workload did not start")
        time.sleep(0.02)
    pids = [int(path.read_text()) for path in (leader_file, child_file)]
    if signal_name != "none":
        process.send_signal(getattr(signal, signal_name))
    stdout, stderr = process.communicate(timeout=10)
    expected_success = signal_name == "none"
    assert (process.returncode == 0) == expected_success, (process.returncode, stdout, stderr)
    deadline = time.monotonic() + 3
    while any(alive(pid) for pid in pids) and time.monotonic() < deadline:
        time.sleep(0.02)
    assert not any(alive(pid) for pid in pids), f"{signal_name}: workload descendants survived"
finally:
    if process.poll() is None:
        process.kill()
        process.communicate()
    for pid in pids:
        if alive(pid):
            os.kill(pid, signal.SIGKILL)
PY
    assert_restored_once
done
reset_machine

printf 'Test 26: restoration failure is returned to the caller and the scratch profile still goes\n'
LEGION_BENCH_ENV=(LEGION_FAKE_RYZENADJ_FAIL_TEMP=72)
assert_fails 'a failed restoration was reported as successful' short_run "$TMP/failed-restore.csv"
assert_eq '1' "$(grep -c -- '--tctl-temp=72' "$LOG" || true)" 'restoration was attempted more than once'
assert_eq '' "$(find "$PROFILES" -maxdepth 1 -name 'powerbench-*.conf' -print)" \
    'a failed restoration left its scratch profile behind'
reset_machine

printf 'Test 27: the GPU is only ever read\n'
assert_eq '' "$(grep -n 'nvidia-smi.*-pl\|nvidia-smi.*--power-limit\|--lock-gpu-clocks' \
    "$ROOT_DIR/tools/legion-powerbench" || true)" \
    'the harness contains a GPU write'
assert_eq '' "$(grep -nE -- '(nvidia-smi|NVIDIA_SMI_BIN).*[[:space:]](-lgc|-rgc|--reset-gpu-clocks|-lmc|-pm|-ac)([[:space:]=]|$)' \
    "$ROOT_DIR/tools/legion-powerbench" || true)" \
    'the harness contains a GPU clock, persistence or application-clock write'
assert_eq '' "$(grep -nE -- '--(reset-gpu-clocks|lock-memory-clocks|persistence-mode|applications-clocks)' \
    "$ROOT_DIR/tools/legion-powerbench" || true)" \
    'the harness names a long nvidia-smi write option'
assert_eq '' "$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba}' "$ROOT_DIR/tools/legion-powerbench" |
    grep -nE -- '(nvidia-smi|NVIDIA_SMI_BIN).*[[:space:]](-pl|--power-limit|-lgc|--lock-gpu-clocks|-rgc|--reset-gpu-clocks|-lmc|--lock-memory-clocks|-rmc|--reset-memory-clocks|-pm|--persistence-mode|-ac|--applications-clocks|-rac|--reset-applications-clocks)([[:space:]=]|$)' || true)" \
    'an nvidia-smi call, continuation lines joined, carries a GPU write option'

printf 'Test 28: losing turbostat after detection preserves sampling intervals\n'
reset_machine
LEGION_BENCH_ENV=(LEGION_FAKE_TURBOSTAT_READ_COUNTER="$TMP/turbostat-reads" LEGION_FAKE_TURBOSTAT_FAIL_AFTER=1)
run_bench sample --duration 2 --interval 1 --out "$TMP/lost-turbostat.csv" >/dev/null 2>&1
rows="$(awk -F, '$2 == "sample" { count++ } END { print count + 0 }' "$TMP/lost-turbostat.csv")"
if (( rows < 1 || rows > 2 )); then
    printf 'FAIL: failed telemetry produced %s rows in two sampling intervals\n' "$rows" >&2
    exit 1
fi
assert_eq "$(( rows + 1 ))" "$(<"$TMP/turbostat-reads")" 'failed telemetry was retried without pacing'
awk -F, 'NR > 1 { if ($3 <= previous || $10 != "") exit 1; previous = $3 }
    END { if (previous < 2) exit 1 }' "$TMP/lost-turbostat.csv" || {
    printf 'FAIL: failed telemetry did not retain blank package power and advancing sample-end times\n' >&2
    cat "$TMP/lost-turbostat.csv" >&2
    exit 1
}
reset_machine

printf 'Test 29: sampling to stdout retains the header and every row\n'
output="$(run_bench sample --duration 2 --interval 1 2>"$TMP/stdout.stderr")"
assert_eq "$CSV_HEADER" "$(head -n1 <<< "$output")" 'stdout sampling lost the CSV header'
assert_eq '2' "$(awk -F, '$2 == "sample" { count++ } END { print count + 0 }' <<< "$output")" \
    'stdout sampling lost a sample row'
assert_eq '3' "$(wc -l <<< "$output")" 'stdout sampling mixed diagnostics with CSV data'

printf 'Test 30: an existing CSV cannot be overwritten or trigger an apply\n'
printf 'preserved benchmark measurements\n' > "$TMP/existing.csv"
cp "$TMP/existing.csv" "$TMP/existing.expected"
assert_fails 'sample overwrote an existing CSV' \
    run_bench sample --duration 1 --interval 1 --out "$TMP/existing.csv"
assert_fails 'run overwrote an existing CSV' short_run "$TMP/existing.csv"
cmp "$TMP/existing.expected" "$TMP/existing.csv"
assert_eq '' "$(<"$LOG")" 'an output-file collision still applied hardware limits'

printf 'Test 31: a successful workload cannot end early within the final sample interval\n'
reset_machine
assert_fails 'a workload that finished before the soak was reported as successful' \
    short_run "$TMP/early-success.csv" --soak 3 --interval 3 --workload-cmd 'sleep 0.1'
assert_eq '0' "$(grep -c ',summary,' "$TMP/early-success.csv" || true)" \
    'an early workload exit produced a completed-step summary'
assert_restored_once
reset_machine

printf 'Test 32: a report needs coverage across the final two minutes\n'
write_report "$TMP/covered.csv" 55 64.5
awk -F, 'BEGIN { OFS = "," }
    NR == 1 || $2 == "summary" { print }
    $2 == "load" && $3 == 600 { $3 = 599; print; $3 = 600; print }' \
    "$TMP/covered.csv" > "$TMP/missing-history.csv"
assert_contains 'inconclusive' "$(run_bench report "$TMP/missing-history.csv")" \
    'two final readings were presented as sustained performance'
awk -F, '$2 != "load" || $3 <= 500 || $3 >= 540' \
    "$TMP/covered.csv" > "$TMP/gapped-history.csv"
assert_contains 'inconclusive' "$(run_bench report "$TMP/gapped-history.csv")" \
    'a 40-second gap was accepted as continuous sustained measurements'

printf 'Test 33: duplicate sample timestamps make a report inconclusive\n'
write_report "$TMP/covered.csv" 55 64.5
awk -F, '$2 == "load" && $3 == 595 { print } { print }' \
    "$TMP/covered.csv" > "$TMP/duplicate-time.csv"
assert_contains 'inconclusive' "$(run_bench report "$TMP/duplicate-time.csv")" \
    'duplicate timestamps were accepted as continuous sustained measurements'

reset_machine
for signal_name in SIGINT SIGHUP; do
    printf 'Test 34: %s with stderr piped into a reader that dies still restores and cleans up\n' "$signal_name"
    reset_machine
    python3 - "$BENCH_CLI" "$TMP" "$signal_name" "${BENCH_ENV[@]}" <<'PY'
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time

bench, root, signal_name, *environment = sys.argv[1:]
env = os.environ | dict(item.split("=", 1) for item in environment)
root = Path(root)
leader_file = root / f"pipe-{signal_name}.leader"
workload = f"printf '%s\\n' \"$$\" > {shlex.quote(str(leader_file))}; sleep 300"
run = [bench, "run", "--ladder", "stapm", "--from", "65", "--to", "65",
       "--workload-cmd", workload, "--soak", "30", "--cool", "0", "--interval", "1",
       "--out", str(root / f"pipe-{signal_name}.csv")]
pipeline = " ".join(shlex.quote(arg) for arg in run) + " 2>&1 | cat >/dev/null"


def restore_default_signals():
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGPIPE):
        signal.signal(number, signal.SIG_DFL)


process = subprocess.Popen(
    ["bash", "-c", pipeline], env=env, start_new_session=True,
    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    preexec_fn=restore_default_signals,
)
group = process.pid
try:
    deadline = time.monotonic() + 15
    while not (leader_file.exists() and leader_file.stat().st_size):
        if process.poll() is not None or time.monotonic() >= deadline:
            raise AssertionError(f"{signal_name}: workload did not start")
        time.sleep(0.02)
    os.killpg(group, getattr(signal, signal_name))
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        process.poll()
        try:
            os.killpg(group, 0)
        except ProcessLookupError:
            break
        time.sleep(0.05)
    else:
        raise AssertionError(f"{signal_name}: the run did not finish")
finally:
    process.poll()
    try:
        os.killpg(group, signal.SIGKILL)
    except ProcessLookupError:
        pass
PY
    assert_restored_once
done
reset_machine

printf 'Test 35: a --to off the step grid is refused, not silently skipped\n'
output="$(run_bench run --ladder stapm --from 65 --to 100 --step 10 --dry-run --out "$TMP/grid.csv" 2>&1 || true)"
assert_contains '--to 100 is not on the ladder from 65 by 10; use --to 95 or 105' "$output" \
    'an off-grid --to was not refused with the nearest grid values'
refute_contains 'DRY-RUN' "$output" 'an off-grid ladder still printed a plan'
assert_eq '' "$(<"$LOG")" 'an off-grid ladder invoked a helper'
reset_machine

printf 'Test 36: run refuses an interval or soak the report would call inconclusive\n'
assert_fails 'run accepted a 31 s interval' short_run "$TMP/interval.csv" --interval 31
untested_bench() {
    env "${BENCH_ENV[@]}" LEGION_POWERBENCH_TESTING=0 "$BENCH_CLI" "$@"
}
output="$(untested_bench run --ladder stapm --from 65 --to 65 --soak 119 --dry-run --out "$TMP/soak.csv" 2>&1 || true)"
assert_contains '--soak must be 120..86400' "$output" 'run accepted a soak shorter than the report window'
output="$(untested_bench run --ladder stapm --from 65 --to 65 --soak 120 --dry-run --out "$TMP/soak.csv" 2>&1 || true)"
refute_contains '--soak must be' "$output" 'run refused a 120 s soak'
reset_machine

printf 'Test 37: a failing GPU load is named and its own log is shown\n'
cat > "$TMP/failing-vkmark" <<'EOF_FAKE'
#!/usr/bin/env bash
printf 'vkmark: no Vulkan device was found\n' >&2
exit 3
EOF_FAKE
chmod +x "$TMP/failing-vkmark"
LEGION_BENCH_ENV=(LEGION_POWERBENCH_VKMARK_BIN="$TMP/failing-vkmark"
    LEGION_POWERBENCH_STRESS_NG_BIN="$FAKEBIN/stress-ng")
output="$(run_bench run --ladder stapm --from 65 --to 65 --workload crossload \
    --soak 5 --cool 0 --interval 1 --out "$TMP/gpu-fail.csv" 2>&1 || true)"
assert_contains 'vkmark: no Vulkan device was found' "$output" "the GPU load's error was discarded"
assert_contains 'The GPU workload ended before the measurement finished (exit 3)' "$output" \
    'the failing load was not named'
assert_restored_once
reset_machine

printf 'Test 38: every load runs under timeout, so a SIGKILLed harness cannot strand it\n'
# shellcheck disable=SC2016
printf -v wrapper_probe 'tr "\\0" " " < /proc/$(ps -o ppid= -p $PPID | tr -d " ")/cmdline > %q; sleep 300' \
    "$TMP/load-wrapper"
short_run "$TMP/wrapped.csv" --workload-cmd "$wrapper_probe" >/dev/null 2>&1
assert_match "$(<"$TMP/load-wrapper")" 'timeout -k 10 61 bash -c *' \
    'the load is not wrapped in a timeout of soak plus 60 seconds'
assert_restored_once
reset_machine

printf 'Test 39: without turbostat each step renews sudo, and the run says why\n'
cat > "$TMP/logging-sudo" <<EOF_FAKE
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $(printf '%q' "$TMP/sudo.log")
while [[ "\${1:-}" == -* ]]; do shift; done
exec "\$@"
EOF_FAKE
chmod +x "$TMP/logging-sudo"
: > "$TMP/sudo.log"
LEGION_BENCH_ENV=(LEGION_FAKE_NO_TURBOSTAT=1 LEGION_POWERBENCH_SUDO_BIN="$TMP/logging-sudo")
output="$(run_bench run --ladder stapm --from 65 --to 75 --workload none \
    --soak 2 --cool 0 --interval 1 --out "$TMP/sudo.csv" 2>&1)"
assert_contains "renewing it with 'sudo -n -v'" "$output" 'a run without turbostat did not warn'
assert_eq '2' "$(grep -cx -- '-v' "$TMP/sudo.log" || true)" 'sudo -v did not run once before each step'
[[ "$(grep -cx -- '-n -v' "$TMP/sudo.log" || true)" -ge 4 ]] || {
    printf 'FAIL: the sudo credential was not renewed during each step\n%s\n' "$(<"$TMP/sudo.log")" >&2
    exit 1
}
reset_machine
: > "$TMP/sudo.log"
LEGION_BENCH_ENV=(LEGION_POWERBENCH_SUDO_BIN="$TMP/logging-sudo")
output="$(short_run "$TMP/sudo-turbostat.csv" 2>&1)"
refute_contains "sudo -n -v" "$output" 'a run with turbostat warned about sudo'
assert_eq '0' "$(grep -cx -- '-n -v' "$TMP/sudo.log" || true)" 'turbostat already renews sudo'
reset_machine

printf 'Test 40: --no-gpu never runs nvidia-smi\n'
cat > "$TMP/counting-nvidia-smi" <<EOF_FAKE
#!/usr/bin/env bash
printf 'called\n' >> $(printf '%q' "$TMP/nvidia-smi.log")
exec $(printf '%q' "$FAKEBIN/nvidia-smi") "\$@"
EOF_FAKE
chmod +x "$TMP/counting-nvidia-smi"
LEGION_BENCH_ENV=(LEGION_POWERBENCH_NVIDIA_SMI_BIN="$TMP/counting-nvidia-smi")
run_bench sample --duration 2 --interval 1 --no-gpu --out "$TMP/no-gpu.csv" >/dev/null 2>&1
[[ ! -e "$TMP/nvidia-smi.log" ]] || { printf 'FAIL: --no-gpu still ran nvidia-smi\n' >&2; exit 1; }
assert_eq ',,,' "$(awk -F, 'NR == 2 { print $14 "," $15 "," $16 "," $17 }' "$TMP/no-gpu.csv")" \
    '--no-gpu still recorded GPU telemetry'
assert_eq '19:' "$(awk -F, 'NR == 2 { print NF ":" $19 }' "$TMP/no-gpu.csv")" \
    '--no-gpu still recorded a GPU clock'
run_bench sample --duration 1 --interval 1 --out "$TMP/gpu.csv" >/dev/null 2>&1
assert_file_contains 'called' "$TMP/nvidia-smi.log" 'the counting nvidia-smi was never reached'
short_run "$TMP/no-gpu-run.csv" --no-gpu >/dev/null 2>&1
assert_eq ',,,' "$(awk -F, '$2 == "load" { print $14 "," $15 "," $16 "," $17; exit }' "$TMP/no-gpu-run.csv")" \
    'run --no-gpu still recorded GPU telemetry'
assert_eq '19:' "$(awk -F, '$2 == "load" { print NF ":" $19; exit }' "$TMP/no-gpu-run.csv")" \
    'run --no-gpu still recorded a GPU clock'
reset_machine

printf 'Test 41: an exported LEGION_POWERCTL_* variable is refused, since sudo would drop it\n'
LEGION_BENCH_ENV=(LEGION_POWERCTL_ETC_DIR="$TMP/elsewhere")
assert_contains 'Unset LEGION_POWERCTL_ETC_DIR' "$(run_bench doctor 2>&1 || true)" \
    'doctor read a machine the sudo writes would not see'
assert_contains 'Unset LEGION_POWERCTL_ETC_DIR' "$(short_run "$TMP/env.csv" --dry-run 2>&1 || true)" \
    'run read a machine the sudo writes would not see'
assert_eq '' "$(<"$LOG")" 'a refused environment still invoked a helper'
LEGION_BENCH_ENV=(LEGION_POWERCTL_GUI_SCHEME=desktop)
refute_contains 'Unset' "$(run_bench doctor 2>&1 || true)" \
    'the GUI scheme the docs recommend was refused although the CLI never reads it'
LEGION_BENCH_ENV=()
reset_machine

printf 'Test 42: without TESTING the ryzenadj and CLI overrides are never executed\n'
mkdir -p "$TMP/planted"
for planted in ryzenadj legion-powerctl; do
    # shellcheck disable=SC2016
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$0" >> %q\nexit 1\n' "$TMP/planted.log" > "$TMP/planted/$planted"
    chmod +x "$TMP/planted/$planted"
done
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/planted/sudo"
chmod +x "$TMP/planted/sudo"
env "${BENCH_ENV[@]}" LEGION_POWERBENCH_TESTING=0 LEGION_FAKE_NO_TURBOSTAT=1 \
    LEGION_POWERBENCH_RYZENADJ_BIN="$TMP/planted/ryzenadj" \
    LEGION_POWERBENCH_CLI_BIN="$TMP/planted/legion-powerctl" \
    PATH="$TMP/planted:$PATH" "$BENCH_CLI" doctor >/dev/null 2>&1 || true
[[ ! -e "$TMP/planted.log" ]] || {
    printf 'FAIL: powerbench ran a planted binary without TESTING:\n%s\n' "$(<"$TMP/planted.log")" >&2
    exit 1
}
env "${BENCH_ENV[@]}" LEGION_FAKE_NO_TURBOSTAT=1 LEGION_POWERBENCH_RYZENADJ_BIN="$TMP/planted/ryzenadj" \
    "$BENCH_CLI" doctor >/dev/null 2>&1 || true
assert_file_contains "$TMP/planted/ryzenadj" "$TMP/planted.log" 'TESTING no longer reaches the ryzenadj override'
reset_machine

printf 'Test 43: the scratch profile is always powerbench-*, and only TESTING may name it\n'
LEGION_BENCH_ENV=(LEGION_POWERBENCH_PROFILE_NAME=mybench)
output="$(short_run "$TMP/mybench.csv" --dry-run 2>&1 || true)"
assert_contains 'Invalid scratch profile name' "$output" 'a scratch name without the powerbench- prefix was accepted'
assert_eq '' "$(<"$LOG")" 'a refused scratch name still invoked a helper'
output="$(env "${BENCH_ENV[@]}" LEGION_POWERBENCH_TESTING=0 LEGION_POWERBENCH_PROFILE_NAME='not a name' \
    PATH="$TMP/planted:$PATH" "$BENCH_CLI" run --ladder stapm --from 65 --to 65 --workload none \
    --soak 120 --cool 0 --interval 1 --out "$TMP/untested-name.csv" --dry-run 2>&1 || true)"
refute_contains 'Invalid scratch profile name' "$output" 'the scratch-name override was honoured without TESTING'
reset_machine

printf 'Test 44: a running profile with a dot in its name can be restored\n'
cp "$PROFILES/balanced-plus.conf" "$PROFILES/v1.2.conf"
sed -i 's/^PROFILE=.*/PROFILE=v1.2/' "$STATE/last-apply.env"
output="$(short_run "$TMP/dotted.csv" --dry-run 2>&1)" || {
    printf 'FAIL: a running profile named v1.2 was not restorable\n%s\n' "$output" >&2
    exit 1
}
refute_contains 'Cannot restore' "$output" 'a running profile named v1.2 was not restorable'
rm -f "$PROFILES/v1.2.conf"
reset_machine

printf 'Test 45: without TESTING the sudo, turbostat and nvidia-smi overrides are never executed\n'
mkdir -p "$TMP/override" "$TMP/pathbin"
for name in sudo turbostat nvidia-smi; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q >> %q\nexit 1\n' "$name" "$TMP/override.log" > "$TMP/override/$name"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/pathbin/$name"
done
chmod +x "$TMP/override"/* "$TMP/pathbin"/*
env "${BENCH_ENV[@]}" LEGION_POWERBENCH_TESTING=0 \
    LEGION_POWERBENCH_SUDO_BIN="$TMP/override/sudo" \
    LEGION_POWERBENCH_TURBOSTAT_BIN="$TMP/override/turbostat" \
    LEGION_POWERBENCH_NVIDIA_SMI_BIN="$TMP/override/nvidia-smi" \
    PATH="$TMP/pathbin:$PATH" "$BENCH_CLI" doctor >/dev/null 2>&1 || true
[[ ! -e "$TMP/override.log" ]] || {
    printf 'FAIL: powerbench ran an override without TESTING:\n%s\n' "$(<"$TMP/override.log")" >&2
    exit 1
}
env "${BENCH_ENV[@]}" LEGION_POWERBENCH_SUDO_BIN="$TMP/override/sudo" "$BENCH_CLI" doctor >/dev/null 2>&1 || true
assert_file_contains 'sudo' "$TMP/override.log" 'TESTING no longer reaches the sudo override'
reset_machine

printf 'Test 46: sampling records the graphics clock last and drops implausible GPU readings\n'
run_bench sample --duration 1 --interval 1 --out "$TMP/gpu-clock.csv" >/dev/null 2>&1
assert_eq "$CSV_HEADER" "$(head -n1 "$TMP/gpu-clock.csv")" 'the CSV header lacks the graphics clock'
assert_eq '19:140.5,175.0,72,98,,2610' \
    "$(awk -F, 'NR == 2 { print NF ":" $14 "," $15 "," $16 "," $17 "," $18 "," $19 }' "$TMP/gpu-clock.csv")" \
    'the graphics clock was not recorded as the 19th field'
LEGION_BENCH_ENV=(LEGION_FAKE_GPU_W=749.67 LEGION_FAKE_GPU_UTIL=101 LEGION_FAKE_GPU_CLOCK_MHZ='[N/A]')
run_bench sample --duration 1 --interval 1 --out "$TMP/gpu-implausible.csv" >/dev/null 2>&1
assert_eq '19:,175.0,72,,,' \
    "$(awk -F, 'NR == 2 { print NF ":" $14 "," $15 "," $16 "," $17 "," $18 "," $19 }' "$TMP/gpu-implausible.csv")" \
    'an implausible GPU power, utilization or clock was stored'
LEGION_BENCH_ENV=(LEGION_FAKE_GPU_LIMIT_W='[Not Supported]' LEGION_FAKE_GPU_TEMP_C=151 LEGION_FAKE_GPU_CLOCK_MHZ=5001)
run_bench sample --duration 1 --interval 1 --out "$TMP/gpu-unsupported.csv" >/dev/null 2>&1
assert_eq '19:140.5,,,98,,' \
    "$(awk -F, 'NR == 2 { print NF ":" $14 "," $15 "," $16 "," $17 "," $18 "," $19 }' "$TMP/gpu-unsupported.csv")" \
    'an unsupported limit or an out-of-range temperature or clock was stored'
LEGION_BENCH_ENV=(LEGION_FAKE_GPU_LIMIT_W=400.5)
run_bench sample --duration 1 --interval 1 --out "$TMP/gpu-limit-bound.csv" >/dev/null 2>&1
assert_eq '19:140.5,,72,98,,2610' \
    "$(awk -F, 'NR == 2 { print NF ":" $14 "," $15 "," $16 "," $17 "," $18 "," $19 }' "$TMP/gpu-limit-bound.csv")" \
    'a GPU power limit over 400 W was stored'
reset_machine

printf 'Test 47: a saturated GPU with flat throughput is GPU-bound, with a GPU table\n'
write_gpu_report "$TMP/gpu-bound.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 138.2 175.0 98 1205.3
output="$(run_bench report "$TMP/gpu-bound.csv")"
assert_eq 'GPU-bound: raising CPU limits from 65W/85C to 85W/85C gained 0.4% throughput (1200.5 to 1205.3) and cost 6.5 C Tctl (70.0 to 76.5 C); GPU power 140.5 to 138.2 W.' \
    "$(gpu_verdict_line "$output")" 'a saturated GPU with flat throughput was not called GPU-bound'
assert_contains $'\nGPU (same window)\nSTEP           GPU_W   LIMIT_W UTIL    GPU_C   GPU_MHZ\nstapm-65       140.5   175.0   98      72      2100' \
    "$output" 'the GPU table is missing or misformatted'
assert_contains 'stapm-85       138.2   175.0   98      72      2100' "$output" 'the second GPU table row is wrong'
assert_contains '  stapm-65       power limited by your own cap' "$output" 'the CPU verdict changed'
assert_contains 'section 6 the stop rules, section 7 the GPU verdict.' "$output" 'the closing pointer does not name the GPU verdict'
awk -F, -v OFS=, '$1 == "stapm-65" && $2 == "load" && $3 == 590 { $16 = "151" }
    $1 == "stapm-65" && $2 == "load" && $3 == 595 { $19 = "5001" } { print }' \
    "$TMP/gpu-bound.csv" > "$TMP/gpu-out-of-bound.csv"
assert_contains 'stapm-65       140.5   175.0   98      72      2100' "$(run_bench report "$TMP/gpu-out-of-bound.csv")" \
    'the report averaged a GPU temperature over 150 C or a clock over 5000 MHz'

printf 'Test 48: a throughput drop under a saturated GPU says lost\n'
write_gpu_report "$TMP/gpu-lost.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 138.2 175.0 98 1190.0
output="$(gpu_verdict_line "$(run_bench report "$TMP/gpu-lost.csv")")"
assert_contains 'GPU-bound: raising CPU limits from 65W/85C to 85W/85C lost 0.9% throughput (1200.5 to 1190.0)' \
    "$output" 'a throughput loss was not reported as lost'

printf 'Test 49: a throughput gain at or above the stop rule is not GPU-bound\n'
write_gpu_report "$TMP/gpu-gain.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 138.2 175.0 98 1260.5
assert_eq 'not GPU-bound: the GPU stayed saturated, yet raising CPU limits from 65W/85C to 85W/85C gained 5.0% throughput (1200.5 to 1260.5) and cost 6.5 C Tctl (70.0 to 76.5 C).' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-gain.csv")")" 'a CPU-limited gain was called GPU-bound'
write_gpu_report "$TMP/gpu-gain-edge.csv" "$CSV_HEADER" 140.5 175.0 98 100 138.2 175.0 98 102
assert_eq 'not GPU-bound: the GPU stayed saturated, yet raising CPU limits from 65W/85C to 85W/85C gained 2.0% throughput (100 to 102) and cost 6.5 C Tctl (70.0 to 76.5 C).' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-gain-edge.csv")")" 'a gain exactly at the stop rule was called GPU-bound'

printf 'Test 50: GPU headroom at any step is not GPU-bound\n'
write_gpu_report "$TMP/gpu-headroom.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 90.0 175.0 60 1205.3
assert_eq 'not GPU-bound: the GPU had headroom at stapm-85 (60% busy, 90.0 of 175.0 W).' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-headroom.csv")")" 'an unsaturated GPU was called GPU-bound'
write_gpu_report "$TMP/gpu-pinned.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 173.0 175.0 50 1205.3
assert_eq 'GPU-bound: raising CPU limits from 65W/85C to 85W/85C gained 0.4% throughput (1200.5 to 1205.3) and cost 6.5 C Tctl (70.0 to 76.5 C); GPU power 140.5 to 173.0 W.' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-pinned.csv")")" 'a GPU pinned at its power limit was not saturated'
write_gpu_report "$TMP/gpu-near-busy.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 140.5 175.0 94.6 1205.3
assert_eq 'not GPU-bound: the GPU had headroom at stapm-85 (94% busy, 140.5 of 175.0 W).' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-near-busy.csv")")" 'the headroom line rounded the busy figure up to the threshold'

printf 'Test 51: without throughput a saturated GPU is GPU-bound by telemetry only\n'
write_gpu_report "$TMP/gpu-telemetry.csv" "$CSV_HEADER" 140.5 175.0 98 '' 138.2 175.0 98 ''
assert_eq 'GPU-bound by telemetry: the GPU stayed saturated from 65W/85C to 85W/85C; raising CPU limits cost 6.5 C Tctl (70.0 to 76.5 C) and moved GPU power from 140.5 to 138.2 W. No throughput was recorded, so the FPS or score gain is unmeasured; record it as docs/TUNING.md section 10 describes.' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-telemetry.csv")")" 'a run without throughput claimed a measured gain'
write_gpu_report "$TMP/gpu-zero.csv" "$CSV_HEADER" 140.5 175.0 98 0 138.2 175.0 98 1205.3
assert_exit 0 'a zero first throughput failed the report' run_bench report "$TMP/gpu-zero.csv"
assert_contains 'GPU-bound by telemetry: the GPU stayed saturated from 65W/85C to 85W/85C;' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-zero.csv")")" 'a zero first throughput was used as a baseline'
awk -F, 'BEGIN { OFS = "," } $1 == "stapm-85" { $8 = "63.5" } { print }' \
    "$TMP/gpu-telemetry.csv" > "$TMP/gpu-cooler.csv"
assert_contains 'raising CPU limits saved 6.5 C Tctl (70.0 to 63.5 C) and moved GPU power' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-cooler.csv")")" 'a lower Tctl was not reported as saved'

printf 'Test 52: a moving GPU power limit is inconclusive\n'
write_gpu_report "$TMP/gpu-moved.csv" "$CSV_HEADER" 140.5 175.0 98 1200.5 138.2 150.0 98 1205.3
assert_eq 'inconclusive: the enforced GPU power limit moved between 150.0 W at stapm-85 and 175.0 W at stapm-65, so CPU and GPU effects cannot be separated.' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-moved.csv")")" 'a moving GPU limit produced a GPU verdict'

printf 'Test 53: no GPU data, or one usable step, gives no GPU-bound verdict\n'
write_gpu_report "$TMP/gpu-none.csv" "$CSV_HEADER" '' '' '' 1200.5 '' '' '' 1205.3
output="$(run_bench report "$TMP/gpu-none.csv")"
assert_eq 'no GPU telemetry in this file.' "$(gpu_verdict_line "$output")" 'blank GPU cells produced a GPU verdict'
refute_contains 'GPU (same window)' "$output" 'a GPU table was printed without GPU telemetry'
write_report "$TMP/gpu-one.csv" 55 64.5
assert_eq 'inconclusive: a GPU-bound verdict needs two completed steps with full GPU telemetry; this file has 1.' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-one.csv")")" 'one step produced a GPU verdict'

printf 'Test 54: a 0.3.0 CSV keeps its CPU report and gets a GPU verdict\n'
write_gpu_report "$TMP/gpu-v1.csv" "$CSV_HEADER_V1" 140.5 175.0 98 1200.5 138.2 175.0 98 1205.3
assert_eq '18' "$(awk -F, 'NR > 1 && NF != 18 { print NF; exit } END { if (NR > 1) print 18 }' "$TMP/gpu-v1.csv" | head -n1)" \
    'the 0.3.0 fixture does not have 18 fields'
output_v1="$(run_bench report "$TMP/gpu-v1.csv")"
output="$(run_bench report "$TMP/gpu-bound.csv")"
assert_eq "$(sed '/^GPU (same window)$/,$d' <<<"$output")" "$(sed '/^GPU (same window)$/,$d' <<<"$output_v1")" \
    'the 0.3.0 CSV produced a different CPU report'
assert_eq "$(gpu_verdict_line "$output")" "$(gpu_verdict_line "$output_v1")" \
    'the 0.3.0 CSV produced a different GPU verdict'
assert_contains 'stapm-65       140.5   175.0   98      72      -' "$output_v1" \
    'a 0.3.0 CSV showed a graphics clock it does not have'
awk -F, 'BEGIN { OFS = "," } $1 == "stapm-85" && $2 == "load" && $3 == 590 { $0 = $0 ",2100" } { print }' \
    "$TMP/gpu-v1.csv" > "$TMP/gpu-v1-wide.csv"
output="$(run_bench report "$TMP/gpu-v1-wide.csv")"
assert_contains '  stapm-85       inconclusive' "$output" 'a 19-field row under the 0.3.0 header was accepted'
assert_contains 'this file has 1.' "$(gpu_verdict_line "$output")" \
    'a 19-field row under the 0.3.0 header counted for the GPU verdict'

printf 'Test 55: an implausible, incomplete or malformed step is not GPU-usable\n'
# Each case is "label|awk program" applied to the GPU-bound ladder; s is the second step.
# shellcheck disable=SC2016
gpu_unusable_cases=(
    'a 749.67 W reading|$1 == s && $2 == "load" && $3 == 590 { $14 = "749.67" } { print }'
    'a blank GPU limit|$1 == s && $2 == "load" && $3 == 590 { $15 = "" } { print }'
    'an [N/A] utilization|$1 == s && $2 == "load" && $3 == 590 { $17 = "[N/A]" } { print }'
    'a utilization over 100|$1 == s && $2 == "load" && $3 == 590 { $17 = "101" } { print }'
    'a blank Tctl|$1 == s && $2 == "load" && $3 == 590 { $8 = "" } { print }'
    'a summary with an extra field|$1 == s && $2 == "summary" { $0 = $0 ",x" } { print }'
    'a duplicated summary|{ print } $1 == s && $2 == "summary" { print }'
    'a timestamp that went back|$1 == s && $2 == "load" && $3 == 300 { $3 = 290 } { print }'
    'a 50 s gap in the window|!($1 == s && $2 == "load" && $3 >= 545 && $3 <= 585)'
    'a last sample 40 s before the summary|!($1 == s && $2 == "load" && $3 > 560)'
    'a step stopped after 100 s|$1 == s && $2 == "load" && $3 > 100 { next } $1 == s && $2 == "summary" { $3 = 100 } { print }'
)
for gpu_case in "${gpu_unusable_cases[@]}"; do
    awk -F, -v OFS=, -v s=stapm-85 "${gpu_case#*|}" "$TMP/gpu-bound.csv" > "$TMP/gpu-unusable.csv"
    assert_eq 'inconclusive: a GPU-bound verdict needs two completed steps with full GPU telemetry; this file has 1.' \
        "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-unusable.csv")")" \
        "${gpu_case%%|*} counted for the GPU verdict"
done

printf 'Test 56: the GPU busy threshold is validated\n'
LEGION_BENCH_ENV=(LEGION_POWERBENCH_GPU_BUSY_PCT=101)
output="$(run_bench report "$TMP/gpu-bound.csv" 2>&1 || true)"
assert_contains 'ERROR: LEGION_POWERBENCH_GPU_BUSY_PCT must be at most 100.' "$output" \
    'a busy threshold over 100 was accepted'
assert_exit 1 'a busy threshold over 100 did not exit 1' run_bench report "$TMP/gpu-bound.csv"
LEGION_BENCH_ENV=(LEGION_POWERBENCH_GPU_BUSY_PCT=high)
assert_contains 'Report thresholds must be nonnegative numbers.' "$(run_bench report "$TMP/gpu-bound.csv" 2>&1 || true)" \
    'a non-numeric busy threshold was accepted'
LEGION_BENCH_ENV=(LEGION_POWERBENCH_GPU_BUSY_PCT=99)
assert_eq 'not GPU-bound: the GPU had headroom at stapm-65 (98% busy, 140.5 of 175.0 W).' \
    "$(gpu_verdict_line "$(run_bench report "$TMP/gpu-bound.csv")")" 'the busy threshold was not honoured'
reset_machine

printf 'Test 57: a restoration profile with GPU limits dry-runs without passing them on\n'
printf 'GPU_POWER_LIMIT=150\nGPU_CLOCK_MAX=2400\n' | tee -a "$PROFILES/balanced-plus.conf" >> "$STATE/last-apply.env"
output="$(short_run "$TMP/gpu-profile.csv" --dry-run 2>&1)" || {
    printf 'FAIL: a restoration profile with GPU limits was not restorable\n%s\n' "$output" >&2
    exit 1
}
assert_contains 'DRY-RUN:' "$output" 'the dry run printed no plan'
refute_contains '--gpu-' "$output" 'the scratch step passes a GPU flag'
assert_eq '' "$(<"$LOG")" 'the dry run invoked a helper'
reset_machine

printf 'Test 58: a live ladder keeps the GPU out of the scratch profile and the steps\n'
printf 'GPU_POWER_LIMIT=150\nGPU_CLOCK_MAX=2400\n' | tee -a "$PROFILES/balanced-plus.conf" >> "$STATE/last-apply.env"
printf -v gpu_probe 'cp %q/powerbench-*.conf %q && cp %q %q && sleep 300' \
    "$PROFILES" "$TMP/gpu-scratch.conf" "$LOG" "$TMP/gpu-ladder.log"
short_run "$TMP/gpu-live.csv" --workload-cmd "$gpu_probe" >/dev/null 2>&1
assert_file_contains 'STAPM_W=65' "$TMP/gpu-scratch.conf" 'the scratch profile was not captured'
assert_eq '' "$(grep -E '^GPU_(POWER_LIMIT|CLOCK_MAX)=.' "$TMP/gpu-scratch.conf" || true)" \
    'the scratch profile carries a GPU limit'
assert_file_contains 'ryzenadj --stapm-limit=65000 --slow-limit=70000 --fast-limit=80000 --tctl-temp=85' \
    "$TMP/gpu-ladder.log" 'the command log was not captured after the ladder step applied'
assert_eq '' "$(grep -E '^nvidia-smi .*(-pl|-lgc|-rgc)( |$)' "$TMP/gpu-ladder.log" || true)" \
    'a ladder step wrote GPU state'
assert_restored_once
rm -f "$STATE/gpu-limits.env" "$FAKE_ROOT/nvidia-state"
reset_machine

printf 'Test 59: a GPU-neutral profile stays restorable with or without GPU keys in its record\n'
output="$(short_run "$TMP/gpu-neutral.csv" --dry-run 2>&1)"
refute_contains 'Cannot restore' "$output" 'a record without GPU keys was refused'
printf 'GPU_POWER_LIMIT=\nGPU_CLOCK_MAX=\n' >> "$STATE/last-apply.env"
output="$(short_run "$TMP/gpu-neutral.csv" --dry-run 2>&1)"
refute_contains 'Cannot restore' "$output" 'a record with empty GPU keys was refused'
reset_machine

printf 'Test 60: GPU limits changed since the apply, or invalid in the record, are refused\n'
printf 'GPU_POWER_LIMIT=150\n' >> "$PROFILES/balanced-plus.conf"
output="$(short_run "$TMP/gpu-changed.csv" 2>&1 || true)"
assert_contains 'Cannot restore: restoration profile changed since it was applied; apply it again first' "$output" \
    'a profile whose GPU limit is not in its record was accepted'
assert_fails 'a dry run accepted a profile whose GPU limit is not in its record' short_run "$TMP/gpu-changed.csv" --dry-run
assert_eq '' "$(<"$LOG")" 'a refused GPU change still invoked a helper'
[[ ! -e "$TMP/gpu-changed.csv" ]] || { printf 'FAIL: a refused run created output\n' >&2; exit 1; }
reset_machine
printf 'GPU_CLOCK_MAX=2400\n' >> "$STATE/last-apply.env"
assert_contains 'Cannot restore: restoration profile changed since it was applied; apply it again first' \
    "$(short_run "$TMP/gpu-changed.csv" --dry-run 2>&1 || true)" 'a record GPU clock the profile lacks was accepted'
reset_machine
printf 'GPU_POWER_LIMIT=15O\n' >> "$STATE/last-apply.env"
assert_contains 'Cannot restore: invalid GPU limits' "$(short_run "$TMP/gpu-changed.csv" --dry-run 2>&1 || true)" \
    'an invalid record GPU limit was accepted'
assert_eq '' "$(<"$LOG")" 'an invalid GPU record still invoked a helper'
reset_machine

printf 'Test 61: an X3D_MODE changed since the apply is refused, an absent or empty one is not\n'
printf 'X3D_MODE=cache\n' >> "$PROFILES/balanced-plus.conf"
output="$(short_run "$TMP/x3d-changed.csv" 2>&1 || true)"
assert_contains 'Cannot restore: restoration profile changed since it was applied; apply it again first' "$output" \
    'a profile whose X3D_MODE is not in its record was accepted'
assert_fails 'a dry run accepted a profile whose X3D_MODE is not in its record' short_run "$TMP/x3d-changed.csv" --dry-run
assert_eq '' "$(<"$LOG")" 'a refused X3D_MODE change still invoked a helper'
[[ ! -e "$TMP/x3d-changed.csv" ]] || { printf 'FAIL: a refused run created output\n' >&2; exit 1; }
printf 'X3D_MODE=frequency\n' >> "$STATE/last-apply.env"
assert_contains 'Cannot restore: restoration profile changed since it was applied; apply it again first' \
    "$(short_run "$TMP/x3d-changed.csv" --dry-run 2>&1 || true)" 'an X3D_MODE edited from frequency to cache was accepted'
reset_machine
printf 'X3D_MODE=cache\n' | tee -a "$PROFILES/balanced-plus.conf" >> "$STATE/last-apply.env"
output="$(short_run "$TMP/x3d-same.csv" --dry-run 2>&1)" || {
    printf 'FAIL: a restoration profile with an unchanged X3D_MODE was not restorable\n%s\n' "$output" >&2
    exit 1
}
reset_machine
printf 'X3D_MODE=\n' >> "$STATE/last-apply.env"
output="$(short_run "$TMP/x3d-neutral.csv" --dry-run 2>&1)"
refute_contains 'Cannot restore' "$output" 'a record with an empty X3D_MODE was refused'
reset_machine

printf '\nAll legion-powerbench tests passed.\n'
