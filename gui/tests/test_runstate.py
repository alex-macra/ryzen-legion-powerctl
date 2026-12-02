# SPDX-License-Identifier: MIT

import json
import unittest
from datetime import datetime
from pathlib import Path

from legion_powerctl_gui import model, runstate

FIXTURE = Path(__file__).parent / "fixtures" / "status.json"


def status_with(last_apply, active="balanced-plus", live=None, gpu=None, gpu_set=None):
    document = json.loads(FIXTURE.read_text(encoding="utf-8"))
    document["last_apply"] = last_apply
    document["active_profile"] = active
    document["live_limits"] = live
    document["gpu"] = gpu
    document["gpu_set"] = gpu_set
    return model.parse_status(json.dumps(document))


FIXTURE_GPU = json.loads(FIXTURE.read_text(encoding="utf-8"))["gpu"]


CONFIRMED = {"profile": "quiet", "result": "ok", "verified": "yes",
             "stapm_w": "45", "slow_w": "50", "fast_w": "60", "temp_c": "78"}
DRIFT = "STAPM wanted 45, reads 54.000; Tctl wanted 78, reads 95.000"


class RunStateTest(unittest.TestCase):
    def test_the_fixture_machine_is_running_what_it_last_applied(self):
        state = runstate.run_state(model.parse_status(FIXTURE.read_text(encoding="utf-8")))
        self.assertTrue(state.applied)
        self.assertEqual(state.profile, "balanced-plus")
        self.assertEqual(state.headline(), "balanced-plus")
        self.assertEqual(state.summary(), "70/75/85 W, 72 C cap")

    def test_values_arrive_as_strings_and_come_out_as_numbers(self):
        state = runstate.run_state(model.parse_status(FIXTURE.read_text(encoding="utf-8")))
        for value in (state.stapm_w, state.slow_w, state.fast_w, state.temp_c):
            self.assertIsInstance(value, int)

    def test_only_plain_ascii_digits_count_as_a_limit(self):
        for raw in ("6_0", "\uff16\uff10", " 60", "-60", "60.0"):
            with self.subTest(raw=raw):
                state = runstate.run_state(status_with({"profile": "quiet", "stapm_w": raw}))
                self.assertIsNone(state.stapm_w)
        state = runstate.run_state(status_with({"profile": "quiet", "stapm_w": 60}))
        self.assertEqual(state.stapm_w, 60)

    def test_nothing_applied_since_boot_says_so(self):
        state = runstate.run_state(status_with(None))
        self.assertFalse(state.applied)
        self.assertEqual(state.headline(), "Firmware defaults")
        self.assertEqual(state.summary(), "nothing applied since this boot")
        self.assertEqual(state.mark(), ("", "NEUTRAL"))

    def test_a_partial_apply_is_a_failure_in_words_not_only_in_colour(self):
        state = runstate.run_state(
            status_with({"profile": "quiet", "result": "partial", "verified": "no"})
        )
        self.assertIn("PARTIALLY APPLIED", state.headline())
        self.assertEqual(state.mark(), ("limits did not take", "FAIL"))

    def test_an_unverifiable_apply_is_not_reported_as_confirmed(self):
        unknown = runstate.run_state(
            status_with({"profile": "quiet", "result": "ok", "verified": "unknown"})
        )
        self.assertEqual(unknown.mark(), ("unverified", "WARN"))
        confirmed = runstate.run_state(
            status_with({"profile": "quiet", "result": "ok", "verified": "yes"})
        )
        self.assertEqual(confirmed.mark(), ("confirmed", "OK"))

    def test_a_partly_read_back_apply_says_so_and_is_not_confirmed(self):
        state = runstate.run_state(
            status_with({"profile": "quiet", "result": "ok", "verified": "partial"})
        )
        self.assertEqual(state.mark(), ("partly confirmed", "WARN"))

    def test_a_record_written_by_an_older_cli_still_parses(self):
        state = runstate.run_state(status_with({"profile": "quiet", "result": "ok"}))
        self.assertTrue(state.applied)
        self.assertEqual(state.mark(), ("unverified", "WARN"))
        self.assertEqual(state.summary(), "")

    def test_the_spoken_running_line_names_the_profile_the_limits_and_the_mark(self):
        applied = runstate.RunState(
            profile="quiet", stapm_w=45, slow_w=50, fast_w=60, temp_c=78, verified="yes"
        )
        self.assertEqual(
            applied.announcement(applied.mark()[0]),
            "Running now: quiet, 45/50/60 W, 78 C cap, confirmed",
        )
        nothing = runstate.run_state(status_with(None))
        self.assertEqual(
            nothing.announcement(nothing.mark()[0]),
            "Running now: firmware defaults, nothing applied since this boot",
        )

    def test_the_limits_are_one_list_or_none_at_all(self):
        full = runstate.run_state(model.parse_status(FIXTURE.read_text(encoding="utf-8")))
        self.assertEqual(full.limits(), [70, 75, 85, 72])
        partly = runstate.run_state(status_with({"profile": "quiet", "stapm_w": "45"}))
        self.assertIsNone(partly.limits(), "a readout of three limits would pass for all four")
        self.assertEqual(partly.summary(), "")
        self.assertIsNone(runstate.RunState(stapm_w=45, slow_w=50, fast_w=60, temp_c=78).limits())
        self.assertEqual(
            [label for label, _key, _unit in runstate.LIMITS],
            [delta.label for delta in runstate.raising_deltas(
                runstate.RunState(profile="quiet", stapm_w=1, slow_w=1, fast_w=1, temp_c=1),
                model.Profile(name="higher", stapm_w=60, slow_w=65, fast_w=70, temp_c=90),
            )],
            "the readout and the raise warning name the limits differently",
        )

    def test_the_time_is_relative_only_on_the_day_it_happened(self):
        state = runstate.RunState(
            profile="quiet", applied_at="2026-08-12T12:04:00+03:00"
        )
        same_day = datetime.fromisoformat("2026-08-12T18:00:00+03:00")
        self.assertEqual(state.when(same_day), "applied 12:04 today")
        later = datetime.fromisoformat("2026-08-14T09:00:00+03:00")
        self.assertEqual(state.when(later), "applied 2026-08-12 12:04")

    def test_an_unparseable_timestamp_is_shown_rather_than_dropped(self):
        state = runstate.RunState(profile="quiet", applied_at="whenever")
        self.assertEqual(state.when(), "applied whenever")


