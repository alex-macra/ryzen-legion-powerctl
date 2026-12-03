#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

# The AMD X3D preference and the CCD map: X3D_MODE against the fake amd_x3d_vcache driver,
# and the L3 map against the fake cpuN/cache tree.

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
ABSENT='the amd_x3d_vcache driver is not bound (it needs kernel 6.13 or newer and firmware that exposes the AMDI0101 device)'
SPLIT_ROW='cache CCD (96 MB L3): CPUs 0-7,16-23; frequency CCD (32 MB L3): CPUs 8-15,24-31'
SPLIT_TEXT='cache CCD 0-7,16-23 (96 MB L3), frequency CCD 8-15,24-31 (32 MB L3)'

run_case() {
    local fn="$1" description="$2" rc=0
    CASE_NUMBER=$((CASE_NUMBER + 1))
    [[ -z "$FILTER" || "$fn" == *"$FILTER"* ]] || return 0
    printf 'Test X%d: %s\n' "$CASE_NUMBER" "$description"
    set +e
    (
        set -Eeuo pipefail
        FAKE_ROOT_DIR="$SUITE_TMP/case$CASE_NUMBER"
        mkdir -p "$FAKE_ROOT_DIR"
        # shellcheck source=tests/fixtures/make-fake-root.sh
        source "$ROOT_DIR/tests/fixtures/make-fake-root.sh" "$FAKE_ROOT_DIR"
        RECORD="$STATE/x3d-mode.env"
        CTRL="$X3D_DRIVER/AMDI0101:00/amd_x3d_mode"
        "$fn"
    )
    rc=$?
    set -e
    if (( rc != 0 )); then
        printf 'FAILED: Test X%d (%s) exited %d\n\n' "$CASE_NUMBER" "$fn" "$rc" >&2
        FAILED+=("X$CASE_NUMBER $fn")
    fi
}

state_value() {
    sed -n "s/^$1=//p" "$2" 2>/dev/null | head -n1
}

applied() {
    state_value X3D_MODE_APPLIED "$STATE/last-apply.env"
}

result() {
    state_value RESULT "$STATE/last-apply.env"
}

apply_out() {
    APPLY_RC=0
    APPLY_OUT="$(run_cli "$@" 2>&1)" || APPLY_RC=$?
}

x3d_profile() {
    run_cli configure "$1" --stapm 50 --slow 55 --fast 60 --temp 80 --epp balance_performance \
        --x3d-mode "$2" >/dev/null
}

mode_now() {
    cat "$X3D_ATTR"
}

write_record() {
    printf 'MODE=%s\nPRIOR=%s\nSET_AT=2026-12-01T10:00:00+02:00\n' "$1" "$2" > "$RECORD"
}

no_record() {
    [[ ! -e "$RECORD" && ! -L "$RECORD" ]] || assert_eq 'no record' "$(cat "$RECORD" 2>&1)" "$1"
}

# Prints the X3D-mode row. A doctor run must also count every WARN row it prints, so a
# WARN row whose warning is not added to the total fails here.
x3d_row() {
    local report rc=0 total
    report="$(run_cli "${@:-doctor}" 2>&1)" || rc=$?
    if [[ "${1:-doctor}" == doctor ]]; then
        total="$(sed -n 's/^Doctor result: [0-9]* failure(s), \([0-9]*\) warning(s)\.$/\1/p' <<<"$report")"
        assert_eq "$(grep -c '^WARN ' <<<"$report" || true)" "$total" \
            "the doctor warning total does not count every WARN row: $report"
    fi
    grep -E '^(OK|WARN|FAIL) +X3D-mode ' <<<"$report" || true
}

map_row() {
    run_cli doctor 2>&1 | grep -E '^(OK|WARN|FAIL) +CCD-map ' || true
}

assert_row() {
    local status="$1" detail="$2" row="$3" message="$4"
    assert_match "$row" "$status *" "$message (row: $row)"
    assert_eq "$detail" "$(sed -E 's/^(OK|WARN|FAIL) +[^ ]+ +//' <<<"$row")" "$message"
}

# x3d_json_check MESSAGE PYTHON_EXPRESSION...: each expression holds for x, the x3d object.
x3d_json_check() {
    local message="$1" json
    shift
    json="$(run_cli status --json)"
    python3 -c '
import json, sys
doc = json.loads(sys.argv[1])
x = doc["x3d"]
for check in sys.argv[2:]:
    assert eval(check), f"{check} is false for {x!r}"
' "$json" "$@" || { printf 'FAIL: %s\n%s\n' "$message" "$json" >&2; exit 1; }
}

# The applying cases all use the split topology and the driver at MODE.
x3d_machine() {
    fake_add_l3_topology split
    fake_add_x3d_driver "${1:-frequency}"
}

set_cache_from_frequency() {
    x3d_machine frequency
    x3d_profile x3d cache
    apply_out apply x3d
    assert_eq '0' "$APPLY_RC" "the set apply failed: $APPLY_OUT"
    assert_eq 'cache' "$(mode_now)" 'the set apply did not write cache'
}

case_shipped_profiles_never_touch_the_control() {
    local file name out
    assert_eq '' "$(grep -l '^X3D_' "$ROOT_DIR"/profiles/*.conf || true)" 'a shipped profile sets an X3D key'
    assert_eq '' "$(grep -n '^X3D_' "$ROOT_DIR/config/config.conf" || true)" 'config.conf sets an X3D key'
    x3d_machine frequency
    cp "$ROOT_DIR"/profiles/*.conf "$PROFILES/"
    chmod 000 "$X3D_ATTR"
    for file in "$ROOT_DIR"/profiles/*.conf; do
        name="${file##*/}"
        name="${name%.conf}"
        out="$(run_cli apply "$name" 2>&1)" || assert_eq 'applied' "$out" "the shipped '$name' failed to apply"
        refute_contains 'X3D' "$out" "applying the shipped '$name' printed an X3D line"
        assert_eq 'unchanged' "$(applied)" "'$name' recorded an X3D outcome"
        no_record "'$name' left an X3D record"
    done
    out="$(run_cli apply --boot 2>&1)" || assert_eq 'applied' "$out" 'the boot apply of a shipped profile failed'
    refute_contains 'X3D' "$out" 'a boot apply of a shipped profile printed an X3D line'
    chmod 0644 "$X3D_ATTR"
    assert_eq 'frequency' "$(mode_now)" 'a shipped profile changed the mode'
}

