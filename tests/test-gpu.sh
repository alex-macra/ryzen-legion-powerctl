#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

# The NVIDIA GPU limits: GPU_POWER_LIMIT and GPU_CLOCK_MAX against the fake nvidia-smi.

# shellcheck disable=SC1090,SC2016,SC2030,SC2031,SC2034,SC2317,SC2329

set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SUITE_TMP="$(mktemp -d)"
trap 'rm -rf "$SUITE_TMP"' EXIT

# shellcheck source=tests/lib.sh
source "$ROOT_DIR/tests/lib.sh"

CASE_NUMBER=0
FAILED=()
FILTER="${1:-}"
GPU_NAME='NVIDIA GeForce RTX 5080 Laptop GPU'
BUS='00000000:01:00.0'

run_case() {
    local fn="$1" description="$2" rc=0
    CASE_NUMBER=$((CASE_NUMBER + 1))
    [[ -z "$FILTER" || "$fn" == *"$FILTER"* ]] || return 0
    printf 'Test G%d: %s\n' "$CASE_NUMBER" "$description"
    set +e
    (
        set -Eeuo pipefail
        FAKE_ROOT_DIR="$SUITE_TMP/case$CASE_NUMBER"
        mkdir -p "$FAKE_ROOT_DIR"
        # shellcheck source=tests/fixtures/make-fake-root.sh
        source "$ROOT_DIR/tests/fixtures/make-fake-root.sh" "$FAKE_ROOT_DIR"
        CALLS="$FAKE_ROOT_DIR/nvidia-smi.calls"
        RECORD="$STATE/gpu-limits.env"
        "$fn"
    )
    rc=$?
    set -e
    if (( rc != 0 )); then
        printf 'FAILED: Test G%d (%s) exited %d\n\n' "$CASE_NUMBER" "$fn" "$rc" >&2
        FAILED+=("G$CASE_NUMBER $fn")
    fi
}

skip_or_fail() {
    if [[ -n "${CI:-}" ]]; then
        printf 'FAIL: %s, so CI cannot run this case\n' "$1" >&2
        exit 1
    fi
    printf '  (skipped: %s)\n' "$1"
}

gpu_profile() {
    run_cli configure "$1" --stapm 50 --slow 55 --fast 60 --temp 80 \
        --gpu-power-limit "$2" --gpu-clock-max "$3" >/dev/null
}

gpu_writes() {
    grep -E '^nvidia-smi .*(-pl|-lgc|-rgc)( |$)' "$LOG" || true
}

calls_text() {
    [[ ! -e "$CALLS" ]] || cat "$CALLS"
}

state_value() {
    sed -n "s/^$1=//p" "$2" 2>/dev/null | head -n1
}

applied() {
    printf '%s/%s' "$(state_value GPU_POWER_APPLIED "$STATE/last-apply.env")" \
        "$(state_value GPU_CLOCK_APPLIED "$STATE/last-apply.env")"
}

apply_out() {
    APPLY_RC=0
    APPLY_OUT="$(run_cli "$@" 2>&1)" || APPLY_RC=$?
}

write_record() {
    printf 'BUS_ID=%s\nPOWER_LIMIT_W=150\nPOWER_LIMIT_PRIOR_W=175.00\nCLOCK_MAX_MHZ=1800\nSET_AT=2026-12-01T10:00:00+02:00\n' \
        "$BUS" > "$RECORD"
}

doctor_row() {
    local report rc=0
    report="$(run_cli "${@:-doctor}" 2>&1)" || rc=$?
    grep -E '^(OK|WARN|FAIL) +GPU-limits ' <<<"$report" || true
}

# wrap_nvidia_smi NAME LINE: a wrapper that runs LINE first, then hands over to the fake.
wrap_nvidia_smi() {
    printf '#!/usr/bin/env bash\n%s\nexec %q "$@"\n' "$2" "$FAKEBIN/nvidia-smi" > "$FAKE_ROOT_DIR/$1"
    chmod +x "$FAKE_ROOT_DIR/$1"
    printf '%s' "$FAKE_ROOT_DIR/$1"
}

# break_record_on NAME FLAG [EXIT]: a wrapper that runs the fake for a FLAG write, then
# swaps the record for a symlink so the next record write fails; exits EXIT or the fake's.
break_record_on() {
    wrap_nvidia_smi "$1" \
        "if [[ \" \$* \" == *' $2 '* ]]; then rc=0; $(printf '%q' "$FAKEBIN/nvidia-smi") \"\$@\" || rc=\$?; rm -f $(printf '%q' "$RECORD"); ln -s $(printf '%q' "$FAKE_ROOT_DIR/elsewhere.env") $(printf '%q' "$RECORD"); exit ${3:-\$rc}; fi"
}

assert_row() {
    local status="$1" needle="$2" row="$3" message="$4"
    assert_match "$row" "$status *" "$message (row: $row)"
    assert_contains "$needle" "$row" "$message"
}

case_shipped_profiles_apply_with_no_nvidia_smi_call_and_dry_runs_make_none() {
    local file name
    cp "$ROOT_DIR"/profiles/*.conf "$PROFILES/"
    for file in "$ROOT_DIR"/profiles/*.conf; do
        name="${file##*/}"
        name="${name%.conf}"
        rm -f "$CALLS"
        run_cli apply "$name" >/dev/null
        assert_eq '' "$(calls_text)" "applying the shipped '$name' ran nvidia-smi"
        assert_eq 'unchanged/unchanged' "$(applied)" "'$name' recorded a GPU outcome"
    done
    assert_eq '' "$(gpu_writes)" 'a shipped profile wrote the GPU'

    gpu_profile gpu 150 1800
    write_record
    apply_out apply gpu --dry-run
    assert_eq '0' "$APPLY_RC" "a GPU dry run failed: $APPLY_OUT"
    assert_contains 'DRY RUN: would set the NVIDIA GPU power limit to 150 W after checking the driver range' "$APPLY_OUT" \
        'the dry run did not preview the power limit'
    assert_contains 'DRY RUN: would set the NVIDIA GPU clock cap to 1800 MHz after checking the driver range' "$APPLY_OUT" \
        'the dry run did not preview the clock cap'
    apply_out apply quiet --dry-run
    assert_contains 'DRY RUN: would restore the NVIDIA GPU power limit this tool set' "$APPLY_OUT" \
        'the dry run did not preview the power restore'
    assert_contains 'DRY RUN: would restore the NVIDIA GPU clock cap this tool set' "$APPLY_OUT" \
        'the dry run did not preview the clock restore'
    assert_eq '' "$(calls_text)" 'a dry run ran nvidia-smi'
}

case_shipped_profiles_stay_gpu_neutral() {
    assert_eq '' "$(grep -l '^GPU_' "$ROOT_DIR"/profiles/*.conf || true)" 'a shipped profile sets a GPU key'
    assert_eq '' "$(grep -n '^GPU_' "$ROOT_DIR/config/config.conf" || true)" 'config.conf sets a GPU key'
}