class LiveLimitsTest(unittest.TestCase):
    def live(self, state, detail=None, source="live", checked_at=None, record=CONFIRMED):
        return runstate.run_state(status_with(record, live={
            "state": state, "source": source, "checked_at": checked_at, "detail": detail,
        }))

    def test_the_fixture_reads_its_limits_back_in_force(self):
        state = runstate.run_state(model.parse_status(FIXTURE.read_text(encoding="utf-8")))
        self.assertEqual(state.live, "in_force")
        self.assertEqual(state.mark(), ("confirmed", "OK"))
        self.assertEqual(state.mark_detail(), "")

    def test_each_live_state_gives_its_mark_and_severity(self):
        unverified = dict(CONFIRMED, verified="unknown")
        for live, record, expected in (
            ("reverted", CONFIRMED, ("reverted by firmware", "FAIL")),
            ("not_in_force", unverified, ("limits not in force", "FAIL")),
            ("in_force", unverified, ("confirmed", "OK")),
            ("partly_read", CONFIRMED, ("confirmed", "OK")),
            ("partly_read", unverified, ("unverified", "WARN")),
            ("unreadable", CONFIRMED, ("confirmed", "OK")),
            ("needs_root", dict(CONFIRMED, verified="no"), ("limits did not take", "FAIL")),
        ):
            with self.subTest(live=live, verified=record["verified"]):
                self.assertEqual(self.live(live, DRIFT, record=record).mark(), expected)

    def test_nothing_applied_and_a_partial_apply_outrank_the_live_state(self):
        self.assertEqual(self.live("reverted", DRIFT, record=None).mark(), ("", "NEUTRAL"))
        partial = dict(CONFIRMED, result="partial")
        self.assertEqual(
            self.live("in_force", record=partial).mark(), ("limits did not take", "FAIL")
        )

    def test_an_unknown_live_state_is_ignored(self):
        for unknown in ("REVERTED", "bogus", "", None, 7, ["reverted"]):
            with self.subTest(state=unknown):
                state = self.live(unknown, DRIFT, record=dict(CONFIRMED, verified="unknown"))
                self.assertEqual(state.live, "")
                self.assertEqual(state.mark(), ("unverified", "WARN"))
                self.assertEqual(state.mark_detail(), "")

    def test_a_live_limits_value_that_is_not_an_object_is_dropped(self):
        for value in ("reverted", ["reverted"], 1):
            with self.subTest(value=value):
                document = json.loads(FIXTURE.read_text(encoding="utf-8"))
                document["live_limits"] = value
                self.assertIsNone(model.parse_status(json.dumps(document)).live_limits)

    def test_the_detail_says_what_drifted_and_when_a_root_check_saw_it(self):
        self.assertEqual(self.live("reverted", DRIFT).mark_detail(), DRIFT)
        self.assertEqual(
            self.live("not_in_force", DRIFT, "record", "2026-08-07T10:00:00+03:00").mark_detail(),
            f"{DRIFT} (last checked 2026-08-07T10:00:00+03:00)",
        )
        self.assertEqual(self.live("partly_read", "Tctl").mark_detail(), "Tctl")
        for quiet in ("in_force", "unreadable", "needs_root"):
            with self.subTest(state=quiet):
                self.assertEqual(self.live(quiet, "ryzenadj not found").mark_detail(), "")
        self.assertEqual(self.live("reverted", None).mark_detail(), "")

    def test_the_spoken_running_line_carries_the_drift(self):
        state = self.live("reverted", DRIFT, "record", "2026-08-07T10:00:00+03:00")
        self.assertEqual(
            state.announcement(state.mark()[0]),
            "Running now: quiet, 45/50/60 W, 78 C cap, reverted by firmware: "
            f"{DRIFT} (last checked 2026-08-07T10:00:00+03:00)",
        )
        confirmed = self.live("in_force")
        self.assertEqual(
            confirmed.announcement(confirmed.mark()[0]),
            "Running now: quiet, 45/50/60 W, 78 C cap, confirmed",
        )

    def test_the_limits_are_still_the_applied_ones_while_reverted(self):
        state = self.live("reverted", DRIFT)
        self.assertEqual(state.limits(), [45, 50, 60, 78])
        self.assertEqual(state.summary(), "45/50/60 W, 78 C cap")

    def test_a_status_built_without_live_limits_still_works(self):
        status = model.Status(
            version="0.3.0", active_profile="quiet", power_profile=None, cpu_driver=None,
            cpu_epp=None, ryzenadj=None, service_enabled=None, service_active=None,
            last_apply=CONFIRMED,
        )
        self.assertIsNone(status.live_limits)
        self.assertEqual(runstate.run_state(status).mark(), ("confirmed", "OK"))