case_configure_round_trips_the_key_and_refuses_bad_values() {
    local show value out
    x3d_profile x3d cache
    assert_file_contains 'X3D_MODE=cache' "$PROFILES/x3d.conf" 'configure did not write X3D_MODE'
    show="$(run_cli show x3d)"
    assert_eq 'X3D mode:        cache' "$(grep -A1 '^GPU clock max:' <<<"$show" | tail -n1)" \
        'show does not print the X3D mode right after the GPU clock cap'
    assert_contains 'X3D mode:        untouched' "$(run_cli show quiet)" 'a profile without the key is not untouched'
    run_cli configure x3d --x3d-mode '' >/dev/null
    assert_eq 'X3D_MODE=' "$(grep '^X3D_MODE=' "$PROFILES/x3d.conf")" 'an empty --x3d-mode did not clear the key'
    assert_contains 'X3D mode:        untouched' "$(run_cli show x3d)" 'a cleared key is not untouched'
    for value in Cache auto 1 'cache frequency'; do
        out="$(run_cli configure bad-x3d --stapm 50 --slow 55 --fast 60 --temp 80 --x3d-mode "$value" 2>&1 || true)"
        assert_contains "ERROR: X3D_MODE must be empty (leave the X3D preference untouched), cache or frequency (got '$value')." \
            "$out" "X3D_MODE=$value was not refused with the contract text"
        [[ ! -e "$PROFILES/bad-x3d.conf" ]] || assert_eq 'no file' 'written' "X3D_MODE=$value reached a profile"
    done
    printf 'STAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\nX3D_MODE=turbo\n' > "$PROFILES/hand.conf"
    assert_fails 'a hand-written X3D_MODE=turbo was accepted' run_cli apply hand
}

case_a_profile_sets_the_mode_records_it_and_keeps_the_result_ok() {
    set_cache_from_frequency
    assert_contains 'AMD X3D mode: cache (the scheduler prefers the larger-L3 CCD)' "$APPLY_OUT" 'no set info line'
    assert_eq 'yes' "$(applied)" 'the set outcome is not yes'
    assert_eq 'ok' "$(result)" 'a set changed the apply result'
    assert_eq 'cache' "$(state_value MODE "$RECORD")" 'the record does not hold the mode set'
    assert_eq 'frequency' "$(state_value PRIOR "$RECORD")" 'the record does not hold the prior mode'
    assert_match "$(state_value SET_AT "$RECORD")" '20[0-9][0-9]-*' 'the record has no time'
    assert_eq '644' "$(stat -c %a "$RECORD")" 'the record is not 0644'
    assert_eq 'cache' "$(state_value X3D_MODE "$STATE/last-apply.env")" 'last-apply.env does not carry X3D_MODE'
    assert_file_contains 'ryzenadj --stapm-limit=50000' "$LOG" 'the CPU limits were not applied'
    assert_match "$APPLY_OUT" "*AMD P-State EPP*AMD X3D mode*" 'the X3D step does not run after EPP'
}

case_a_mode_already_set_is_not_written_again() {
    local key out
    x3d_machine cache
    x3d_profile x3d cache
    chmod 0444 "$X3D_ATTR"
    apply_out apply x3d
    assert_eq '0' "$APPLY_RC" "an apply with the mode already set failed: $APPLY_OUT"
    assert_contains 'AMD X3D mode: cache (already set)' "$APPLY_OUT" 'no already-set line'
    refute_contains 'WARNING' "$APPLY_OUT" 'an already-set mode warned'
    assert_eq 'yes' "$(applied)" 'an already-set mode is not yes'
    no_record 'an already-set mode that this tool did not change was recorded'

    printf 'ACTIVE_PROFILE=x3d\nREAPPLY_ON=resume,ac\n' > "$ETC/config.conf"
    for key in '--event resume' '--event ac' '--boot'; do
        # shellcheck disable=SC2086
        apply_out apply $key
        assert_eq '0' "$APPLY_RC" "apply $key failed: $APPLY_OUT"
        assert_contains 'AMD X3D mode: cache (already set)' "$APPLY_OUT" "apply $key did not carry X3D_MODE"
        assert_eq 'yes' "$(applied)" "apply $key did not record the X3D outcome"
    done
    out="$(run_cli select x3d --apply 2>&1)"
    assert_contains 'AMD X3D mode: cache (already set)' "$out" 'select --apply did not carry X3D_MODE'
}

case_a_neutral_profile_restores_what_was_set_then_touches_nothing() {
    set_cache_from_frequency
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "the restoring apply failed: $APPLY_OUT"
    assert_contains 'AMD X3D mode restored to frequency.' "$APPLY_OUT" 'no restore line'
    assert_eq 'frequency' "$(mode_now)" 'the prior mode was not written back'
    assert_eq 'restored' "$(applied)" 'the restore outcome is not restored'
    no_record 'the record stayed after the restore'
    chmod 000 "$X3D_ATTR"
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a neutral apply after the restore failed: $APPLY_OUT"
    refute_contains 'X3D' "$APPLY_OUT" 'a neutral apply with nothing recorded printed an X3D line'
    assert_eq 'unchanged' "$(applied)" 'a neutral apply with nothing recorded has an outcome'
}

case_a_restore_that_does_not_take_keeps_the_record() {
    local setup
    for setup in rejected absent; do
        rm -f "$RECORD"
        rm -rf "$X3D_DRIVER" "${X3D_ATTR%/*}"
        fake_add_x3d_driver cache
        write_record cache frequency
        cp "$RECORD" "$FAKE_ROOT_DIR/record.before"
        case "$setup" in
            rejected) chmod 0444 "$X3D_ATTR" ;;
            absent) rm -rf "$X3D_DRIVER" ;;
        esac
        apply_out apply quiet
        assert_eq '0' "$APPLY_RC" "a restore that did not take ($setup) failed the apply: $APPLY_OUT"
        if [[ "$setup" == rejected ]]; then
            assert_contains "WARNING: Could not restore the X3D mode legion-powerctl set (cache): $CTRL reads 'cache'; it stays until the next apply or a reboot." \
                "$APPLY_OUT" 'a rejected restore did not warn with the readback'
            assert_eq 'cache' "$(mode_now)" 'a rejected restore changed the mode'
        else
            assert_contains "WARNING: Could not restore the X3D mode legion-powerctl set (cache): $ABSENT; it stays until the next apply or a reboot." \
                "$APPLY_OUT" 'a restore with no driver did not warn with the reason'
        fi
        refute_contains 'AMD X3D mode restored' "$APPLY_OUT" "a restore that did not take ($setup) claimed success"
        assert_eq 'restore_failed' "$(applied)" "a restore that did not take ($setup) is not restore_failed"
        assert_eq 'ok' "$(result)" "a restore that did not take ($setup) changed the apply result"
        assert_eq "$(cat "$FAKE_ROOT_DIR/record.before")" "$(cat "$RECORD")" \
            "a restore that did not take ($setup) did not keep the record"
    done
}