case_configure_round_trips_the_gpu_keys_and_refuses_bad_values() {
    local show value out
    gpu_profile gpu 150 1800
    assert_file_contains 'GPU_POWER_LIMIT=150' "$PROFILES/gpu.conf" 'configure did not write GPU_POWER_LIMIT'
    assert_file_contains 'GPU_CLOCK_MAX=1800' "$PROFILES/gpu.conf" 'configure did not write GPU_CLOCK_MAX'
    show="$(run_cli show gpu)"
    assert_contains 'GPU power limit: 150 W' "$show" 'show did not print the power limit'
    assert_contains 'GPU clock max:   1800 MHz' "$show" 'show did not print the clock cap'
    assert_eq $'GPU power limit: 150 W\nGPU clock max:   1800 MHz' "$(sed -n '/^EPP:/{n;p;n;p}' <<<"$show")" \
        'the GPU lines are not the two after EPP'

    run_cli configure gpu --gpu-power-limit '' >/dev/null
    grep -qx 'GPU_POWER_LIMIT=' "$PROFILES/gpu.conf" || assert_eq 'GPU_POWER_LIMIT=' 'missing' 'the cleared key is not written empty'
    assert_contains 'GPU power limit: untouched' "$(run_cli show gpu)" 'a cleared key is not shown untouched'
    assert_contains 'GPU clock max:   untouched' "$(run_cli show quiet)" 'a profile without GPU keys is not untouched'

    for value in 0 1001 abc -5; do
        out="$(run_cli configure bad-power --stapm 50 --slow 55 --fast 60 --temp 80 --gpu-power-limit "$value" 2>&1 || true)"
        assert_contains "GPU_POWER_LIMIT must be empty (leave the GPU untouched) or whole watts from 1 to 1000 (got '$value')." \
            "$out" "GPU_POWER_LIMIT=$value was not refused with the contract text"
        [[ ! -e "$PROFILES/bad-power.conf" ]] || assert_eq 'no file' 'written' "GPU_POWER_LIMIT=$value reached a profile"
    done
    for value in 99 10001 abc -5; do
        out="$(run_cli configure bad-clock --stapm 50 --slow 55 --fast 60 --temp 80 --gpu-clock-max "$value" 2>&1 || true)"
        assert_contains "GPU_CLOCK_MAX must be empty (leave the GPU untouched) or whole MHz from 100 to 10000 (got '$value')." \
            "$out" "GPU_CLOCK_MAX=$value was not refused with the contract text"
        [[ ! -e "$PROFILES/bad-clock.conf" ]] || assert_eq 'no file' 'written' "GPU_CLOCK_MAX=$value reached a profile"
    done
    printf 'STAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\nGPU_POWER_LIMIT=1001\n' > "$PROFILES/hand.conf"
    assert_fails 'a hand-edited GPU_POWER_LIMIT=1001 was accepted' run_cli show hand
    assert_contains '"name":"hand","active":false,"valid":false' "$(run_cli status --json)" \
        'status --json called an out-of-bounds GPU key valid'
}

case_a_gpu_profile_sets_both_limits_and_records_them() {
    gpu_profile gpu 150 1800
    : > "$LOG"
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "the GPU apply failed: $APPLY_OUT"
    assert_eq "nvidia-smi -i $BUS -pl 150"$'\n'"nvidia-smi -i $BUS -lgc 210,1800" "$(gpu_writes)" \
        'the apply did not make exactly the two GPU writes'
    assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'
    assert_contains 'NVIDIA GPU power limit: 150 W (driver range 5-175 W)' "$APPLY_OUT" 'no power limit info line'
    assert_contains 'NVIDIA GPU clock cap: 1800 MHz (driver range 210-3090 MHz)' "$APPLY_OUT" 'no clock cap info line'
    assert_eq 'yes/accepted' "$(applied)" 'the outcomes are not yes and accepted'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'the apply was not ok'
    assert_eq "$BUS" "$(state_value BUS_ID "$RECORD")" 'the record has no bus id'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'the record has no power limit'
    assert_eq '175.00' "$(state_value POWER_LIMIT_PRIOR_W "$RECORD")" 'the record has no prior limit'
    assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'the record has no clock cap'
    assert_eq '644' "$(stat -c %a "$RECORD")" 'the record is not 0644'
    assert_contains '--query-supported-clocks=graphics' "$(calls_text)" 'the clock floor was not queried'

    gpu_profile gpu 120 1800
    : > "$LOG"
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a second GPU apply failed: $APPLY_OUT"
    assert_contains "nvidia-smi -i $BUS -pl 120" "$(gpu_writes)" 'a new value did not replace the recorded one'
    assert_eq '120' "$(state_value POWER_LIMIT_W "$RECORD")" 'the record kept the old power limit'
    assert_eq '175.00' "$(state_value POWER_LIMIT_PRIOR_W "$RECORD")" 'a later set replaced the prior limit'
}

case_a_gpu_neutral_profile_restores_what_was_set_then_makes_no_call() {
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    rm -f "$CALLS"
    : > "$LOG"
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "the restoring apply failed: $APPLY_OUT"
    refute_contains '--query-supported-clocks' "$(calls_text)" 'a restoring apply queried the supported clocks'
    assert_eq "nvidia-smi -i $BUS -pl 80"$'\n'"nvidia-smi -i $BUS -rgc" "$(gpu_writes)" \
        'the restore did not set the driver default and reset the clocks'
    assert_contains 'NVIDIA GPU power limit restored to the driver default 80 W.' "$APPLY_OUT" 'no power restore line'
    assert_contains 'NVIDIA GPU clock cap removed.' "$APPLY_OUT" 'no clock restore line'
    assert_eq 'restored/restored' "$(applied)" 'the outcomes are not restored'
    [[ ! -e "$RECORD" ]] || assert_eq 'removed' 'kept' 'the record outlived the restore'

    rm -f "$CALLS"
    : > "$LOG"
    run_cli apply quiet >/dev/null
    assert_eq '' "$(calls_text)" 'a GPU-neutral apply with nothing to restore ran nvidia-smi'
    assert_eq 'unchanged/unchanged' "$(applied)" 'the third apply recorded a GPU outcome'

    gpu_profile gpu 150 ''
    rm -f "$CALLS"
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a power-only apply failed: $APPLY_OUT"
    assert_eq 'yes/unchanged' "$(applied)" 'a power-only apply recorded a clock outcome'
    refute_contains '--query-supported-clocks' "$(calls_text)" 'a power-only apply queried the supported clocks'
    run_cli apply quiet >/dev/null

    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_DEFAULT_W='[N/A]')
    : > "$LOG"
    apply_out apply quiet
    refute_contains ' -pl ' "$(gpu_writes)" 'a power restore was sent without a readable default limit'
    assert_eq '0' "$APPLY_RC" "a failed restore failed the apply: $APPLY_OUT"
    assert_contains 'Could not restore the NVIDIA GPU power limit this tool set; it stays until the next apply or a reboot.' \
        "$APPLY_OUT" 'a failed power restore was not a warning'
    assert_eq 'restore_failed/restored' "$(applied)" 'the failed restore was not recorded'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a failed restore dropped the record key'
    [[ -z "$(state_value CLOCK_MAX_MHZ "$RECORD")" ]] || assert_eq 'dropped' 'kept' 'a restored clock stayed in the record'
}

case_an_unsupported_control_warns_and_skips_only_that_key() {
    local mode
    gpu_profile gpu 150 1800
    for mode in 1 scope; do
        rm -f "$RECORD" "$FAKE_ROOT_DIR/nvidia-state"
        : > "$LOG"
        local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_PL_UNSUPPORTED="$mode")
        apply_out apply gpu
        assert_eq '0' "$APPLY_RC" "an unsupported power limit ($mode) failed the apply: $APPLY_OUT"
        assert_contains "WARNING: The NVIDIA driver does not allow changing the power limit on $GPU_NAME; GPU_POWER_LIMIT=150 was skipped and the CPU limits still apply." \
            "$APPLY_OUT" "an unsupported power limit ($mode) did not warn"
        assert_eq 'unsupported/accepted' "$(applied)" "power unsupported ($mode) did not still set the clock"
        assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'an unsupported control made the apply partial'
        [[ -z "$(state_value POWER_LIMIT_W "$RECORD")" ]] || assert_eq 'none' 'recorded' 'an unsupported power limit was recorded'
        assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'the supported clock was not recorded'
        assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'
    done

    rm -f "$RECORD"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_LGC_UNSUPPORTED=1)
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "an unsupported clock lock failed the apply: $APPLY_OUT"
    assert_contains "WARNING: The NVIDIA driver does not allow locking the graphics clock on $GPU_NAME; GPU_CLOCK_MAX=1800 was skipped and the CPU limits still apply." \
        "$APPLY_OUT" 'an unsupported clock lock did not warn'
    assert_eq 'yes/unsupported' "$(applied)" 'clock unsupported did not still set the power limit'
    [[ -z "$(state_value CLOCK_MAX_MHZ "$RECORD")" ]] || assert_eq 'none' 'recorded' 'an unsupported clock was recorded'

    rm -f "$RECORD"
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_MIN_W='[N/A]' LEGION_FAKE_GPU_MAX_W='[N/A]')
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a missing power range failed the apply: $APPLY_OUT"
    assert_contains 'GPU_POWER_LIMIT=150 was skipped: the driver reports no power-limit range for this GPU' "$APPLY_OUT" \
        'a missing power range was not named'
    assert_eq 'unsupported/accepted' "$(applied)" 'a missing power range was not unsupported'
    refute_contains ' -pl ' "$(gpu_writes)" 'the power limit was written without a range'

    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_SUPPORTED_GR='[N/A]')
    : > "$LOG"
    apply_out apply gpu
    assert_contains 'GPU_CLOCK_MAX=1800 was skipped: the driver reports no clock range for this GPU' "$APPLY_OUT" \
        'a missing clock range was not named'
    refute_contains ' -lgc ' "$(gpu_writes)" 'the clock was locked without a range'

    # A power-only profile whose -pl the driver skips leaves no record behind, so the
    # next GPU-neutral apply has nothing to restore.
    run_cli configure gpu --gpu-power-limit 150 --gpu-clock-max '' >/dev/null
    local pl_exit9 i
    pl_exit9="$(wrap_nvidia_smi pl-exit9-nvidia-smi \
        "[[ \" \$* \" != *' -pl '* ]] || { $(printf '%q' "$FAKEBIN/nvidia-smi") \"\$@\" >/dev/null; exit 9; }")"
    local -a skip_env=(LEGION_FAKE_GPU_PL_UNSUPPORTED=1 "LEGION_POWERCTL_NVIDIA_SMI_BIN=$pl_exit9")
    local -a skip_outcome=(unsupported unavailable)
    for i in 0 1; do
        rm -f "$RECORD" "$FAKE_ROOT_DIR/nvidia-state"
        : > "$LOG"
        LEGION_TEST_ENV=("${skip_env[i]}")
        apply_out apply gpu
        assert_eq '0' "$APPLY_RC" "a power-only profile with ${skip_env[i]} failed the apply: $APPLY_OUT"
        assert_eq "${skip_outcome[i]}/unchanged" "$(applied)" "a power-only profile with ${skip_env[i]} was not ${skip_outcome[i]}"
        assert_contains "nvidia-smi -i $BUS -pl 150" "$(gpu_writes)" "a power-only profile with ${skip_env[i]} sent no -pl"
        [[ ! -e "$RECORD" ]] || assert_eq 'no record' "$(<"$RECORD")" \
            "a power-only profile with ${skip_env[i]} left a record"
        LEGION_TEST_ENV=()
        : > "$LOG"
        apply_out apply quiet
        assert_eq '0' "$APPLY_RC" "apply quiet after a skipped power-only profile failed: $APPLY_OUT"
        assert_eq '' "$(gpu_writes)" "apply quiet restored a power limit that ${skip_env[i]} never set"
    done
}