GPU_SET = {"power_limit_w": 120, "clock_max_mhz": 2100, "bus_id": "00000000:01:00.0",
           "set_at": "2026-12-01T10:00:00+02:00"}


class GpuRunStateTest(unittest.TestCase):

    def test_the_fixture_gpu_is_read_and_spoken_after_the_cpu_line(self):
        state = runstate.run_state(model.parse_status(FIXTURE.read_text(encoding="utf-8")))
        self.assertEqual(state.gpu.state, "active")
        self.assertEqual(state.gpu.limit_w, 175.0)
        self.assertIsNone(state.gpu_cap_mhz)
        self.assertEqual(
            state.announcement(state.mark()[0]),
            "Running now: balanced-plus, 70/75/85 W, 72 C cap, confirmed; GPU limit 175 W",
        )

    def test_the_cap_comes_from_the_set_record_not_from_the_requested_value(self):
        requested = dict(CONFIRMED, gpu_clock_max="1500", gpu_clock_applied="unsupported")
        skipped = runstate.run_state(status_with(requested, gpu=FIXTURE_GPU))
        self.assertIsNone(skipped.gpu_cap_mhz, "a requested but skipped cap is not running")
        self.assertNotIn("clock cap", skipped.announcement(skipped.mark()[0]))
        recorded = runstate.run_state(status_with(requested, gpu=FIXTURE_GPU, gpu_set=GPU_SET))
        self.assertEqual(recorded.gpu_cap_mhz, 2100)
        self.assertEqual(
            recorded.announcement(recorded.mark()[0]),
            "Running now: quiet, 45/50/60 W, 78 C cap, confirmed; "
            "GPU limit 175 W, GPU clock cap 2100 MHz",
        )

    def test_a_gpu_shows_even_when_nothing_was_applied_to_the_cpu(self):
        state = runstate.run_state(status_with(None, gpu=FIXTURE_GPU, gpu_set=GPU_SET))
        self.assertEqual(
            state.announcement(state.mark()[0]),
            "Running now: firmware defaults, nothing applied since this boot; "
            "GPU limit 175 W, GPU clock cap 2100 MHz",
        )

    def test_an_asleep_gpu_is_not_read_and_a_missing_one_adds_nothing(self):
        asleep = dict(FIXTURE_GPU, state="asleep", enforced_power_limit_w=None)
        state = runstate.run_state(status_with(CONFIRMED, gpu=asleep, gpu_set=GPU_SET))
        self.assertEqual(
            state.announcement(state.mark()[0]),
            "Running now: quiet, 45/50/60 W, 78 C cap, confirmed; NVIDIA GPU asleep, not read",
        )
        none = runstate.run_state(status_with(CONFIRMED, gpu_set=GPU_SET))
        self.assertIsNone(none.gpu)
        self.assertEqual(
            none.announcement(none.mark()[0]), "Running now: quiet, 45/50/60 W, 78 C cap, confirmed"
        )

    def test_a_status_built_without_the_gpu_keys_still_works(self):
        status = model.Status(
            version="0.3.0", active_profile="quiet", power_profile=None, cpu_driver=None,
            cpu_epp=None, ryzenadj=None, service_enabled=None, service_active=None,
            last_apply=CONFIRMED,
        )
        state = runstate.run_state(status)
        self.assertIsNone(state.gpu)
        self.assertIsNone(state.gpu_cap_mhz)

    def test_the_raise_confirmation_stays_cpu_only(self):
        running = runstate.run_state(status_with(CONFIRMED, gpu=FIXTURE_GPU, gpu_set=GPU_SET))
        profile = model.Profile(name="quiet", stapm_w=45, slow_w=50, fast_w=60, temp_c=78,
                                gpu_power_limit="175", gpu_clock_max="3000")
        self.assertEqual(runstate.raising_deltas(running, profile), [])


