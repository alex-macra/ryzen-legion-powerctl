# SPDX-License-Identifier: MIT

import json
import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from legion_powerctl_gui import model

FIXTURES = Path(__file__).parent / "fixtures"


class ParseStatusTest(unittest.TestCase):
    def test_parses_fixture_document(self):
        status = model.parse_status((FIXTURES / "status.json").read_text())
        self.assertEqual(status.active_profile, "balanced-plus")
        self.assertTrue(status.version, "version must be non-empty")
        self.assertEqual(status.power_profile, "balanced")
        self.assertEqual(status.service_enabled, "enabled")
        self.assertEqual(status.service_active, "active")
        self.assertEqual(status.last_apply["profile"], "balanced-plus")
        self.assertEqual(len(status.profiles), 4)

    def test_valid_profile_fields_are_typed(self):
        status = model.parse_status((FIXTURES / "status.json").read_text())
        quiet = next(p for p in status.profiles if p.name == "quiet")
        self.assertTrue(quiet.valid)
        self.assertEqual(quiet.stapm_w, 45)
        self.assertEqual(quiet.temp_c, 78)
        self.assertEqual(quiet.boost, "unchanged")
        self.assertEqual(quiet.summary(), "45/50/60 W, 78 C cap")

    def test_invalid_profile_entry_is_kept_but_flagged(self):
        status = model.parse_status((FIXTURES / "status.json").read_text())
        broken = next(p for p in status.profiles if p.name == "broken")
        self.assertFalse(broken.valid)
        self.assertEqual(broken.summary(), "invalid profile file")

    def test_rejects_wrong_schema_version(self):
        with self.assertRaisesRegex(model.StatusParseError, "schema"):
            model.parse_status('{"schema_version": 2, "profiles": []}')

    def test_rejects_invalid_json(self):
        with self.assertRaises(model.StatusParseError):
            model.parse_status("not json")

    def test_rejects_non_object(self):
        with self.assertRaises(model.StatusParseError):
            model.parse_status("[1, 2]")

    def test_profiles_that_are_not_a_list_are_a_parse_error(self):
        for value in ("null", "5", '"quiet"', "{}"):
            with self.subTest(profiles=value), self.assertRaises(model.StatusParseError):
                model.parse_status(f'{{"schema_version": 1, "profiles": {value}}}')

    def test_a_null_boot_profile_reads_as_none_set(self):
        status = model.parse_status('{"schema_version": 1, "active_profile": null}')
        self.assertEqual(status.active_profile, "")

    def test_profile_with_bad_numbers_becomes_invalid(self):
        payload = (
            '{"schema_version":1,"active_profile":"x","profiles":'
            '[{"name":"x","valid":true,"stapm_w":"garbage","slow_w":65,'
            '"fast_w":75,"temp_c":82}]}'
        )
        status = model.parse_status(payload)
        self.assertFalse(status.profiles[0].valid)

    def test_profile_with_nonfinite_number_becomes_invalid(self):
        payload = (
            '{"schema_version":1,"profiles":'
            '[{"name":"x","valid":true,"stapm_w":1e400,"slow_w":65,'
            '"fast_w":75,"temp_c":82}]}'
        )
        status = model.parse_status(payload)
        self.assertFalse(status.profiles[0].valid)

    def test_profile_with_coerced_numeric_field_becomes_invalid(self):
        numbers = {"stapm_w": 60, "slow_w": 65, "fast_w": 75, "temp_c": 82}
        for field in numbers:
            for value in (True, 60.9, "60", None):
                with self.subTest(field=field, value=value):
                    profile = {"name": "x", "valid": True, **numbers, field: value}
                    payload = json.dumps({"schema_version": 1, "profiles": [profile]})
                    self.assertFalse(model.parse_status(payload).profiles[0].valid)

    def test_profile_with_out_of_range_number_becomes_invalid(self):
        profile = {
            "name": "x", "valid": True, "stapm_w": 1000, "slow_w": 1001,
            "fast_w": 1002, "temp_c": 82,
        }
        payload = json.dumps({"schema_version": 1, "profiles": [profile]})
        self.assertFalse(model.parse_status(payload).profiles[0].valid)

    def test_huge_json_integer_does_not_raise_raw_value_error(self):
        payload = (
            '{"schema_version":1,"profiles":'
            '[{"name":"x","valid":true,"stapm_w":'
            + "9" * 4301 + ',"slow_w":65,"fast_w":75,"temp_c":82}]}'
        )
        try:
            status = model.parse_status(payload)
        except model.StatusParseError:
            return
        self.assertFalse(status.profiles[0].valid)

    def test_power_source_boot_object_is_parsed_absent_or_ignored(self):
        boot = {"power_source": "ac", "ac_profile": "quiet", "battery_profile": None,
                "profile": "quiet"}
        status = model.parse_status(json.dumps({"schema_version": 1, "boot": boot}))
        self.assertEqual(status.boot, boot)
        self.assertIsNone(model.parse_status('{"schema_version": 1}').boot)
        for value in ("null", "[]", '"ac"', "3"):
            with self.subTest(boot=value):
                self.assertIsNone(model.parse_status(f'{{"schema_version": 1, "boot": {value}}}').boot)

    def test_a_machine_with_nothing_configured_yet_still_parses(self):
        status = model.parse_status(
            '{"schema_version":1,"version":"0.3.0","active_profile":"balanced-plus",'
            '"power_profile":null,"cpu_driver":null,"cpu_epp":null,"ryzenadj":null,'
            '"service":null,"last_apply":null,"profiles":[]}'
        )
        self.assertEqual(status.profiles, [])
        self.assertIsNone(status.last_apply)
        self.assertIsNone(status.service_enabled)
        self.assertIsNone(status.service_active)
        self.assertIsNone(status.ryzenadj)
        self.assertEqual(status.active_profile, "balanced-plus")