case_a_mode_already_in_force_drops_a_stale_record() {
    x3d_machine frequency
    x3d_profile freq frequency
    write_record cache frequency
    apply_out apply freq
    assert_eq '0' "$APPLY_RC" "an apply over a stale record failed: $APPLY_OUT"
    assert_contains 'AMD X3D mode: frequency (already set)' "$APPLY_OUT" 'no already-set line over a stale record'
    assert_eq 'yes' "$(applied)" 'an already-set mode over a stale record is not yes'
    no_record 'a record whose mode is no longer in force stayed'

    write_record cache frequency
    mv "$RECORD" "$FAKE_ROOT_DIR/elsewhere.env"
    ln -s "$FAKE_ROOT_DIR/elsewhere.env" "$RECORD"
    apply_out apply freq
    assert_eq '0' "$APPLY_RC" "an apply beside a symlinked record failed: $APPLY_OUT"
    assert_contains "WARNING: Could not remove $RECORD: it is not a regular file, so status and later applies ignore it." \
        "$APPLY_OUT" 'a symlinked record was not refused for removal'
    [[ -L "$RECORD" ]] || assert_eq 'the symlink kept' 'removed' 'a symlinked record was removed'
    assert_file_contains 'MODE=cache' "$FAKE_ROOT_DIR/elsewhere.env" 'the symlink target was changed'
}

case_an_outside_change_is_released_not_overwritten() {
    set_cache_from_frequency
    printf 'frequency\n' > "$X3D_ATTR"
    chmod 0444 "$X3D_ATTR"
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a released apply failed: $APPLY_OUT"
    assert_contains 'The X3D mode reads frequency, changed outside legion-powerctl after it set cache; left as it is.' \
        "$APPLY_OUT" 'no released line'
    assert_eq 'released' "$(applied)" 'the outcome is not released'
    assert_eq 'ok' "$(result)" 'a release changed the apply result'
    no_record 'the record stayed after an outside change'

    chmod 0644 "$X3D_ATTR"
    printf 'cache\n' > "$X3D_ATTR"
    write_record cache frequency
    x3d_profile freq frequency
    printf 'frequency\n' > "$X3D_ATTR"
    apply_out apply x3d
    assert_eq 'cache' "$(mode_now)" 'the set after an outside change did not write cache'
    assert_eq 'frequency' "$(state_value PRIOR "$RECORD")" 'the prior is not the mode found after the outside change'
}

case_switching_back_to_the_prior_mode_drops_the_record() {
    set_cache_from_frequency
    x3d_profile freq frequency
    apply_out apply freq
    assert_eq '0' "$APPLY_RC" "the switch back failed: $APPLY_OUT"
    assert_contains 'AMD X3D mode: frequency (the scheduler prefers the higher-frequency CCD)' "$APPLY_OUT" \
        'no frequency info line'
    assert_eq 'frequency' "$(mode_now)" 'the switch back did not write frequency'
    assert_eq 'yes' "$(applied)" 'the switch back is not yes'
    no_record 'a switch back to the prior mode kept the record'

    apply_out apply x3d
    assert_eq 'frequency' "$(state_value PRIOR "$RECORD")" 'a second set lost the prior mode'
    apply_out apply x3d
    assert_contains 'AMD X3D mode: cache (already set)' "$APPLY_OUT" 'a repeat set was written again'
    assert_eq 'frequency' "$(state_value PRIOR "$RECORD")" 'a repeat set lost the prior mode'
}

case_an_unusable_control_warns_skips_and_the_cpu_applies() {
    local reason
    fake_add_l3_topology split
    x3d_profile x3d cache
    for setup in none auto two symlink long control; do
        rm -rf "$X3D_DRIVER" "${X3D_ATTR%/*}" "$FAKE_ROOT_DIR/elsewhere"
        : > "$LOG"
        case "$setup" in
            none) reason="$ABSENT" ;;
            auto)
                fake_add_x3d_driver auto
                reason="$CTRL reads 'auto', not cache or frequency"
                ;;
            two)
                fake_add_x3d_driver frequency
                ln -s ../../../../devices/platform/AMDI0101:00 "$X3D_DRIVER/AMDI0101:01"
                reason='more than one amd_x3d_vcache device'
                ;;
            symlink)
                fake_add_x3d_driver frequency
                mkdir -p "$FAKE_ROOT_DIR/elsewhere"
                printf 'frequency\n' > "$FAKE_ROOT_DIR/elsewhere/mode"
                rm -f "$X3D_ATTR"
                ln -s "$FAKE_ROOT_DIR/elsewhere/mode" "$X3D_ATTR"
                reason="$CTRL is not a regular readable sysfs attribute"
                ;;
            long)
                fake_add_x3d_driver frequency
                printf 'x%.0s' {1..40} > "$X3D_ATTR"
                printf '\n' >> "$X3D_ATTR"
                reason="$CTRL reads '$(printf 'x%.0s' {1..32})', not cache or frequency"
                ;;
            control)
                fake_add_x3d_driver frequency
                printf 'au\001t\033o\n' > "$X3D_ATTR"
                reason="$CTRL reads 'auto', not cache or frequency"
                ;;
        esac
        apply_out apply x3d
        assert_eq '0' "$APPLY_RC" "an unusable control ($setup) failed the apply: $APPLY_OUT"
        assert_contains "WARNING: X3D_MODE=cache was skipped: $reason; the CPU limits still apply." "$APPLY_OUT" \
            "an unusable control ($setup) did not warn with its reason"
        assert_eq 'unsupported' "$(applied)" "an unusable control ($setup) is not unsupported"
        assert_eq 'ok' "$(result)" "an unusable control ($setup) changed the apply result"
        assert_file_contains 'ryzenadj --stapm-limit=50000' "$LOG" "the CPU limits were not applied ($setup)"
        no_record "an unusable control ($setup) was recorded"
        [[ "$setup" != symlink ]] || \
            assert_eq 'frequency' "$(cat "$FAKE_ROOT_DIR/elsewhere/mode")" 'a symlinked control was written through'
    done
}