case_an_out_of_range_value_is_refused_and_the_apply_ends_partial() {
    gpu_profile gpu 200 1800
    : > "$LOG"
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "an out-of-range power limit did not fail the apply: $APPLY_OUT"
    assert_contains "ERROR: Profile 'gpu' was not fully applied: GPU_POWER_LIMIT=200 W is outside the driver's range 5-175 W for $GPU_NAME. Run 'legion-powerctl doctor'." \
        "$APPLY_OUT" 'the out-of-range power limit message is not the contract text'
    assert_eq "nvidia-smi -i $BUS -lgc 210,1800" "$(gpu_writes)" 'the refused key was written or the other key was not'
    assert_eq 'refused/accepted' "$(applied)" 'the outcomes are not refused and accepted'
    assert_eq 'partial' "$(state_value RESULT "$STATE/last-apply.env")" 'the apply was not recorded partial'
    assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'

    local mhz
    for mhz in 4000 100; do
        gpu_profile gpu 150 "$mhz"
        rm -f "$RECORD"
        : > "$LOG"
        apply_out apply gpu
        assert_eq '1' "$APPLY_RC" "GPU_CLOCK_MAX=$mhz did not fail the apply: $APPLY_OUT"
        assert_contains "GPU_CLOCK_MAX=$mhz MHz is outside the driver's range 210-3090 MHz for $GPU_NAME" "$APPLY_OUT" \
            "GPU_CLOCK_MAX=$mhz was not named outside the range"
        assert_eq "nvidia-smi -i $BUS -pl 150" "$(gpu_writes)" "GPU_CLOCK_MAX=$mhz was written or the power limit was not"
        assert_eq 'yes/refused' "$(applied)" "GPU_CLOCK_MAX=$mhz was not refused"
        assert_eq 'partial' "$(state_value RESULT "$STATE/last-apply.env")" "GPU_CLOCK_MAX=$mhz did not end partial"
    done

    gpu_profile gpu 3 1800
    rm -f "$RECORD"
    : > "$LOG"
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "a power limit below the driver range did not fail the apply: $APPLY_OUT"
    assert_contains "GPU_POWER_LIMIT=3 W is outside the driver's range 5-175 W for $GPU_NAME" "$APPLY_OUT" \
        'a power limit below the driver range was not named outside the range'
    assert_eq "nvidia-smi -i $BUS -lgc 210,1800" "$(gpu_writes)" 'a power limit below the driver range was written'
    assert_eq 'refused/accepted' "$(applied)" 'a power limit below the driver range was not refused'

    gpu_profile gpu 200 1800
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_TCTL=90)
    apply_out apply gpu
    assert_contains "was not fully applied: Tctl wanted 80, reads 90.000; GPU_POWER_LIMIT=200 W is outside" "$APPLY_OUT" \
        'the GPU detail was not joined after the RyzenAdj drift'
}

case_a_driver_refusal_or_an_unconfirmed_write_ends_partial() {
    cat > "$FAKE_ROOT_DIR/refusing-nvidia-smi" <<EOF_FAKE
#!/usr/bin/env bash
case " \$* " in
    *" -pl "*) printf 'Provided power limit 150.00 W is not a valid power limit which should be between 5.00 W and 175.00 W for GPU $BUS\nTerminating early due to previous errors.\n'; exit 2 ;;
    *" -lgc "*) printf 'Specified clock combination "(gpuClkMin 210, gpuClkMax 1800)" is not supported for GPU $BUS.\nTreating as warning and moving on.\nAll done.\n'; exit 0 ;;
esac
exec $(printf '%q' "$FAKEBIN/nvidia-smi") "\$@"
EOF_FAKE
    chmod +x "$FAKE_ROOT_DIR/refusing-nvidia-smi"
    gpu_profile gpu 150 1800
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/refusing-nvidia-smi")
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "a driver refusal did not fail the apply: $APPLY_OUT"
    assert_contains 'not fully applied: the driver rejected GPU_POWER_LIMIT=150; the driver rejected GPU_CLOCK_MAX=1800.' \
        "$APPLY_OUT" 'the driver refusals were not named'
    assert_eq 'refused/refused' "$(applied)" 'a driver refusal was not refused'
    [[ ! -e "$RECORD" ]] || assert_eq 'no record' "$(<"$RECORD")" 'a refused value was recorded'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_PL_IGNORED=1)
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "a limit that did not read back did not fail the apply: $APPLY_OUT"
    assert_contains 'not fully applied: GPU power limit wanted 150 W, reads 175 W.' "$APPLY_OUT" \
        'the readback mismatch was not named'
    assert_eq 'no/accepted' "$(applied)" 'a readback mismatch was not no'
    assert_eq 'partial' "$(state_value RESULT "$STATE/last-apply.env")" 'a readback mismatch was not partial'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a limit that may have landed was not recorded'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_REQUESTED_W='[N/A]')
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "a limit that could not be read back did not fail the apply: $APPLY_OUT"
    assert_contains 'not fully applied: GPU power limit wanted 150 W, but power.limit could not be read back.' "$APPLY_OUT" \
        'an unreadable power limit was not named'
    assert_eq 'no/accepted' "$(applied)" 'an unreadable power limit was not no'

    cat > "$FAKE_ROOT_DIR/silent-nvidia-smi" <<EOF_FAKE
#!/usr/bin/env bash
[[ " \$* " != *" -lgc "* ]] || { printf 'All done.\n'; exit 0; }
exec $(printf '%q' "$FAKEBIN/nvidia-smi") "\$@"
EOF_FAKE
    chmod +x "$FAKE_ROOT_DIR/silent-nvidia-smi"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/silent-nvidia-smi")
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "an unconfirmed clock cap did not fail the apply: $APPLY_OUT"
    assert_contains 'not fully applied: nvidia-smi did not confirm the GPU clock cap.' "$APPLY_OUT" \
        'the unconfirmed clock cap was not named'
    assert_eq 'yes/no' "$(applied)" 'an unconfirmed clock cap was not no'
    assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'a clock cap that may have landed was not recorded'
}