GPU_BASE = {"name": "x", "valid": True, "stapm_w": 60, "slow_w": 65, "fast_w": 75, "temp_c": 82}


class GpuProfileTest(unittest.TestCase):

    def parse(self, **gpu_keys):
        payload = json.dumps({"schema_version": 1, "profiles": [dict(GPU_BASE, **gpu_keys)]})
        return model.parse_status(payload).profiles[0]

    def test_a_new_profile_leaves_the_gpu_untouched(self):
        draft = model.Profile(name="draft")
        self.assertEqual((draft.gpu_power_limit, draft.gpu_clock_max), ("", ""))

    def test_strings_ints_null_and_absent_keys_parse(self):
        for keys, expected in (
            ({"gpu_power_limit_w": "120", "gpu_clock_max_mhz": "2100"}, ("120", "2100")),
            ({"gpu_power_limit_w": 120, "gpu_clock_max_mhz": 2100}, ("120", "2100")),
            ({"gpu_power_limit_w": None, "gpu_clock_max_mhz": None}, ("", "")),
            ({}, ("", "")),
        ):
            with self.subTest(keys=keys):
                profile = self.parse(**keys)
                self.assertTrue(profile.valid)
                self.assertEqual((profile.gpu_power_limit, profile.gpu_clock_max), expected)

    def test_a_bad_gpu_value_makes_the_profile_invalid(self):
        for key in ("gpu_power_limit_w", "gpu_clock_max_mhz"):
            for value in ("abc", 1.5, True, 0, -5, "012", " 12", [1], {"w": 1}):
                with self.subTest(key=key, value=value):
                    self.assertFalse(self.parse(**{key: value}).valid)

    def test_the_fixture_profiles_carry_no_gpu_values(self):
        status = model.parse_status((FIXTURES / "status.json").read_text())
        for profile in status.profiles:
            with self.subTest(profile=profile.name):
                self.assertEqual((profile.gpu_power_limit, profile.gpu_clock_max), ("", ""))

    def test_the_status_keeps_the_gpu_facts_and_the_set_record(self):
        status = model.parse_status((FIXTURES / "status.json").read_text())
        self.assertEqual(status.gpu.state, "active")
        self.assertIsNone(status.gpu_set)
        document = json.loads((FIXTURES / "status.json").read_text())
        document["gpu_set"] = {"power_limit_w": 120, "clock_max_mhz": 2100}
        self.assertEqual(model.parse_status(json.dumps(document)).gpu_set["clock_max_mhz"], 2100)
        for missing in ("gpu", "gpu_set"):
            del document[missing]
        status = model.parse_status(json.dumps(document))
        self.assertIsNone(status.gpu)
        self.assertIsNone(status.gpu_set)
        document["gpu_set"] = ["not", "an", "object"]
        self.assertIsNone(model.parse_status(json.dumps(document)).gpu_set)

    def test_the_configure_argv_always_carries_both_gpu_flags(self):
        args = model.build_configure_args(
            model.Profile(name="p", gpu_power_limit="120", gpu_clock_max="2100"),
            apply_now=True, select=True,
        )
        self.assertEqual(args[args.index("--gpu-power-limit") + 1], "120")
        self.assertEqual(args[args.index("--gpu-clock-max") + 1], "2100")
        self.assertLess(args.index("--gpu-clock-max"), args.index("--select"))
        args = model.build_configure_args(model.Profile(name="p"))
        self.assertEqual(args[-4:], ["--gpu-power-limit", "", "--gpu-clock-max", ""])