case_a_write_the_kernel_rejects_is_no_and_leaves_no_record() {
    x3d_machine frequency
    x3d_profile x3d cache
    chmod 0444 "$X3D_ATTR"
    apply_out apply x3d
    assert_eq '0' "$APPLY_RC" "a rejected write failed the apply: $APPLY_OUT"
    assert_contains "WARNING: X3D_MODE=cache did not take: $CTRL reads 'frequency'; the CPU limits still apply." \
        "$APPLY_OUT" 'a rejected write did not warn'
    assert_eq 'no' "$(applied)" 'a rejected write is not no'
    assert_eq 'ok' "$(result)" 'a rejected write changed the apply result'
    no_record 'a rejected write left a record'
    assert_contains "Profile 'x3d' applied successfully." "$APPLY_OUT" 'a rejected write changed the final message'
}

# A driver that accepts the write but keeps its mode, as when the firmware call fails
# quietly. The CLI inherits a printf function that, for the one write of cache to the
# control, writes frequency instead and returns 0, so only the readback can tell.
case_a_write_that_succeeds_but_does_not_take_is_no() {
    local -a LEGION_TEST_ENV
    x3d_machine frequency
    x3d_profile x3d cache
    LEGION_TEST_ENV=("BASH_FUNC_printf%%=() { if [[ \"\${1-}\" == '%s\\n' && \"\${2-}\" == cache && /dev/stdout -ef $(printf '%q' "$X3D_ATTR") ]]; then builtin printf 'frequency\\n'; else builtin printf \"\$@\"; fi; }")
    apply_out apply x3d
    assert_eq '0' "$APPLY_RC" "a write that did not take failed the apply: $APPLY_OUT"
    assert_contains "WARNING: X3D_MODE=cache did not take: $CTRL reads 'frequency'; the CPU limits still apply." \
        "$APPLY_OUT" 'a write that succeeded but read back frequency did not warn'
    refute_contains 'AMD X3D mode: cache' "$APPLY_OUT" 'a write that did not take claimed success'
    assert_eq 'no' "$(applied)" 'a write that succeeded but did not take is not no'
    assert_eq 'ok' "$(result)" 'a write that did not take changed the apply result'
    assert_eq 'frequency' "$(mode_now)" 'the shim did not keep the old mode'
    no_record 'a write that did not take left a record'
}

# The same driver on the restore path: the write of the prior mode returns 0, but the
# control still reads the mode this tool set, so the record must stay for a later apply.
case_a_restore_that_succeeds_but_does_not_take_keeps_the_record() {
    local -a LEGION_TEST_ENV
    set_cache_from_frequency
    cp "$RECORD" "$FAKE_ROOT_DIR/record.before"
    LEGION_TEST_ENV=("BASH_FUNC_printf%%=() { if [[ \"\${1-}\" == '%s\\n' && \"\${2-}\" == frequency && /dev/stdout -ef $(printf '%q' "$X3D_ATTR") ]]; then builtin printf 'cache\\n'; else builtin printf \"\$@\"; fi; }")
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a restore that did not take failed the apply: $APPLY_OUT"
    assert_contains "WARNING: Could not restore the X3D mode legion-powerctl set (cache): $CTRL reads 'cache'; it stays until the next apply or a reboot." \
        "$APPLY_OUT" 'a restore that succeeded but read back cache did not warn'
    refute_contains 'AMD X3D mode restored' "$APPLY_OUT" 'a restore that did not take claimed success'
    assert_eq 'restore_failed' "$(applied)" 'a restore that succeeded but did not take is not restore_failed'
    assert_eq 'ok' "$(result)" 'a restore that did not take changed the apply result'
    assert_eq 'cache' "$(mode_now)" 'the shim did not keep the mode this tool set'
    assert_eq "$(cat "$FAKE_ROOT_DIR/record.before")" "$(cat "$RECORD" 2>&1)" \
        'a restore that did not take did not keep the record'
}

case_a_mode_that_cannot_be_recorded_is_not_written() {
    x3d_machine frequency
    x3d_profile x3d cache
    mkdir -p "$RECORD"
    apply_out apply x3d
    assert_eq '0' "$APPLY_RC" "an unrecordable mode failed the apply: $APPLY_OUT"
    assert_contains "WARNING: X3D_MODE=cache was skipped: it could not be recorded in $STATE/x3d-mode.env, so a later apply could not undo it; the CPU limits still apply." \
        "$APPLY_OUT" 'an unrecordable mode did not warn with the record path'
    assert_eq 'unavailable' "$(applied)" 'an unrecordable mode is not unavailable'
    assert_eq 'frequency' "$(mode_now)" 'an unrecordable mode was written'
    assert_eq 'ok' "$(result)" 'an unrecordable mode changed the apply result'
}

case_an_untrusted_record_is_never_restored_from() {
    local row
    x3d_machine cache
    write_record cache frequency
    mv "$RECORD" "$FAKE_ROOT_DIR/elsewhere.env"
    ln -s "$FAKE_ROOT_DIR/elsewhere.env" "$RECORD"
    apply_out apply quiet
    assert_eq '0' "$APPLY_RC" "a symlinked record failed the apply: $APPLY_OUT"
    assert_contains "WARNING: Ignoring $RECORD: it is a symlink, not a regular file or not in the form this tool writes, so no X3D mode is restored from it." \
        "$APPLY_OUT" 'a symlinked record was not refused with a warning'
    assert_eq 'cache' "$(mode_now)" 'a symlinked record was restored from'
    x3d_json_check 'status trusted a symlinked record' 'x["mode_set"] is None'
    assert_row OK "cache, the driver's current preference; the active profile leaves it untouched" "$(x3d_row)" \
        'doctor trusted a symlinked record'
    rm -f "$RECORD"

    for row in 'MODE=turbo' 'PRIOR=auto' 'SET_AT=a;b' 'MODE='; do
        write_record cache frequency
        sed -i "s/^${row%%=*}=.*/$row/" "$RECORD"
        apply_out apply quiet
        assert_eq '0' "$APPLY_RC" "a malformed record ($row) failed the apply: $APPLY_OUT"
        assert_contains 'WARNING: Ignoring' "$APPLY_OUT" "a malformed record ($row) was not refused with a warning"
        assert_eq 'cache' "$(mode_now)" "a malformed record ($row) was restored from"
        x3d_json_check "status trusted a malformed record ($row)" 'x["mode_set"] is None'
        refute_contains 'still set by an earlier apply' "$(x3d_row)" "doctor trusted a malformed record ($row)"
    done
}