case_an_unavailable_gpu_skips_both_keys_and_keeps_the_cpu_limits() {
    local spec
    gpu_profile gpu 150 1800
    for spec in 'LEGION_FAKE_NO_NVIDIA=1|nvidia-smi could not query the GPU (exit 9)' \
                'LEGION_FAKE_GPU_SECOND_BUS_ID=00000000:02:00.0|nvidia-smi reports 2 NVIDIA GPUs; GPU limits support one' \
                "LEGION_POWERCTL_NVIDIA_SMI_BIN=$FAKE_ROOT_DIR/absent/nvidia-smi|no root-owned nvidia-smi in /usr/bin or /usr/local/bin"; do
        : > "$LOG"
        local -a LEGION_TEST_ENV=("${spec%%|*}")
        apply_out apply gpu
        assert_eq '0' "$APPLY_RC" "an unavailable GPU (${spec%%|*}) failed the apply: $APPLY_OUT"
        assert_contains "WARNING: GPU_POWER_LIMIT and GPU_CLOCK_MAX were skipped: ${spec#*|}; the CPU limits still apply." \
            "$APPLY_OUT" "an unavailable GPU (${spec%%|*}) was not named"
        assert_eq 'unavailable/unavailable' "$(applied)" "an unavailable GPU (${spec%%|*}) was not unavailable"
        assert_eq '' "$(gpu_writes)" "an unavailable GPU (${spec%%|*}) was written"
        assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'
        [[ ! -e "$RECORD" ]] || assert_eq 'no record' "$(<"$RECORD")" 'an unavailable GPU left a record'
    done

    rm -rf "${MODULES:?}/nvidia"
    local -a LEGION_TEST_ENV=()
    run_cli configure gpu --gpu-clock-max '' >/dev/null
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "an unloaded driver failed the apply: $APPLY_OUT"
    assert_contains 'WARNING: GPU_POWER_LIMIT was skipped: the nvidia driver is not loaded; the CPU limits still apply.' \
        "$APPLY_OUT" 'an unloaded driver was not named, or a key that is not set was'
    assert_eq 'unavailable/unchanged' "$(applied)" 'an unloaded driver was not unavailable'

    write_record
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a restore on an unloaded driver failed the apply: $APPLY_OUT"
    assert_eq 'restore_failed/restore_failed' "$(applied)" 'a restore without a driver was not restore_failed'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a failed restore dropped the record'
}

case_a_restore_that_does_not_take_keeps_the_record() {
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_PL_IGNORED=1 LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi failing-rgc-nvidia-smi \
        '[[ " $* " != *" -rgc "* ]] || { printf '"'Failed to reset the GPU clocks.\\n'"'; exit 1; }')")
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a failed restore failed the apply: $APPLY_OUT"
    assert_eq "nvidia-smi -i $BUS -pl 80" "$(gpu_writes)" 'the power restore was not attempted'
    assert_eq 'restore_failed/restore_failed' "$(applied)" 'a restore that did not take was reported restored'
    assert_contains 'Could not restore the NVIDIA GPU power limit this tool set; it stays until the next apply or a reboot.' \
        "$APPLY_OUT" 'a power limit that did not read back after the restore was not a warning'
    assert_contains 'Could not restore the NVIDIA GPU clock cap this tool set; it stays until the next apply or a reboot.' \
        "$APPLY_OUT" 'a failed -rgc was not a warning'
    refute_contains 'restored to the driver default' "$APPLY_OUT" 'a restore that did not take was announced'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'a failed restore made the apply partial'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a power restore that did not take dropped the record key'
    assert_eq '175.00' "$(state_value POWER_LIMIT_PRIOR_W "$RECORD")" 'a power restore that did not take dropped the prior limit'
    assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'a failed -rgc dropped the record key'
}

case_odd_driver_answers_are_classified_by_the_contract() {
    gpu_profile gpu 150 1800
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_BUS_ID='0000:01:00.0')
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a bus id outside the accepted form failed the apply: $APPLY_OUT"
    assert_contains 'WARNING: GPU_POWER_LIMIT and GPU_CLOCK_MAX were skipped: nvidia-smi printed a bus id this tool does not accept; the CPU limits still apply.' \
        "$APPLY_OUT" 'a bus id outside the accepted form was not named'
    assert_eq 'unavailable/unavailable' "$(applied)" 'a bus id outside the accepted form was not unavailable'
    assert_eq '' "$(gpu_writes)" 'a bus id outside the accepted form reached -i on a write'
    assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'

    rm -f "$RECORD"
    : > "$LOG"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi exit3-nvidia-smi \
        '[[ " $* " != *" -pl "* ]] || exit 3')")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "exit 3 on -pl failed the apply: $APPLY_OUT"
    assert_contains "The NVIDIA driver does not allow changing the power limit on $GPU_NAME; GPU_POWER_LIMIT=150 was skipped" \
        "$APPLY_OUT" 'exit 3 on -pl was not an unsupported control'
    assert_eq 'unsupported/accepted' "$(applied)" 'exit 3 on -pl was not unsupported'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'exit 3 made the apply partial'
    [[ -z "$(state_value POWER_LIMIT_W "$RECORD")" ]] || assert_eq 'none' 'recorded' 'an unsupported power limit was recorded'

    rm -f "$RECORD"
    : > "$LOG"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi exit9-nvidia-smi \
        '[[ " $* " != *" -lgc "* ]] || exit 9')")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "exit 9 on -lgc failed the apply: $APPLY_OUT"
    assert_contains 'WARNING: GPU_CLOCK_MAX was skipped: nvidia-smi could not reach the nvidia driver (exit 9); the CPU limits still apply.' \
        "$APPLY_OUT" 'exit 9 on -lgc was not named'
    assert_eq 'yes/unavailable' "$(applied)" 'exit 9 on -lgc was not unavailable'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'exit 9 on a write made the apply partial'
    [[ -z "$(state_value CLOCK_MAX_MHZ "$RECORD")" ]] || assert_eq 'none' 'recorded' 'an unavailable clock cap was recorded'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'the power limit beside an unavailable clock was not recorded'
}

case_a_write_that_fails_or_times_out_ends_partial_and_keeps_the_record() {
    gpu_profile gpu 150 1800
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi exit4-nvidia-smi \
        'case " $* " in *" -pl "*|*" -lgc "*) printf '"'Unknown Error\\n'"'; exit 4 ;; esac')")
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "a write that exited 4 did not fail the apply: $APPLY_OUT"
    assert_contains "ERROR: Profile 'gpu' was not fully applied: nvidia-smi could not set GPU_POWER_LIMIT=150 (exit 4); nvidia-smi did not confirm the GPU clock cap." \
        "$APPLY_OUT" 'a write that exited 4 was not named'
    refute_contains 'does not allow' "$APPLY_OUT" 'a write that exited 4 was taken for an unsupported control'
    assert_eq 'no/no' "$(applied)" 'a write that exited 4 was not no'
    assert_eq 'partial' "$(state_value RESULT "$STATE/last-apply.env")" 'a write that exited 4 was not partial'
    assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a power limit that may have landed was not recorded'
    assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'a clock cap that may have landed was not recorded'

    if ! command -v timeout >/dev/null 2>&1; then
        skip_or_fail 'timeout from coreutils is not installed'
        return 0
    fi
    rm -f "$RECORD"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi hanging-pl-nvidia-smi \
        '[[ " $* " != *" -pl "* ]] || exec sleep 30')")
    apply_out apply gpu
    assert_eq '1' "$APPLY_RC" "a -pl that hung did not fail the apply: $APPLY_OUT"
    assert_contains "ERROR: Profile 'gpu' was not fully applied: nvidia-smi did not answer within 10 s while setting GPU_POWER_LIMIT=150." \
        "$APPLY_OUT" 'a -pl that hung was not named'
    assert_eq 'no/accepted' "$(applied)" 'a -pl that hung was not no'
    assert_eq 'partial' "$(state_value RESULT "$STATE/last-apply.env")" 'a -pl that hung was not partial'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a power limit that may have landed after a timeout was not recorded'
    assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'the clock cap beside a hung -pl was not recorded'
}