class ParseDoctorTest(unittest.TestCase):
    def test_parses_fixture(self):
        report = model.parse_doctor((FIXTURES / "doctor.txt").read_text(), 0)
        self.assertEqual(report.failures, 0)
        self.assertEqual(report.warnings, 3)
        self.assertEqual(report.exit_code, 0)
        self.assertEqual(len(report.lines), 33)
        smu = next(line for line in report.lines if line.label == "SMU-backend")
        self.assertEqual(smu.status, "WARN")
        self.assertIn("/dev/mem", smu.detail)
        self.assertIn(
            "ryzen_smu", smu.detail,
            "the module state has to reach the reader through SMU-backend now that "
            "the separate ryzen_smu check is gone",
        )

    def test_the_raw_output_is_kept_so_it_can_be_copied_verbatim(self):
        source = (FIXTURES / "doctor.txt").read_text()
        self.assertEqual(model.parse_doctor(source, 0).text, source)

    def test_summary_line_wins_over_counting(self):
        text = "FAIL  RyzenAdj  not found\n\nDoctor result: 4 failure(s), 2 warning(s).\n"
        report = model.parse_doctor(text, 1)
        self.assertEqual((report.failures, report.warnings), (4, 2))

    def test_counts_lines_when_summary_missing(self):
        text = "FAIL  RyzenAdj  not found\nWARN  System  unknown vendor\n"
        report = model.parse_doctor(text, 1)
        self.assertEqual(report.failures, 1)
        self.assertEqual(report.warnings, 1)


class EnforcePowerOrderTest(unittest.TestCase):
    def test_raising_stapm_pushes_slow_and_fast(self):
        self.assertEqual(model.enforce_power_order(90, 65, 75, "stapm"), (90, 90, 90))

    def test_lowering_fast_pulls_slow_and_stapm(self):
        self.assertEqual(model.enforce_power_order(60, 65, 50, "fast"), (50, 50, 50))

    def test_moving_slow_between_neighbours_keeps_them(self):
        self.assertEqual(model.enforce_power_order(60, 70, 75, "slow"), (60, 70, 75))

    def test_values_clamp_to_cli_guardrails(self):
        stapm, slow, fast = model.enforce_power_order(300, 65, 75, "stapm")
        self.assertEqual((stapm, slow, fast), (200, 200, 200))
        self.assertEqual(model.enforce_power_order(1, 65, 75, "stapm")[0], model.POWER_MIN_W)

    def test_unknown_field_raises(self):
        with self.assertRaises(ValueError):
            model.enforce_power_order(60, 65, 75, "turbo")