case_dry_runs_change_nothing() {
    x3d_machine frequency
    x3d_profile x3d cache
    apply_out apply x3d --dry-run
    assert_eq '0' "$APPLY_RC" "the set dry run failed: $APPLY_OUT"
    assert_contains "DRY RUN: write cache to $(printf '%q' "$CTRL")" "$APPLY_OUT" 'the set dry run did not preview the write'
    assert_eq 'frequency' "$(mode_now)" 'the set dry run wrote the mode'
    no_record 'the set dry run wrote a record'

    printf 'cache\n' > "$X3D_ATTR"
    write_record cache frequency
    cp "$RECORD" "$FAKE_ROOT_DIR/record.before"
    chmod 000 "$X3D_ATTR"
    apply_out apply quiet --dry-run
    assert_eq '0' "$APPLY_RC" "the restore dry run failed: $APPLY_OUT"
    assert_contains 'DRY RUN: would restore the X3D mode to frequency if it still reads cache' "$APPLY_OUT" \
        'the restore dry run did not preview the restore'
    chmod 0644 "$X3D_ATTR"
    assert_eq 'cache' "$(mode_now)" 'the restore dry run wrote the mode'
    assert_eq "$(cat "$FAKE_ROOT_DIR/record.before")" "$(cat "$RECORD")" 'the restore dry run changed the record'
}

case_a_held_lock_refuses_the_apply_before_the_mode_changes() {
    local lock_fd rc=0 out
    x3d_machine frequency
    x3d_profile x3d cache
    (umask 077 && : >> "$STATE/power-v2.lock")
    exec {lock_fd}< "$STATE/power-v2.lock"
    flock -n "$lock_fd"
    out="$(exec {lock_fd}<&-; run_cli apply x3d 2>&1)" || rc=$?
    flock -u "$lock_fd"
    exec {lock_fd}<&-
    assert_eq '1' "$rc" "an X3D apply ran beside a held lock: $out"
    assert_contains 'Another power operation is already running' "$out" 'the held lock was not named'
    assert_eq 'frequency' "$(mode_now)" 'a refused apply changed the mode'
    no_record 'a refused apply wrote a record'
}

case_a_scratch_profile_never_restores_the_mode() {
    set_cache_from_frequency
    cp "$RECORD" "$FAKE_ROOT_DIR/record.before"
    apply_out configure powerbench-x --stapm 45 --slow 50 --fast 55 --temp 75 --apply
    assert_eq '0' "$APPLY_RC" "the scratch apply failed: $APPLY_OUT"
    refute_contains 'X3D' "$APPLY_OUT" 'a scratch apply printed an X3D line'
    assert_eq 'cache' "$(mode_now)" 'a scratch apply restored the mode'
    assert_eq "$(cat "$FAKE_ROOT_DIR/record.before")" "$(cat "$RECORD")" 'a scratch apply changed the record'
    assert_eq 'unchanged' "$(applied)" 'a scratch apply recorded an X3D outcome'
}

case_repair_plans_and_restores_the_mode_this_tool_set() {
    local out backup
    set_cache_from_frequency
    out="$(run_cli repair balanced-plus --dry-run 2>&1)"
    assert_contains 'Repair plan: the X3D mode this tool set is restored to frequency.' "$out" \
        'the repair plan did not mention the X3D restore'
    assert_contains 'DRY RUN: would restore the X3D mode to frequency if it still reads cache' "$out" \
        'the repair dry run did not preview the restore'
    assert_eq 'cache' "$(mode_now)" 'the repair dry run changed the mode'
    out="$(run_cli repair balanced-plus 2>&1)" || assert_eq 'repaired' "$out" 'repair failed'
    assert_contains 'AMD X3D mode restored to frequency.' "$out" 'repair did not restore the mode'
    assert_eq 'frequency' "$(mode_now)" 'repair did not write the prior mode'
    no_record 'repair left the record'
    backup="$(find "$LIB/backups" -name x3d-mode.env -print)"
    [[ -n "$backup" ]] || assert_eq 'a backup of x3d-mode.env' 'none' 'repair did not back up the X3D record'
    assert_file_contains 'MODE=cache' "$backup" 'the backup is not the record'
}