case_a_write_is_recorded_before_it_is_sent() {
    local snap="$FAKE_ROOT_DIR/record-at-write"
    gpu_profile gpu 150 1800
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi snapshot-nvidia-smi \
        "case \" \$* \" in *' -pl '*|*' -lgc '*) { printf -- '--- %s\\n' \"\$*\"; cat $(printf '%q' "$RECORD") 2>/dev/null || printf 'no record\\n'; } >> $(printf '%q' "$snap") ;; esac")")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "the snapshotting apply failed: $APPLY_OUT"
    assert_eq 'POWER_LIMIT_W=150' "$(sed -n '/^--- .* -pl 150$/,/^---/p' "$snap" | grep '^POWER_LIMIT_W=' || true)" \
        'the power limit was not recorded before -pl was sent'
    assert_eq 'CLOCK_MAX_MHZ=1800' "$(sed -n '/^--- .* -lgc 210,1800$/,$p' "$snap" | grep '^CLOCK_MAX_MHZ=' || true)" \
        'the clock cap was not recorded before -lgc was sent'

    gpu_profile gpu 120 1500
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_PL_UNSUPPORTED=1 LEGION_FAKE_GPU_LGC_UNSUPPORTED=1)
    apply_out apply gpu
    assert_eq 'unsupported/unsupported' "$(applied)" 'the unsupported writes were not unsupported'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'an unsupported write lost the power limit already set'
    assert_eq '175.00' "$(state_value POWER_LIMIT_PRIOR_W "$RECORD")" 'an unsupported write lost the prior limit'
    assert_eq '1800' "$(state_value CLOCK_MAX_MHZ "$RECORD")" 'an unsupported write lost the clock cap already set'
}

case_a_scratch_profile_never_restores_the_gpu() {
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    : > "$LOG"
    rm -f "$CALLS"
    apply_out configure powerbench-x --stapm 45 --slow 50 --fast 55 --temp 75 --apply
    assert_eq '0' "$APPLY_RC" "the scratch apply failed: $APPLY_OUT"
    assert_eq '' "$(gpu_writes)" 'a powerbench scratch apply restored the GPU'
    assert_eq '' "$(calls_text)" 'a powerbench scratch apply ran nvidia-smi'
    assert_eq 'unchanged/unchanged' "$(applied)" 'a scratch apply recorded a GPU outcome'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'a scratch apply dropped the record'
}

case_an_untrusted_record_is_never_restored_from() {
    local out
    printf 'BUS_ID=%s\nPOWER_LIMIT_W=150\nSET_AT=now\n' "$BUS" > "$FAKE_ROOT_DIR/elsewhere.env"
    ln -s "$FAKE_ROOT_DIR/elsewhere.env" "$RECORD"
    : > "$LOG"
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a symlinked record failed the apply: $APPLY_OUT"
    assert_contains "WARNING: Ignoring $RECORD" "$APPLY_OUT" 'a symlinked record was not refused with a warning'
    assert_eq '' "$(gpu_writes)" 'a symlinked record was restored from'
    assert_contains '"gpu_set":null' "$(run_cli status --json)" 'status trusted a symlinked record'
    assert_row OK 'untouched: the active profile sets no GPU limit' "$(doctor_row)" 'doctor trusted a symlinked record'
    rm -f "$RECORD"

    ln -s "$FAKE_ROOT_DIR/missing.env" "$RECORD"
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a dangling symlinked record failed the apply: $APPLY_OUT"
    assert_contains "WARNING: Ignoring $RECORD" "$APPLY_OUT" 'a dangling symlinked record was not refused with a warning'
    assert_contains '"gpu_set":null' "$(run_cli status --json)" 'status trusted a dangling symlinked record'
    rm -f "$RECORD"

    printf 'BUS_ID=%s\nSET_AT=2026-12-01T10:00:00+02:00\n' "$BUS" > "$RECORD"
    : > "$LOG"
    apply_out apply quiet
    assert_contains 'WARNING: Ignoring' "$APPLY_OUT" 'a record without a limit was not refused with a warning'
    assert_eq '' "$(gpu_writes)" 'a record without a limit was restored from'
    assert_contains '"gpu_set":null' "$(run_cli status --json)" 'status trusted a record without a limit'

    for out in 'POWER_LIMIT_W=abc' 'POWER_LIMIT_W=5000' 'CLOCK_MAX_MHZ=99' 'BUS_ID=../../x' 'POWER_LIMIT_PRIOR_W=9999.0' 'SET_AT=a;b'; do
        write_record
        printf '%s\n' "$out" >> "$RECORD"
        sed -i "0,/^${out%%=*}=.*/{/^${out%%=*}=.*/d}" "$RECORD"
        : > "$LOG"
        apply_out apply quiet
        assert_eq '0' "$APPLY_RC" "a malformed record ($out) failed the apply: $APPLY_OUT"
        assert_contains 'WARNING: Ignoring' "$APPLY_OUT" "a malformed record ($out) was not refused with a warning"
        assert_eq '' "$(gpu_writes)" "a malformed record ($out) was restored from"
        assert_contains '"gpu_set":null' "$(run_cli status --json)" "status trusted a malformed record ($out)"
    done
    printf 'BUS_ID=%s\nPOWER_LIMIT_PRIOR_W=175.00\nCLOCK_MAX_MHZ=1800\nSET_AT=2026-12-01T10:00:00+02:00\n' "$BUS" > "$RECORD"
    : > "$LOG"
    apply_out apply quiet
    assert_contains 'WARNING: Ignoring' "$APPLY_OUT" 'a prior power limit without POWER_LIMIT_W was not refused with a warning'
    assert_eq '' "$(gpu_writes)" 'a record with a prior power limit but no POWER_LIMIT_W was restored from'
    assert_contains '"gpu_set":null' "$(run_cli status --json)" 'status trusted a prior power limit without POWER_LIMIT_W'
    printf 'BUS_ID=%s\nPOWER_LIMIT_W=150\nSET_AT=2026-12-01T10:00:00+02:00\nSTRAY=1\x01\n' "$BUS" > "$RECORD"
    assert_contains '"gpu_set":{"power_limit_w":150,"clock_max_mhz":null,"bus_id":"00000000:01:00.0","set_at":"2026-12-01T10:00:00+02:00"}' \
        "$(run_cli status --json)" 'an unknown key in the record was not simply ignored'
}

case_status_reports_the_record_and_runs_no_gpu_write() {
    local json text
    json="$(run_cli status --json)"
    assert_contains '"gpu_set":null,"profiles":[' "$json" 'gpu_set is not null right before profiles without a record'
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    rm -f "$CALLS"
    json="$(run_cli status --json)"
    python3 -c '
import json, sys
document = sys.argv[1]
assert document.count("\n") == 0, "status --json is not one line"
doc = json.loads(document)
keys = list(doc)
assert keys.index("gpu") + 1 == keys.index("gpu_set") and keys.index("gpu_set") + 1 == keys.index("profiles"), keys
assert doc["gpu_set"]["power_limit_w"] == 150 and doc["gpu_set"]["clock_max_mhz"] == 1800, doc["gpu_set"]
assert doc["gpu_set"]["bus_id"] == "00000000:01:00.0" and doc["gpu_set"]["set_at"], doc["gpu_set"]
profiles = {p["name"]: p for p in doc["profiles"]}
assert profiles["gpu"]["gpu_power_limit_w"] == 150 and profiles["gpu"]["gpu_clock_max_mhz"] == 1800, profiles["gpu"]
assert list(profiles["gpu"])[-4:] == ["epp", "gpu_power_limit_w", "gpu_clock_max_mhz", "x3d_mode"], list(profiles["gpu"])
assert profiles["quiet"]["gpu_power_limit_w"] is None and profiles["quiet"]["gpu_clock_max_mhz"] is None
last = doc["last_apply"]
assert (last["gpu_power_applied"], last["gpu_clock_applied"]) == ("yes", "accepted"), last
assert (last["gpu_power_limit"], last["gpu_clock_max"]) == ("150", "1800"), last
assert doc["schema_version"] == 1
' "$json" || assert_eq 'valid gpu_set JSON' "$json" 'status --json did not carry the GPU limits'
    text="$(run_cli status)"
    assert_eq 'GPU limits set:  150 W power limit, 1800 MHz clock cap (by legion-powerctl, until reboot)' \
        "$(grep -A1 '^CPU frequency:' <<<"$text" | tail -n1)" 'the GPU limits line is not right after the CPU frequency line'
    assert_eq '' "$(grep -v -- '--query-gpu=' "$CALLS" || true)" 'status ran nvidia-smi for something other than the probe'
    assert_eq '2' "$(grep -c -- '--query-gpu=' "$CALLS")" 'status ran more than one probe per call'

    rm -f "$CALLS"
    printf 'suspended\n' > "$GPU_PCI/power/runtime_status"
    run_cli status --json >/dev/null
    run_cli status >/dev/null
    run_cli show gpu >/dev/null
    run_cli list >/dev/null
    assert_eq '' "$(calls_text)" 'a read-only command ran nvidia-smi on a sleeping dGPU'
}