class ValidateProfileTest(unittest.TestCase):
    def _profile(self, **overrides):
        profile = model.Profile(name="test")
        for key, value in overrides.items():
            setattr(profile, key, value)
        return profile

    def test_default_profile_is_valid(self):
        self.assertEqual(model.validate_profile(self._profile()), [])

    def test_balanced_plus_has_an_82_degree_ceiling(self):
        self.assertEqual(
            model.validate_profile(self._profile(name="balanced-plus", temp_c=82)), []
        )
        for ceiling in (83, 85, 90):
            with self.subTest(ceiling=ceiling):
                problems = model.validate_profile(
                    self._profile(name="balanced-plus", temp_c=ceiling)
                )
                self.assertTrue(any("82" in problem for problem in problems), problems)

    def test_other_profiles_accept_85_and_90_degree_ceilings(self):
        for ceiling in (85, 90):
            with self.subTest(ceiling=ceiling):
                self.assertEqual(
                    model.validate_profile(self._profile(name="trial", temp_c=ceiling)), []
                )

    def test_bad_ordering_is_reported(self):
        problems = model.validate_profile(self._profile(stapm_w=80, slow_w=65, fast_w=75))
        self.assertTrue(any("STAPM <= Slow" in p for p in problems))

    def test_frequency_bounds(self):
        self.assertTrue(model.valid_frequency("stock"))
        self.assertTrue(model.valid_frequency("unchanged"))
        self.assertTrue(model.valid_frequency("100"))
        self.assertTrue(model.valid_frequency("10000"))
        self.assertFalse(model.valid_frequency("99"))
        self.assertFalse(model.valid_frequency("10001"))
        self.assertFalse(model.valid_frequency("fast"))

    def test_a_trailing_newline_is_not_part_of_a_valid_value(self):
        self.assertTrue(model.valid_profile_name("quiet"))
        self.assertFalse(model.valid_profile_name("quiet\n"))
        self.assertFalse(model.valid_frequency("3000\n"))
        self.assertFalse(model.valid_frequency("stock\n"))

    def test_leading_zero_frequency_is_rejected_like_the_cli_does(self):
        self.assertFalse(model.valid_frequency("0700"))
        problems = model.validate_profile(self._profile(min_freq_mhz="0700"))
        self.assertTrue(any("frequency" in p for p in problems))

    def test_multiline_description_is_rejected(self):
        problems = model.validate_profile(self._profile(description="one\ntwo"))
        self.assertTrue(any("single line" in p for p in problems))

    def test_every_control_character_the_cli_refuses_is_refused_here(self):
        for character in ("\t", "\x1b", "\x00", "\x7f", "\x1b]0;pwned\x07"):
            with self.subTest(character=repr(character)):
                problems = model.validate_profile(
                    self._profile(description=f"a{character}b")
                )
                self.assertTrue(
                    any("control characters" in p for p in problems),
                    f"{character!r} reached the CLI: {problems}",
                )
        self.assertEqual(model.validate_profile(self._profile(description="a\x85b")), [])

    def test_min_freq_above_max_is_reported(self):
        problems = model.validate_profile(
            self._profile(min_freq_mhz="4000", max_freq_mhz="2000")
        )
        self.assertTrue(any("Minimum frequency cannot exceed" in p for p in problems))

    def test_bad_name_is_reported(self):
        problems = model.validate_profile(self._profile(name="-bad name"))
        self.assertTrue(any("name" in p.lower() for p in problems))