case_the_l3_map_reports_each_layout_and_never_a_partial_one() {
    local n broken file value
    x3d_json_check 'the default root is not unreadable' \
        'x == {"layout": "unreadable", "cache_cpus": None, "frequency_cpus": None, "l3_groups": [], "mode": None, "mode_detail": "'"$ABSENT"'", "mode_set": None}' \
        'list(x) == ["layout", "cache_cpus", "frequency_cpus", "l3_groups", "mode", "mode_detail", "mode_set"]'
    assert_row OK 'no usable L3 cache data under cpuN/cache, so no CCD map' "$(map_row)" 'the default root map row'

    fake_add_l3_topology split
    x3d_json_check 'the split map is not the contract value' \
        'x["layout"] == "split" and x["cache_cpus"] == "0-7,16-23" and x["frequency_cpus"] == "8-15,24-31"' \
        'x["l3_groups"] == [{"cpus": "0-7,16-23", "l3_kb": 98304}, {"cpus": "8-15,24-31", "l3_kb": 32768}]'
    assert_row OK "$SPLIT_ROW" "$(map_row)" 'the split map row'

    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology uniform
    x3d_json_check 'the uniform map is not the contract value' \
        'x["layout"] == "uniform" and x["cache_cpus"] is None and x["frequency_cpus"] is None' \
        'x["l3_groups"] == [{"cpus": "0-7,16-23", "l3_kb": 32768}, {"cpus": "8-15,24-31", "l3_kb": 32768}]'
    assert_row OK 'no 3D V-Cache split; L3 groups: CPUs 0-7,16-23 (32 MB), CPUs 8-15,24-31 (32 MB)' "$(map_row)" \
        'the uniform map row'

    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology split
    for n in 8 9 10 11 12 13 14 15; do printf '8-15\n' > "$SYSFS/cpu$n/cache/index3/shared_cpu_list"; done
    for n in 24 25 26 27 28 29 30 31; do
        printf '24-31\n' > "$SYSFS/cpu$n/cache/index3/shared_cpu_list"
        printf '16384K\n' > "$SYSFS/cpu$n/cache/index3/size"
    done
    x3d_json_check 'three L3 sizes are not mixed' \
        'x["layout"] == "mixed" and x["cache_cpus"] is None and x["frequency_cpus"] is None' \
        '[g["cpus"] for g in x["l3_groups"]] == ["0-7,16-23", "8-15", "24-31"]' \
        '[g["l3_kb"] for g in x["l3_groups"]] == [98304, 32768, 16384]'
    assert_row OK 'L3 groups of more than two sizes, so no cache/frequency map: CPUs 0-7,16-23 (96 MB), CPUs 8-15 (32 MB), CPUs 24-31 (16 MB)' \
        "$(map_row)" 'the mixed map row'

    # Only a CPU no group covers yet is opened, so a broken frequency CCD entry is written
    # to every CPU of that CCD; cpu0 is always opened first.
    for broken in 'size 96MB' 'shared_cpu_list 7-15,24-31' 'shared_cpu_list 9-15,24-31' \
            'shared_cpu_list 15-8' 'shared_cpu_list 24-31,8-15' 'shared_cpu_list 8-15;24-31' \
            'shared_cpu_list 8-9000' 'size 32768'; do
        rm -rf "$SYSFS"/cpu*/cache
        fake_add_l3_topology split
        read -r file value <<<"$broken"
        for n in 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31; do
            printf '%s\n' "$value" > "$SYSFS/cpu$n/cache/index3/$file"
        done
        x3d_json_check "a broken entry ($broken) is not unreadable" \
            'x["layout"] == "unreadable" and x["l3_groups"] == [] and x["cache_cpus"] is None'
        assert_row OK 'no usable L3 cache data under cpuN/cache, so no CCD map' "$(map_row)" \
            "a broken entry ($broken) gave a map row"
    done

    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology split
    printf '96MB\n' > "$SYSFS/cpu0/cache/index3/size"
    x3d_json_check 'a malformed size on cpu0 is not unreadable' 'x["layout"] == "unreadable" and x["l3_groups"] == []'

    # A list of the wrong shape on 8-15 alone, with 24-31 its own group, so no overlap hides
    # it: read part by part, 8-12-15 would pass as 8-15.
    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology split
    for n in {8..15}; do printf '8-12-15\n' > "$SYSFS/cpu$n/cache/index3/shared_cpu_list"; done
    for n in {24..31}; do printf '24-31\n' > "$SYSFS/cpu$n/cache/index3/shared_cpu_list"; done
    x3d_json_check 'a list shaped 8-12-15 is not unreadable' \
        'x["layout"] == "unreadable" and x["l3_groups"] == [] and x["frequency_cpus"] is None'

    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology split
    for n in {0..31}; do mv "$SYSFS/cpu$n/cache/index3" "$SYSFS/cpu$n/cache/index9"; done
    x3d_json_check 'the L3 was found by its index number, not its level' \
        'x["layout"] == "split" and x["cache_cpus"] == "0-7,16-23" and x["frequency_cpus"] == "8-15,24-31"'
}

case_the_l3_map_orders_and_labels_groups_from_the_data_alone() {
    local n broken row=""
    # The larger L3 on the CCD of the higher CPUs: the roles follow the sizes, not the order.
    fake_add_l3_topology split
    for n in {0..7} {16..23}; do printf '32768K\n' > "$SYSFS/cpu$n/cache/index3/size"; done
    for n in {8..15} {24..31}; do printf '98304K\n' > "$SYSFS/cpu$n/cache/index3/size"; done
    x3d_json_check 'the cache CCD on the higher CPUs is mislabelled' \
        'x["layout"] == "split" and x["cache_cpus"] == "8-15,24-31" and x["frequency_cpus"] == "0-7,16-23"' \
        'x["l3_groups"] == [{"cpus": "0-7,16-23", "l3_kb": 32768}, {"cpus": "8-15,24-31", "l3_kb": 98304}]'
    assert_row OK 'cache CCD (96 MB L3): CPUs 8-15,24-31; frequency CCD (32 MB L3): CPUs 0-7,16-23' "$(map_row)" \
        'the split row with the cache CCD on the higher CPUs'

    # One L3 per CPU, as on a VM: the glob visits cpu10 before cpu2, the groups come out in
    # CPU order, and a size that is not whole megabytes reads in KB.
    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology uniform
    for n in {0..31}; do
        printf '%s\n' "$n" > "$SYSFS/cpu$n/cache/index3/shared_cpu_list"
        printf '1536K\n' > "$SYSFS/cpu$n/cache/index3/size"
        row+="${row:+, }CPUs $n (1536 KB)"
    done
    x3d_json_check 'per-CPU L3 groups are not in CPU order' \
        'x["layout"] == "uniform" and x["cache_cpus"] is None' \
        '[g["cpus"] for g in x["l3_groups"]] == [str(n) for n in range(32)]' \
        'all(g["l3_kb"] == 1536 for g in x["l3_groups"])'
    assert_row OK "no 3D V-Cache split; L3 groups: $row" "$(map_row)" 'the per-CPU uniform row'

    # A cpuN directory past the kernel's CPU limit is never opened, so its L3 neither adds a
    # group nor makes the map unreadable.
    rm -rf "$SYSFS"/cpu*/cache
    fake_add_l3_topology split
    mkdir -p "$SYSFS/cpu9000/cache/index3"
    printf '3\n' > "$SYSFS/cpu9000/cache/index3/level"
    printf '32768K\n' > "$SYSFS/cpu9000/cache/index3/size"
    printf '9000\n' > "$SYSFS/cpu9000/cache/index3/shared_cpu_list"
    x3d_json_check 'a cpu9000 directory changed the map' \
        'x["layout"] == "split" and x["cache_cpus"] == "0-7,16-23" and x["frequency_cpus"] == "8-15,24-31"' \
        'x["l3_groups"] == [{"cpus": "0-7,16-23", "l3_kb": 98304}, {"cpus": "8-15,24-31", "l3_kb": 32768}]'
    rm -rf "$SYSFS/cpu9000"

    # A list that leaves out its own CPU, overlapping nothing, and a CPU number past the
    # kernel's limit, each make the whole map unreadable.
    for broken in '0 1-7,16-23' '10 8-15,24-31,8192'; do
        rm -rf "$SYSFS"/cpu*/cache
        fake_add_l3_topology split
        printf '%s\n' "${broken#* }" > "$SYSFS/cpu${broken%% *}/cache/index3/shared_cpu_list"
        x3d_json_check "a broken list (cpu$broken) is not unreadable" \
            'x["layout"] == "unreadable" and x["l3_groups"] == [] and x["cache_cpus"] is None'
    done
}