class RaisingDeltasTest(unittest.TestCase):
    RUNNING = runstate.RunState(
        profile="quiet", stapm_w=45, slow_w=50, fast_w=60, temp_c=78
    )

    def test_a_profile_that_raises_limits_reports_each_one(self):
        profile = model.Profile(
            name="performance-capped", stapm_w=65, slow_w=70, fast_w=75, temp_c=85
        )
        deltas = runstate.raising_deltas(self.RUNNING, profile)
        self.assertEqual(
            [(d.label, d.was, d.now) for d in deltas],
            [("Sustained", 45, 65), ("Slow PPT", 50, 70), ("Fast PPT", 60, 75),
             ("Ceiling", 78, 85)],
        )

    def test_capping_is_silent(self):
        profile = model.Profile(
            name="quieter", stapm_w=35, slow_w=40, fast_w=45, temp_c=70
        )
        self.assertEqual(runstate.raising_deltas(self.RUNNING, profile), [])

    def test_an_equal_profile_is_silent(self):
        profile = model.Profile(
            name="same", stapm_w=45, slow_w=50, fast_w=60, temp_c=78
        )
        self.assertEqual(runstate.raising_deltas(self.RUNNING, profile), [])

    def test_only_the_limits_that_rose_are_listed(self):
        profile = model.Profile(
            name="mixed", stapm_w=45, slow_w=50, fast_w=60, temp_c=90
        )
        deltas = runstate.raising_deltas(self.RUNNING, profile)
        self.assertEqual([d.label for d in deltas], ["Ceiling"])

    def test_nothing_running_means_nothing_to_confirm(self):
        profile = model.Profile(name="anything", stapm_w=200, temp_c=100)
        self.assertEqual(runstate.raising_deltas(runstate.RunState(), profile), [])