class CommandBuildingTest(unittest.TestCase):
    def test_configure_args_cover_every_field(self):
        profile = model.Profile(name="quiet", description="desc words", stapm_w=45,
                                slow_w=50, fast_w=60, temp_c=78,
                                power_profile="power-saver", min_freq_mhz="stock",
                                max_freq_mhz="stock", boost="off", epp="balance_power")
        args = model.build_configure_args(profile)
        self.assertEqual(args[:2], ["configure", "quiet"])
        self.assertEqual(args[args.index("--stapm") + 1], "45")
        self.assertEqual(args[args.index("--temp") + 1], "78")
        self.assertEqual(args[args.index("--epp") + 1], "balance_power")
        self.assertEqual(args[args.index("--description") + 1], "desc words")
        self.assertNotIn("--select", args)
        self.assertNotIn("--apply", args)

    def test_configure_args_apply_now(self):
        args = model.build_configure_args(model.Profile(name="p"), apply_now=True)
        self.assertIn("--apply", args)
        self.assertNotIn("--select", args)

    def test_configure_args_select(self):
        args = model.build_configure_args(model.Profile(name="p"), select=True)
        self.assertIn("--select", args)
        self.assertNotIn("--apply", args)

    def test_configure_args_can_select_and_apply_together(self):
        args = model.build_configure_args(model.Profile(name="p"), apply_now=True, select=True)
        self.assertIn("--select", args)
        self.assertIn("--apply", args)
        self.assertLess(args.index("--select"), args.index("--apply"))

    def test_apply_and_select_args(self):
        self.assertEqual(model.build_select_args("p"), ["select", "p"])
        self.assertEqual(model.build_select_args("p", apply_now=True), ["select", "p", "--apply"])
        self.assertEqual(model.build_delete_args("p"), ["delete", "p"])

    def test_the_description_is_still_sent_though_nothing_edits_it(self):
        args = model.build_configure_args(model.Profile(name="p", description="kept"))
        self.assertEqual(args[args.index("--description") + 1], "kept")
        args = model.build_configure_args(model.Profile(name="p"))
        self.assertIn("--description", args)
        self.assertEqual(args[args.index("--description") + 1], "")


DEV = {"LEGION_POWERCTL_GUI_DEV": "1"}