case_status_text_shows_the_map_and_mode_only_when_there_is_one() {
    local text
    assert_eq '' "$(run_cli status | grep '^X3D:' || true)" 'the default root printed an X3D line'
    fake_add_x3d_driver frequency
    assert_eq 'X3D:             no cache/frequency CCD split in sysfs; mode frequency' \
        "$(run_cli status | grep -A1 '^CPU EPP:' | tail -n1)" 'the line with a mode and no split'
    rm -rf "$X3D_DRIVER"
    fake_add_l3_topology split
    assert_eq "X3D:             $SPLIT_TEXT; mode not available" \
        "$(run_cli status | grep -A1 '^CPU EPP:' | tail -n1)" 'the line with a split and no mode'
    fake_add_x3d_driver frequency
    assert_eq "X3D:             $SPLIT_TEXT; mode frequency" \
        "$(run_cli status | grep -A1 '^CPU EPP:' | tail -n1)" 'the line with a split and a mode'
    x3d_profile x3d cache
    run_cli apply x3d >/dev/null
    text="$(run_cli status)"
    assert_eq "X3D:             $SPLIT_TEXT; mode cache (set by legion-powerctl, was frequency)" \
        "$(grep -A1 '^CPU EPP:' <<<"$text" | tail -n1)" 'the line with a mode this tool set'
    x3d_json_check 'status --json did not carry the mode set' \
        'x["mode"] == "cache" and x["mode_detail"] is None' \
        'x["mode_set"]["mode"] == "cache" and x["mode_set"]["prior"] == "frequency" and x["mode_set"]["set_at"]' \
        'list(x["mode_set"]) == ["mode", "prior", "set_at"]'
}

case_doctor_prints_each_x3d_mode_row() {
    local report warnings
    assert_row OK "not available: $ABSENT; X3D_MODE would be skipped" "$(x3d_row)" 'no key, absent'
    x3d_machine frequency
    assert_row OK "frequency, the driver's current preference; the active profile leaves it untouched" "$(x3d_row)" \
        'no key, ok'
    printf 'auto\n' > "$X3D_ATTR"
    assert_row WARN "$CTRL reads 'auto', not cache or frequency" "$(x3d_row)" 'no key, unusable'
    printf 'cache\n' > "$X3D_ATTR"
    write_record cache frequency
    assert_row WARN "cache is still set by an earlier apply; applying 'balanced-plus' restores frequency" "$(x3d_row)" \
        'no key, record in force'
    rm -f "$RECORD"
    printf 'frequency\n' > "$X3D_ATTR"

    x3d_profile x3d cache
    run_cli apply x3d >/dev/null
    printf 'ACTIVE_PROFILE=x3d\n' > "$ETC/config.conf"
    assert_row OK 'cache, as the active profile sets' "$(x3d_row)" 'key, live equal'
    report="$(run_cli doctor 2>&1)" || true
    warnings="$(sed -n 's/^Doctor result: 0 failure(s), \([0-9]*\) warning(s)\.$/\1/p' <<<"$report")"
    [[ -n "$warnings" ]] || assert_eq 'a doctor result with no failure' "$report" 'doctor failed with the mode in force'
    assert_eq 'Limits CCD-map X3D-mode GPU' \
        "$(sed -n 's/^\(OK\|WARN\|FAIL\) *\([^ ]*\) .*/\2/p' <<<"$report" | grep -A3 '^Limits$' | tr '\n' ' ' | sed 's/ $//')" \
        'the X3D rows are not right after Limits and before the GPU rows'
    assert_eq '1' "$(grep -c ' CCD-map ' <<<"$report")" 'CCD-map was not printed exactly once'
    assert_eq '1' "$(grep -c ' X3D-mode ' <<<"$report")" 'X3D-mode was not printed exactly once'

    printf 'frequency\n' > "$X3D_ATTR"
    assert_row WARN "X3D_MODE=cache but the driver reports frequency; re-run 'legion-powerctl apply'" "$(x3d_row)" \
        'key, live differs'
    report="$(run_cli doctor 2>&1)" || true
    assert_contains "Doctor result: 0 failure(s), $(( warnings + 1 )) warning(s)." "$report" \
        'the X3D-mode WARN was not counted'
    assert_row WARN 'X3D_MODE=cache but the driver reports frequency; enabling the service applies it' "$(x3d_row enable)" \
        'key, live differs, before enable'

    rm -rf "$X3D_DRIVER"
    assert_row WARN "the active profile sets X3D_MODE=cache but $ABSENT; apply skips it" "$(x3d_row)" 'key, absent'

    printf 'ACTIVE_PROFILE=x3d\n' > "$ETC/config.conf"
    printf 'STAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\nX3D_MODE=turbo\n' > "$PROFILES/x3d.conf"
    fake_add_x3d_driver frequency
    assert_row OK "frequency, the driver's current preference; the active profile leaves it untouched" "$(x3d_row)" \
        'an invalid profile was not taken as setting no key'

    x3d_profile x3d cache
    printf 'ACTIVE_PROFILE=quiet\nAC_PROFILE=x3d\n' > "$ETC/config.conf"
    assert_row WARN "X3D_MODE=cache but the driver reports frequency; re-run 'legion-powerctl apply'" "$(x3d_row)" \
        'on AC the row does not judge the AC profile'
    printf '0\n' > "$POWER_SUPPLY/ADP0/online"
    assert_row OK "frequency, the driver's current preference; the active profile leaves it untouched" "$(x3d_row)" \
        'on battery the row does not judge ACTIVE_PROFILE'
}