case_doctor_reports_every_gpu_limits_row() {
    local rc=0 report
    assert_row OK 'untouched: the active profile sets no GPU limit' "$(doctor_row)" 'row 1'

    write_record
    assert_row WARN "150 W power limit, 1800 MHz clock cap is still set by an earlier apply; applying 'balanced-plus' restores the driver defaults" \
        "$(doctor_row)" 'row 2'
    rm -f "$RECORD"

    gpu_profile gpu 150 1800
    printf 'ACTIVE_PROFILE=gpu\n' > "$ETC/config.conf"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/absent/nvidia-smi")
    assert_row WARN 'the active profile sets GPU_POWER_LIMIT and GPU_CLOCK_MAX but no root-owned nvidia-smi was found in /usr/bin or /usr/local/bin; apply skips them' \
        "$(doctor_row)" 'row 3'
    LEGION_TEST_ENV=()

    gpu_profile gpu 200 4000
    report="$(run_cli doctor 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'an out-of-range GPU key did not fail doctor'
    assert_row FAIL "GPU_POWER_LIMIT=200 W is outside the driver's range 5-175 W for $GPU_NAME; GPU_CLOCK_MAX=4000 MHz is outside the driver's range 210-3090 MHz for $GPU_NAME" \
        "$(grep -E '^FAIL +GPU-limits ' <<<"$report" || true)" 'row 4'

    gpu_profile gpu 150 1800
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_PL_UNSUPPORTED=1 LEGION_FAKE_GPU_LGC_UNSUPPORTED=1)
    run_cli apply gpu >/dev/null 2>&1
    LEGION_TEST_ENV=()
    assert_row WARN 'the driver does not allow changing the power limit on this GPU; GPU_POWER_LIMIT is skipped; the driver does not allow changing the clock cap on this GPU; GPU_CLOCK_MAX is skipped' \
        "$(doctor_row)" 'row 5'

    LEGION_TEST_ENV=(LEGION_FAKE_NO_NVIDIA=1)
    run_cli apply gpu >/dev/null 2>&1
    LEGION_TEST_ENV=()
    assert_row WARN 'GPU_POWER_LIMIT was skipped at the last apply: the GPU was unavailable (see the GPU row)' \
        "$(doctor_row)" 'row 6'

    run_cli apply quiet >/dev/null 2>&1
    assert_row FAIL "GPU_POWER_LIMIT and GPU_CLOCK_MAX are not applied; re-run 'legion-powerctl apply'" "$(doctor_row)" 'row 7'
    assert_row WARN 'GPU_POWER_LIMIT and GPU_CLOCK_MAX are not applied; enabling the service applies it' \
        "$(doctor_row enable)" 'row 7 before enable'

    run_cli apply gpu >/dev/null
    assert_row OK 'in force: 150 W power limit, 1800 MHz clock cap accepted by the driver' "$(doctor_row)" 'row 10'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_REQUESTED_W=175.00)
    assert_row FAIL "power limit wanted 150 W, reads 175 W; re-run 'legion-powerctl apply'" "$(doctor_row)" 'row 9'
    rc=0
    report="$(run_cli doctor 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a GPU-limits FAIL did not fail doctor'
    assert_contains 'Doctor result: 1 failure(s)' "$report" 'a GPU-limits FAIL was not counted as a failure'
    LEGION_TEST_ENV=()
    mv "$MODULES/nvidia" "$MODULES/nvidia.off"
    assert_row OK '150 W power limit, 1800 MHz clock cap; not read back: the GPU state is no_driver' "$(doctor_row)" 'row 8'
    mv "$MODULES/nvidia.off" "$MODULES/nvidia"

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_REQUESTED_W='[N/A]')
    run_cli apply gpu >/dev/null 2>&1 || true
    assert_eq 'no/accepted' "$(applied)" 'an unreadable power limit was not recorded as no'
    assert_row OK '150 W power limit, 1800 MHz clock cap; not read back: nvidia-smi did not report power.limit' \
        "$(doctor_row)" 'doctor called a power limit it could not read in force'
    refute_contains 'in force' "$(doctor_row)" 'doctor called a power limit it could not read in force'
    LEGION_TEST_ENV=()

    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi silent-nvidia-smi \
        '[[ " $* " != *" -lgc "* ]] || { printf '"'All done.\\n'"'; exit 0; }')")
    run_cli apply gpu >/dev/null 2>&1 || true
    LEGION_TEST_ENV=()
    assert_eq 'yes/no' "$(applied)" 'the unconfirmed clock cap was not recorded as no'
    assert_row FAIL "nvidia-smi did not confirm the GPU clock cap; re-run 'legion-powerctl apply'" \
        "$(doctor_row)" 'doctor called an unconfirmed clock cap in force'
    assert_row WARN 'nvidia-smi did not confirm the GPU clock cap; enabling the service applies it' \
        "$(doctor_row enable)" 'an unconfirmed clock cap before enable'

    rm -f "$CALLS"
    run_cli doctor >/dev/null 2>&1 || true
    assert_eq '' "$(grep -vE -- '--query-gpu=|--query-supported-clocks=' "$CALLS" || true)" \
        'doctor ran nvidia-smi for something other than its two queries'
}

case_repair_restores_the_gpu_limits_this_tool_set() {
    local out backup
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    out="$(run_cli repair balanced-plus --dry-run 2>&1)"
    assert_contains 'Repair plan: NVIDIA GPU limits this tool set are restored to the driver defaults.' "$out" \
        'the repair plan did not mention the GPU restore'
    assert_contains 'DRY RUN: would restore the NVIDIA GPU power limit this tool set' "$out" 'the repair dry run did not preview the restore'
    : > "$LOG"
    out="$(run_cli repair balanced-plus 2>&1)" || assert_eq 'repaired' "$out" 'repair failed'
    assert_eq "nvidia-smi -i $BUS -pl 80"$'\n'"nvidia-smi -i $BUS -rgc" "$(gpu_writes)" 'repair did not restore the GPU'
    backup="$(find "$LIB/backups" -name gpu-limits.env -print)"
    [[ -n "$backup" ]] || assert_eq 'a backup of gpu-limits.env' 'none' 'repair did not back up the GPU record'
    assert_file_contains 'POWER_LIMIT_W=150' "$backup" 'the backup is not the record'
    [[ ! -e "$RECORD" ]] || assert_eq 'removed' 'kept' 'repair left the record'
}

case_a_held_lock_refuses_a_gpu_apply_before_any_gpu_call() {
    local lock_fd rc=0 out
    gpu_profile gpu 150 1800
    rm -f "$CALLS"
    (umask 077 && : >> "$STATE/power-v2.lock")
    exec {lock_fd}< "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    out="$(exec {lock_fd}<&-; run_cli apply gpu 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}<&-
    assert_eq '1' "$rc" "a GPU apply ran beside a held lock: $out"
    assert_contains 'Another power operation is already running' "$out" 'the held lock was not named'
    assert_eq '' "$(calls_text)" 'a refused apply ran nvidia-smi'
}