class ElevationTest(unittest.TestCase):
    def test_elevation_command_names_what_wraps_the_cli(self):
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_ELEVATE": "none"}):
            self.assertIsNone(model.elevation_command())
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_ELEVATE": "sudo"}):
            self.assertEqual(model.elevation_command(), "sudo")
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("LEGION_POWERCTL_GUI_ELEVATE", None)
            with mock.patch("os.geteuid", return_value=1000):
                self.assertEqual(model.elevation_command(), "pkexec")
            with mock.patch("os.geteuid", return_value=0):
                self.assertIsNone(model.elevation_command())

    def test_the_elevation_override_needs_the_dev_gate(self):
        for elevate in ("none", "/tmp/evil/pkexec", "sudo"):
            with mock.patch.dict(os.environ, {"LEGION_POWERCTL_GUI_ELEVATE": elevate}), \
                    mock.patch("os.geteuid", return_value=1000):
                os.environ.pop("LEGION_POWERCTL_GUI_DEV", None)
                self.assertEqual(model.elevation_command(), "pkexec", elevate)
                self.assertEqual(
                    model.privileged_command(["delete", "x"])[0], "pkexec",
                    f"{elevate} replaced pkexec without the dev gate",
                )
        for gate in ("0", "yes", ""):
            env = {"LEGION_POWERCTL_GUI_DEV": gate, "LEGION_POWERCTL_GUI_ELEVATE": "none"}
            with mock.patch.dict(os.environ, env), mock.patch("os.geteuid", return_value=1000):
                self.assertEqual(model.elevation_command(), "pkexec", gate)

    def test_root_still_runs_directly_without_the_gate(self):
        with mock.patch.dict(os.environ, {"LEGION_POWERCTL_GUI_ELEVATE": "sudo"}), \
                mock.patch("os.geteuid", return_value=0):
            os.environ.pop("LEGION_POWERCTL_GUI_DEV", None)
            self.assertIsNone(model.elevation_command())

    def test_pkexec_is_recognised_by_its_basename(self):
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_ELEVATE": "/usr/bin/pkexec"}):
            self.assertTrue(model.elevation_is_pkexec())
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_ELEVATE": "/tmp/notpkexec"}):
            self.assertFalse(model.elevation_is_pkexec())
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_ELEVATE": "none"}):
            self.assertFalse(model.elevation_is_pkexec())

    def test_cli_override_is_used(self):
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_CLI": "/tmp/fake"}):
            self.assertEqual(model.unprivileged_command(["status"]), ["/tmp/fake", "status"])

    def test_the_cli_override_needs_the_dev_gate(self):
        for gate in (None, "0", "yes", ""):
            env = {"LEGION_POWERCTL_GUI_CLI": "/tmp/evil/legion-powerctl"}
            if gate is not None:
                env["LEGION_POWERCTL_GUI_DEV"] = gate
            with mock.patch.dict(os.environ, env), mock.patch("os.geteuid", return_value=1000):
                if gate is None:
                    os.environ.pop("LEGION_POWERCTL_GUI_DEV", None)
                argv = model.privileged_command(["apply", "quiet"])
                self.assertEqual(argv[0], "pkexec", gate)
                self.assertNotEqual(argv[1], "/tmp/evil/legion-powerctl", f"gate {gate!r}")
                self.assertNotIn("/tmp/evil/legion-powerctl", model.unprivileged_command(["status"]))

    def test_an_install_runs_the_cli_beside_it_even_through_a_symlink(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root)
        package = root / "opt" / "share" / "legion-powerctl" / "gui" / "legion_powerctl_gui"
        package.mkdir(parents=True)
        (package / "model.py").write_text("")
        (root / "opt" / "bin").mkdir()
        cli = root / "opt" / "bin" / "legion-powerctl"
        cli.write_text("#!/bin/sh\n")
        self.assertEqual(model.installed_cli(str(package / "model.py")), str(cli))
        decoy = root / "decoy" / "share" / "legion-powerctl"
        decoy.mkdir(parents=True)
        (decoy / "gui").symlink_to(package.parent)
        (root / "decoy" / "bin").mkdir()
        (root / "decoy" / "bin" / "legion-powerctl").write_text("#!/bin/sh\n")
        linked = decoy / "gui" / "legion_powerctl_gui" / "model.py"
        self.assertEqual(model.installed_cli(str(linked)), str(cli))
        self.assertIsNone(model.installed_cli(str(root / "elsewhere" / "pkg" / "model.py")))

    def test_elevate_none_runs_directly(self):
        env = {**DEV, "LEGION_POWERCTL_GUI_CLI": "/tmp/fake", "LEGION_POWERCTL_GUI_ELEVATE": "none"}
        with mock.patch.dict(os.environ, env):
            self.assertEqual(model.privileged_command(["enable"]), ["/tmp/fake", "enable"])

    def test_default_wraps_with_pkexec(self):
        env = {**DEV, "LEGION_POWERCTL_GUI_CLI": "/tmp/fake"}
        with mock.patch.dict(os.environ, env, clear=False):
            os.environ.pop("LEGION_POWERCTL_GUI_ELEVATE", None)
            with mock.patch("os.geteuid", return_value=1000):
                self.assertEqual(
                    model.privileged_command(["apply", "quiet"]),
                    ["pkexec", "/tmp/fake", "apply", "quiet"],
                )

    def test_custom_elevator_is_respected(self):
        env = {**DEV, "LEGION_POWERCTL_GUI_CLI": "/tmp/fake", "LEGION_POWERCTL_GUI_ELEVATE": "sudo"}
        with mock.patch.dict(os.environ, env):
            self.assertEqual(
                model.privileged_command(["disable"]), ["sudo", "/tmp/fake", "disable"]
            )

    def test_root_runs_directly(self):
        with mock.patch.dict(os.environ, {**DEV, "LEGION_POWERCTL_GUI_CLI": "/tmp/fake"}):
            os.environ.pop("LEGION_POWERCTL_GUI_ELEVATE", None)
            with mock.patch("os.geteuid", return_value=0):
                self.assertEqual(model.privileged_command(["enable"]), ["/tmp/fake", "enable"])


class ProfileIconNameTest(unittest.TestCase):
    def test_known_power_profiles_map_to_freedesktop_names(self):
        self.assertEqual(
            model.profile_icon_name("power-saver"), "power-profile-power-saver-symbolic"
        )
        self.assertEqual(
            model.profile_icon_name("balanced"), "power-profile-balanced-symbolic"
        )
        self.assertEqual(
            model.profile_icon_name("performance"), "power-profile-performance-symbolic"
        )

    def test_unchanged_and_unknown_map_to_no_icon(self):
        self.assertEqual(model.profile_icon_name("unchanged"), "")
        self.assertEqual(model.profile_icon_name("garbage"), "")


if __name__ == "__main__":
    unittest.main()