def status_with_boot(boot, active="balanced-plus"):
    document = json.loads(FIXTURE.read_text(encoding="utf-8"))
    document["active_profile"] = active
    document["boot"] = boot
    return model.parse_status(json.dumps(document))


def boot_doc(ac=None, battery=None, source="ac", profile="quiet"):
    return {"power_source": source, "ac_profile": ac, "battery_profile": battery, "profile": profile}


class PowerSourceBootCellTest(unittest.TestCase):
    def test_power_source_neither_key_keeps_the_at_boot_cell(self):
        cell = runstate.boot_cell(status_with_boot(boot_doc(profile="balanced-plus")), "balanced-plus")
        self.assertEqual(cell, runstate.BootCell("AT BOOT", "balanced-plus", "", "(same)"))
        cell = runstate.boot_cell(status_with_boot(boot_doc(profile="balanced-plus")), "quiet")
        self.assertEqual(cell.same, "")
        cell = runstate.boot_cell(status_with_boot(None, active=""), "")
        self.assertEqual(cell, runstate.BootCell("AT BOOT", "-", "", ""))

    def test_power_source_a_key_splits_the_cell_and_names_the_source(self):
        status = status_with_boot(boot_doc(ac="quiet", battery="balanced-plus"))
        cell = runstate.boot_cell(status, "quiet")
        self.assertEqual(cell.caption, "ON AC / ON BATTERY")
        self.assertEqual(cell.text, "quiet / balanced-plus")
        self.assertEqual(cell.spoken, "On AC: quiet. On battery: balanced-plus. Now on AC power.")
        self.assertEqual(cell.same, "(same)")

        status = status_with_boot(boot_doc(battery="quiet", source="battery"))
        cell = runstate.boot_cell(status, "balanced-plus")
        self.assertEqual(
            cell.text, "balanced-plus / quiet", "the unset side must show the active profile"
        )
        self.assertEqual(cell.spoken, "On AC: balanced-plus. On battery: quiet. Now on battery.")
        self.assertEqual(cell.same, "", "the running profile is not the one the source picks")

    def test_power_source_unknown_says_nothing_about_the_source(self):
        cell = runstate.boot_cell(status_with_boot(boot_doc(ac="quiet", source="unknown")), "")
        self.assertEqual(cell.spoken, "On AC: quiet. On battery: balanced-plus.")
        self.assertEqual(cell.same, "")

    def test_power_source_junk_values_count_as_unset(self):
        for junk in (5, True, "", "../etc", "a b", ["quiet"], {"name": "quiet"}):
            with self.subTest(junk=junk):
                status = status_with_boot(boot_doc(ac=junk, battery=junk, profile=junk))
                self.assertEqual(runstate.boot_cell(status, "balanced-plus").caption, "AT BOOT")
        status = status_with_boot(boot_doc(ac="quiet", source=["ac"], profile=7))
        cell = runstate.boot_cell(status, "quiet")
        self.assertEqual(cell.spoken, "On AC: quiet. On battery: balanced-plus.")
        self.assertEqual(cell.same, "", "a profile that is not a name matched the running one")