case_the_cli_runs_nvidia_smi_with_contract_flags_only() {
    local cli="$ROOT_DIR/bin/legion-powerctl" flags forbidden
    flags="$(grep -E 'nvidia_smi_run [0-9]+ ' "$cli" | grep -oE '[[:space:]"]--?[a-z][a-z.-]*' | tr -d ' "' | LC_ALL=C sort -u | tr '\n' ' ')"
    assert_eq '--format --query-gpu --query-supported-clocks -i -lgc -pl -rgc ' "$flags" \
        'nvidia-smi runs with a flag outside the contract'
    forbidden="$(grep -E 'nvidia_smi_run [0-9]+ ' "$cli" | \
        grep -E -- '(^|[[:space:]"])(-lmc|-ac|-pm|-r|--mode|-e|-c|-mig|--gpu-reset|-rmc|-rac)([[:space:]"=]|$)' || true)"
    assert_eq '' "$forbidden" 'a forbidden nvidia-smi flag is in the CLI'
    assert_eq '2' "$(grep -c '"\$NV_SMI" "\$@"' "$cli")" 'nvidia_smi_run no longer runs nvidia-smi in its two branches'
    assert_eq '' "$(grep -nE '"\$NV_SMI" +-' "$cli" || true)" 'nvidia-smi is run outside nvidia_smi_run'
}

case_the_boot_unit_opens_the_nvidia_major_only() {
    local unit="$ROOT_DIR/systemd/legion-powerctl.service"
    assert_eq $'DeviceAllow=char-nvidiactl rw\nDeviceAllow=char-nvidia rw\nDeviceAllow=char-nvidia-frontend rw' \
        "$(grep '^DeviceAllow=' "$unit")" \
        'the unit does not allow exactly the nvidia character major by its three names'
    assert_eq '' "$(grep -E '^DeviceAllow=/' "$unit" || true)" 'the unit gained a path-based device rule'
    refute_contains 'nvidia-uvm' "$(grep '^DeviceAllow=' "$unit")" 'the unit opened nvidia-uvm'
    refute_contains 'nvidia-caps' "$(grep '^DeviceAllow=' "$unit")" 'the unit opened nvidia-caps'
    assert_eq 'TimeoutStartSec=90s' "$(grep '^TimeoutStartSec=' "$unit")" 'the unit timeout does not cover the GPU calls'
    assert_file_contains 'NoNewPrivileges=yes' "$unit" 'the unit lost NoNewPrivileges'
    assert_eq '' "$(grep -E '^(PrivateDevices|CapabilityBoundingSet)=' "$unit" || true)" \
        'the unit gained a device or capability setting the contract leaves out'
}

# Also late: the hanging supported-clocks query costs the 5 s query timeout.
case_a_failed_supported_clocks_query_skips_the_clock_as_unavailable() {
    if ! command -v timeout >/dev/null 2>&1; then
        skip_or_fail 'timeout from coreutils is not installed'
        return 0
    fi
    gpu_profile gpu 150 1800
    printf 'ACTIVE_PROFILE=gpu\n' > "$ETC/config.conf"
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi hanging-clocks-nvidia-smi \
        '[[ " $* " != *" --query-supported-clocks="* ]] || exec sleep 30')")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a hanging supported-clocks query failed the apply: $APPLY_OUT"
    assert_contains 'WARNING: GPU_CLOCK_MAX was skipped: nvidia-smi did not answer within 5 s; the CPU limits still apply.' \
        "$APPLY_OUT" 'a hanging supported-clocks query was not named'
    refute_contains 'no clock range' "$APPLY_OUT" 'a hanging supported-clocks query was taken for a missing clock range'
    assert_eq 'yes/unavailable' "$(applied)" 'a hanging supported-clocks query was not unavailable'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'a hanging supported-clocks query made the apply partial'
    refute_contains ' -lgc ' "$(gpu_writes)" 'the clock was locked without a floor'
    [[ -z "$(state_value CLOCK_MAX_MHZ "$RECORD")" ]] || assert_eq 'none' 'recorded' 'an unavailable clock cap was recorded'
    assert_eq '150' "$(state_value POWER_LIMIT_W "$RECORD")" 'the power limit beside an unavailable clock was not recorded'
    LEGION_TEST_ENV=()
    assert_row WARN 'GPU_CLOCK_MAX was skipped at the last apply: the GPU was unavailable (see the GPU row)' \
        "$(doctor_row)" 'doctor called a hanging supported-clocks query a driver limitation'

    rm -f "$RECORD"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi exit9-clocks-nvidia-smi \
        '[[ " $* " != *" --query-supported-clocks="* ]] || exit 9')")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "exit 9 on the supported-clocks query failed the apply: $APPLY_OUT"
    assert_contains 'WARNING: GPU_CLOCK_MAX was skipped: nvidia-smi could not query the GPU (exit 9); the CPU limits still apply.' \
        "$APPLY_OUT" 'exit 9 on the supported-clocks query was not named'
    assert_eq 'yes/unavailable' "$(applied)" 'exit 9 on the supported-clocks query was not unavailable'
}

# Last, because the hanging nvidia-smi costs the 5 s query timeout.
case_a_hanging_nvidia_smi_is_unavailable_after_the_query_timeout() {
    if ! command -v timeout >/dev/null 2>&1; then
        skip_or_fail 'timeout from coreutils is not installed'
        return 0
    fi
    local start elapsed
    gpu_profile gpu 150 1800
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_SMI_SLEEP=30)
    start="$(date +%s%N)"
    apply_out apply gpu
    elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
    assert_eq '0' "$APPLY_RC" "a hanging nvidia-smi failed the apply: $APPLY_OUT"
    (( elapsed < 15000 )) || assert_eq 'under 15000 ms' "$elapsed ms" 'the apply waited for a hanging nvidia-smi'
    assert_contains 'WARNING: GPU_POWER_LIMIT and GPU_CLOCK_MAX were skipped: nvidia-smi did not answer within 5 s; the CPU limits still apply.' \
        "$APPLY_OUT" 'the hanging nvidia-smi was not named'
    assert_eq 'unavailable/unavailable' "$(applied)" 'a hanging nvidia-smi was not unavailable'
    assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'
}

case_a_write_that_cannot_be_recorded_is_never_sent() {
    local unrecordable="it could not be recorded in $RECORD, so a later apply could not undo it; the CPU limits still apply."
    gpu_profile gpu 150 1800
    ln -s "$FAKE_ROOT_DIR/elsewhere.env" "$RECORD"
    : > "$LOG"
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "an unrecordable GPU apply failed: $APPLY_OUT"
    assert_contains "WARNING: GPU_POWER_LIMIT=150 was skipped: $unrecordable" "$APPLY_OUT" \
        'an unrecordable power limit was not named with the record path'
    assert_contains "WARNING: GPU_CLOCK_MAX=1800 was skipped: $unrecordable" "$APPLY_OUT" \
        'an unrecordable clock cap was not named with the record path'
    assert_eq 'unavailable/unavailable' "$(applied)" 'unrecordable keys were not unavailable'
    assert_eq '' "$(gpu_writes)" 'a GPU write was sent although it could not be recorded'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'an unrecordable key made the apply partial'
    assert_contains 'ryzenadj --stapm-limit=50000' "$(<"$LOG")" 'the CPU limits were not applied'
    [[ ! -e "$FAKE_ROOT_DIR/elsewhere.env" ]] || assert_eq 'no file' "$(<"$FAKE_ROOT_DIR/elsewhere.env")" \
        'the record was written through the symlink'
    rm -f "$RECORD"

    # The record turns unwritable once -pl has landed: the power limit holds, the clock
    # cap is not sent.
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(wrap_nvidia_smi breaking-nvidia-smi \
        "if [[ \" \$* \" == *' -pl '* ]]; then rc=0; $(printf '%q' "$FAKEBIN/nvidia-smi") \"\$@\" || rc=\$?; rm -f $(printf '%q' "$RECORD"); ln -s $(printf '%q' "$FAKE_ROOT_DIR/elsewhere.env") $(printf '%q' "$RECORD"); exit \$rc; fi")")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a clock cap that could not be recorded failed the apply: $APPLY_OUT"
    assert_contains "WARNING: GPU_CLOCK_MAX=1800 was skipped: $unrecordable" "$APPLY_OUT" \
        'an unrecordable clock cap beside a set power limit was not named'
    assert_eq 'yes/unavailable' "$(applied)" 'the power limit did not proceed beside an unrecordable clock cap'
    assert_eq "nvidia-smi -i $BUS -pl 150" "$(gpu_writes)" 'the unrecordable clock cap was sent or the power limit was not'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'an unrecordable clock cap made the apply partial'
}