case_read_only_commands_change_nothing() {
    local before after
    set_cache_from_frequency
    chmod 0444 "$X3D_ATTR"
    run_cli status >/dev/null
    before="$(cd "$STATE" && find . -type f ! -name live-limits.env -printf '%p %m\n' -exec cat {} \; | LC_ALL=C sort)"
    run_cli status >/dev/null
    run_cli status --json >/dev/null
    run_cli doctor >/dev/null 2>&1 || true
    run_cli show x3d >/dev/null
    run_cli list >/dev/null
    after="$(cd "$STATE" && find . -type f ! -name live-limits.env -printf '%p %m\n' -exec cat {} \; | LC_ALL=C sort)"
    assert_eq "$before" "$after" 'a read-only command changed the state directory'
    assert_eq 'cache' "$(mode_now)" 'a read-only command changed the mode'
    assert_eq '444' "$(stat -c %a "$X3D_ATTR")" 'a read-only command changed the attribute mode'
}

case_the_map_reader_forks_nothing_per_cpu() {
    local cli="$ROOT_DIR/bin/legion-powerctl" body
    body="$(sed -n '/^x3d_map_probe() {$/,/^}$/p' "$cli")"
    [[ -n "$body" ]] || assert_eq 'x3d_map_probe' 'missing' 'the map reader could not be read out of the CLI'
    assert_eq '' "$(grep -nE '\$\([^(]|`|[^|]\| [a-z]' <<<"$body" || true)" 'the map reader runs a subshell or a pipeline'
    body="$(sed -n '/^x3d_probe() {$/,/^}$/p' "$cli")"
    [[ -n "$body" ]] || assert_eq 'x3d_probe' 'missing' 'the control reader could not be read out of the CLI'
    assert_eq '' "$(grep -nE '\$\([^(]|`|[^|]\| [a-z]' <<<"$body" || true)" 'the control reader runs a subshell or a pipeline'
    body="$(sed -n '/^x3d_groups_text() {$/,/^}$/p' "$cli")"
    [[ -n "$body" ]] || assert_eq 'x3d_groups_text' 'missing' 'the group text could not be read out of the CLI'
    assert_eq '' "$(grep -nE '\$\([^(]|`|[^|]\| [a-z]' <<<"$body" || true)" 'the group text runs a subshell per group'
    assert_eq 'readonly X3D_DRIVER_DIR="${LEGION_POWERCTL_X3D_DRIVER_DIR:-/sys/bus/platform/drivers/amd_x3d_vcache}"' \
        "$(grep '^readonly X3D_DRIVER_DIR=' "$cli")" 'the driver directory is not a readonly default'
}

run_case case_shipped_profiles_never_touch_the_control \
    'shipped profiles stay X3D-neutral and never open the control'
run_case case_configure_round_trips_the_key_and_refuses_bad_values \
    'configure writes, shows and clears X3D_MODE and refuses anything but cache or frequency'
run_case case_a_profile_sets_the_mode_records_it_and_keeps_the_result_ok \
    'a profile with X3D_MODE writes it after EPP, records the prior mode, and the result stays ok'
run_case case_a_mode_already_set_is_not_written_again \
    'a mode already in force is not written again, on every apply path'
run_case case_a_neutral_profile_restores_what_was_set_then_touches_nothing \
    'a profile without the key restores the prior mode once, then touches nothing'
run_case case_a_restore_that_does_not_take_keeps_the_record \
    'a restore the kernel rejects or with no driver is restore_failed and keeps the record'
run_case case_a_mode_already_in_force_drops_a_stale_record \
    'a mode already in force drops a stale record, but never removes a symlinked one'
run_case case_an_outside_change_is_released_not_overwritten \
    'a mode changed outside the tool is released, never overwritten'
run_case case_switching_back_to_the_prior_mode_drops_the_record \
    'setting the prior mode back drops the record, and repeat sets keep the first prior'
run_case case_an_unusable_control_warns_skips_and_the_cpu_applies \
    'no driver, a bad value, two devices, a symlink, a long value or control characters warn and skip'
run_case case_a_write_the_kernel_rejects_is_no_and_leaves_no_record \
    'a write the kernel rejects is no, with exit 0 and no record'
run_case case_a_write_that_succeeds_but_does_not_take_is_no \
    'a write the driver accepts but that reads back the old mode is no, with no record'
run_case case_a_restore_that_succeeds_but_does_not_take_keeps_the_record \
    'a restore the driver accepts but that reads back the set mode is restore_failed and keeps the record'
run_case case_a_mode_that_cannot_be_recorded_is_not_written \
    'a mode whose record cannot be stored is not written'
run_case case_an_untrusted_record_is_never_restored_from \
    'a symlinked or malformed record is refused with a warning and never restored from'
run_case case_dry_runs_change_nothing \
    'set and restore dry runs print their lines and change nothing'
run_case case_a_held_lock_refuses_the_apply_before_the_mode_changes \
    'a held power lock refuses an X3D apply before the mode changes'
run_case case_a_scratch_profile_never_restores_the_mode \
    'a powerbench scratch apply leaves the mode and the record as they were'
run_case case_repair_plans_and_restores_the_mode_this_tool_set \
    'repair names, backs up and restores the mode this tool set'
run_case case_the_l3_map_reports_each_layout_and_never_a_partial_one \
    'the L3 map is split, uniform, mixed or unreadable, never partial'
run_case case_the_l3_map_orders_and_labels_groups_from_the_data_alone \
    'the L3 map labels CCDs by size, orders groups by CPU and refuses a list missing its own CPU'
run_case case_status_text_shows_the_map_and_mode_only_when_there_is_one \
    'status prints the X3D line only with a split or a mode, and status --json the mode set'
run_case case_doctor_prints_each_x3d_mode_row \
    'doctor prints each X3D-mode row of the contract against the boot profile'
run_case case_read_only_commands_change_nothing \
    'status, doctor, show and list leave the mode and the state directory alone'
run_case case_the_map_reader_forks_nothing_per_cpu \
    'the map and control readers use builtins only, from a readonly driver path'

registered="$CASE_NUMBER"
defined="$(declare -F | sed -n 's/^declare -f \(case_.*\)$/\1/p' | wc -l)"
assert_eq "$defined" "$registered" 'a case_* function was defined but never registered'

if (( ${#FAILED[@]} > 0 )); then
    printf '\n%d of %d X3D cases failed:\n' "${#FAILED[@]}" "$CASE_NUMBER" >&2
    printf '  %s\n' "${FAILED[@]}" >&2
    exit 1
fi
printf 'All %d X3D cases passed.\n' "$CASE_NUMBER"