class ServiceBadgeTest(unittest.TestCase):
    def test_enabled_active_is_ok(self):
        self.assertEqual(
            runstate.service_badge("enabled", "active"),
            ("Boot service: enabled / active", "OK"),
        )

    def test_mixed_states_warn(self):
        for enabled, active in (
            ("enabled", "inactive"),
            ("disabled", "active"),
            ("masked", "inactive"),
            ("static", "activating"),
        ):
            with self.subTest(enabled=enabled, active=active):
                text, severity = runstate.service_badge(enabled, active)
                self.assertEqual(severity, "WARN")
                self.assertEqual(text, f"Boot service: {enabled} / {active}")

    def test_failed_is_fail(self):
        for enabled in ("enabled", "disabled"):
            with self.subTest(enabled=enabled):
                self.assertEqual(runstate.service_badge(enabled, "failed")[1], "FAIL")

    def test_disabled_inactive_is_neutral(self):
        for active in ("inactive", "dead", "", None):
            with self.subTest(active=active):
                self.assertEqual(runstate.service_badge("disabled", active)[1], "NEUTRAL")

    def test_unavailable_is_neutral(self):
        self.assertEqual(
            runstate.service_badge(None, None),
            ("Boot service: unavailable", "NEUTRAL"),
        )
        self.assertEqual(runstate.service_badge("", "active")[1], "NEUTRAL")


class ServiceOnMessageTest(unittest.TestCase):
    UNIT = "legion-powerctl.service"
    APPLIED = "Boot service on; the boot profile was applied."
    PLAIN = "Boot service on."
    DOCTOR = (
        "OK    CPU                      AMD processor detected\n"
        "WARN  Limits                   Tctl wanted 72, reads 95; enabling the service applies them\n"
        "\nDoctor result: 0 failure(s), 1 warning(s).\n"
    )

    def test_only_the_confirmed_ending_says_the_profile_was_applied(self):
        self.assertEqual(
            runstate.service_on_message(
                f"{self.UNIT} is enabled and the active profile was applied.\n"
            ),
            self.APPLIED,
        )

    def test_a_readback_that_missed_a_limit_names_what_was_not_read(self):
        self.assertEqual(
            runstate.service_on_message(
                f"{self.UNIT} is enabled and reported success; not read back: Tctl.\n"
            ),
            "Boot service on. The service reported success; not read back: Tctl.",
        )

    def test_an_unreadable_readback_says_the_limits_could_not_be_read(self):
        self.assertEqual(
            runstate.service_on_message(
                f"{self.UNIT} is enabled and reported success; the limits could not be read back.\n"
            ),
            "Boot service on. The service reported success; the limits could not be read back.",
        )

    def test_the_doctor_report_before_the_outcome_line_is_not_the_outcome(self):
        self.assertEqual(
            runstate.service_on_message(
                f"{self.DOCTOR}{self.UNIT} is enabled and the active profile was applied.\n\n"
            ),
            self.APPLIED,
        )
        self.assertEqual(
            runstate.service_on_message(
                f"{self.DOCTOR}{self.UNIT} is enabled and reported success; not read back: Tctl.\n"
            ),
            "Boot service on. The service reported success; not read back: Tctl.",
        )
        self.assertEqual(runstate.service_on_message(self.DOCTOR), self.PLAIN)

    def test_a_confirmation_that_is_not_the_last_line_is_not_trusted(self):
        self.assertEqual(
            runstate.service_on_message(
                f"{self.UNIT} is enabled and the active profile was applied.\nsomething later\n"
            ),
            self.PLAIN,
        )

    def test_empty_or_unknown_output_never_says_applied(self):
        for stdout in (
            "", "\n", "   \n\n", "ok: enable\n",
            f"{self.UNIT} is enabled.\n",
            f"{self.UNIT} is enabled and the active profile was applied\n",
            f"{self.UNIT} is enabled and the active profile was applied. Maybe.\n",
            f"{self.UNIT} is enabled and reported success;\n",
        ):
            with self.subTest(stdout=stdout):
                self.assertEqual(runstate.service_on_message(stdout), self.PLAIN)


if __name__ == "__main__":
    unittest.main()