case_a_record_that_cannot_be_rewritten_after_a_write_warns_and_the_apply_goes_on() {
    local cannot="WARNING: Could not record the NVIDIA GPU limits in $RECORD; a later apply cannot undo them."
    local clock_skipped="WARNING: GPU_CLOCK_MAX=1500 was skipped: it could not be recorded in $RECORD, so a later apply could not undo it; the CPU limits still apply."
    local -a LEGION_TEST_ENV=()

    # A power restore that lands but cannot be recorded warns, and the clock key is still handled.
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    run_cli configure gpu --gpu-power-limit '' --gpu-clock-max 1500 >/dev/null
    : > "$LOG"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(break_record_on restore-pl-nvidia-smi -pl)")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a power restore whose record could not be rewritten failed the apply: $APPLY_OUT"
    assert_contains 'NVIDIA GPU power limit restored to the driver default 80 W.' "$APPLY_OUT" 'the power restore did not land'
    assert_contains "$cannot" "$APPLY_OUT" 'an unrewritable record after a power restore was not a warning'
    assert_contains "$clock_skipped" "$APPLY_OUT" 'the clock key was not handled after the unrewritable record'
    refute_contains 'Apply failed' "$APPLY_OUT" 'an unrewritable record after a power restore killed the apply'
    assert_eq 'restored/unavailable' "$(applied)" 'the outcomes after an unrewritable restore record are wrong'
    assert_eq "nvidia-smi -i $BUS -pl 80" "$(gpu_writes)" 'the restore was not sent or the unrecordable clock cap was'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'an unrewritable restore record made the apply partial'

    # A power write the driver skips, whose earlier record cannot be put back.
    rm -f "$RECORD"
    LEGION_TEST_ENV=()
    gpu_profile gpu 120 1800
    run_cli apply gpu >/dev/null
    gpu_profile gpu 150 1500
    : > "$LOG"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(break_record_on skip-pl-nvidia-smi -pl 9)")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a skipped power write whose record could not be put back failed the apply: $APPLY_OUT"
    assert_contains 'GPU_POWER_LIMIT was skipped: nvidia-smi could not reach the nvidia driver (exit 9)' "$APPLY_OUT" \
        'the skipped power write was not named'
    assert_contains "$cannot" "$APPLY_OUT" 'an unrewritable record after a skipped power write was not a warning'
    assert_contains "$clock_skipped" "$APPLY_OUT" 'the clock key was not handled after a skipped power write'
    assert_eq 'unavailable/unavailable' "$(applied)" 'the outcomes after a skipped power write are wrong'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'a skipped power write made the apply partial'

    # A clock restore that lands but cannot be recorded, beside a power limit already set.
    rm -f "$RECORD"
    LEGION_TEST_ENV=()
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    run_cli configure gpu --gpu-power-limit 120 --gpu-clock-max '' >/dev/null
    : > "$LOG"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(break_record_on restore-rgc-nvidia-smi -rgc)")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a clock restore whose record could not be rewritten failed the apply: $APPLY_OUT"
    assert_contains 'NVIDIA GPU clock cap removed.' "$APPLY_OUT" 'the clock restore did not land'
    assert_contains "$cannot" "$APPLY_OUT" 'an unrewritable record after a clock restore was not a warning'
    assert_eq 'yes/restored' "$(applied)" 'the outcomes after an unrewritable clock restore record are wrong'
    assert_eq "nvidia-smi -i $BUS -pl 120"$'\n'"nvidia-smi -i $BUS -rgc" "$(gpu_writes)" \
        'the power limit and the clock restore were not both sent'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'an unrewritable clock restore record made the apply partial'

    # A clock write the driver skips, whose earlier record cannot be put back.
    rm -f "$RECORD"
    LEGION_TEST_ENV=()
    gpu_profile gpu 150 1800
    run_cli apply gpu >/dev/null
    gpu_profile gpu 150 1500
    : > "$LOG"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$(break_record_on skip-lgc-nvidia-smi -lgc 9)")
    apply_out apply gpu
    assert_eq '0' "$APPLY_RC" "a skipped clock write whose record could not be put back failed the apply: $APPLY_OUT"
    assert_contains 'GPU_CLOCK_MAX was skipped: nvidia-smi could not reach the nvidia driver (exit 9)' "$APPLY_OUT" \
        'the skipped clock write was not named'
    assert_contains "$cannot" "$APPLY_OUT" 'an unrewritable record after a skipped clock write was not a warning'
    assert_eq 'yes/unavailable' "$(applied)" 'the outcomes after a skipped clock write are wrong'
    assert_eq 'ok' "$(state_value RESULT "$STATE/last-apply.env")" 'a skipped clock write made the apply partial'
}

run_case case_shipped_profiles_apply_with_no_nvidia_smi_call_and_dry_runs_make_none \
    'shipped profiles apply with no nvidia-smi call, and a GPU dry run makes none'
run_case case_shipped_profiles_stay_gpu_neutral \
    'shipped profiles and config.conf set no GPU key'
run_case case_configure_round_trips_the_gpu_keys_and_refuses_bad_values \
    'configure writes, shows and clears the GPU keys, and refuses static out-of-bounds values'
run_case case_a_gpu_profile_sets_both_limits_and_records_them \
    'a GPU profile sets the power limit and the clock cap, reads them back and records them'
run_case case_a_gpu_neutral_profile_restores_what_was_set_then_makes_no_call \
    'a GPU-neutral profile restores only what the tool set, then makes no nvidia-smi call'
run_case case_an_unsupported_control_warns_and_skips_only_that_key \
    'an unsupported control or a missing range warns and skips only that key'
run_case case_an_out_of_range_value_is_refused_and_the_apply_ends_partial \
    'a value outside the driver range is refused, the rest applies, and the apply ends partial'
run_case case_a_driver_refusal_or_an_unconfirmed_write_ends_partial \
    'a driver refusal, a readback mismatch or an unconfirmed clock cap ends the apply partial'
run_case case_an_unavailable_gpu_skips_both_keys_and_keeps_the_cpu_limits \
    'no driver, two GPUs, no nvidia-smi or an unloaded module skips the GPU keys and keeps the CPU limits'
run_case case_a_restore_that_does_not_take_keeps_the_record \
    'a power restore that does not read back or a failed -rgc keeps the record and warns'
run_case case_odd_driver_answers_are_classified_by_the_contract \
    'an unaccepted bus id, exit 3 on a write and exit 9 on a write are classified per the contract'
run_case case_a_write_that_fails_or_times_out_ends_partial_and_keeps_the_record \
    'a write that exits non-zero or times out ends the apply partial and keeps its key recorded'
run_case case_a_write_is_recorded_before_it_is_sent \
    'each GPU write is recorded before it is sent, and a write the driver skips keeps the earlier record'
run_case case_a_scratch_profile_never_restores_the_gpu \
    'a powerbench scratch apply leaves the GPU as the running profile set it'
run_case case_an_untrusted_record_is_never_restored_from \
    'a symlinked or malformed record is refused with a warning and never restored from'
run_case case_status_reports_the_record_and_runs_no_gpu_write \
    'status reports the GPU limits set from the record and runs nothing but the probe'
run_case case_doctor_reports_every_gpu_limits_row \
    'doctor prints each GPU-limits row of the contract'
run_case case_repair_restores_the_gpu_limits_this_tool_set \
    'repair backs up the GPU record and restores the limits this tool set'
run_case case_a_held_lock_refuses_a_gpu_apply_before_any_gpu_call \
    'a held power lock refuses a GPU apply before any nvidia-smi call'
run_case case_the_cli_runs_nvidia_smi_with_contract_flags_only \
    'the CLI runs nvidia-smi with the contract flags only'
run_case case_the_boot_unit_opens_the_nvidia_major_only \
    'the boot unit opens the nvidia character major only, with time for the GPU calls'
run_case case_a_failed_supported_clocks_query_skips_the_clock_as_unavailable \
    'a supported-clocks query that hangs or fails skips only the clock cap as unavailable'
run_case case_a_hanging_nvidia_smi_is_unavailable_after_the_query_timeout \
    'a hanging nvidia-smi is unavailable after the 5 s query timeout'
run_case case_a_write_that_cannot_be_recorded_is_never_sent \
    'a GPU write whose record cannot be stored is not sent; the other key and the CPU limits proceed'
run_case case_a_record_that_cannot_be_rewritten_after_a_write_warns_and_the_apply_goes_on \
    'a record that cannot be rewritten after a restore or a skipped write warns and the apply goes on'

registered="$CASE_NUMBER"
defined="$(declare -F | sed -n 's/^declare -f \(case_.*\)$/\1/p' | wc -l)"
assert_eq "$defined" "$registered" 'a case_* function was defined but never registered'

if (( ${#FAILED[@]} > 0 )); then
    printf '\n%d of %d GPU cases failed:\n' "${#FAILED[@]}" "$CASE_NUMBER" >&2
    printf '  %s\n' "${FAILED[@]}" >&2
    exit 1
fi
printf 'All %d GPU cases passed.\n' "$CASE_NUMBER"
