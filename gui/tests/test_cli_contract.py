# SPDX-License-Identifier: MIT

import dataclasses
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from legion_powerctl_gui import gpu, model, runstate

REPO = Path(__file__).resolve().parents[2]
CLI = REPO / "bin" / "legion-powerctl"
MAKE_FAKE_ROOT = REPO / "tests" / "fixtures" / "make-fake-root.sh"
FIXTURES = Path(__file__).parent / "fixtures"


GPU_KEYS = [
    "vendor", "pci_bus_id", "state", "detail", "runtime_status", "mode", "driver_version",
    "name", "persistence_mode", "power_draw_w", "power_limit_w", "enforced_power_limit_w",
    "default_power_limit_w", "min_power_limit_w", "max_power_limit_w", "graphics_clock_mhz",
    "max_graphics_clock_mhz", "power_limit_control", "clock_lock_control",
]
GPU_DOCTOR_LABELS = (
    "GPU", "GPU-services", "GPU-power-limit", "GPU-clocks", "GPU-mode", "GPU-outputs",
    "GPU-firmware", "GPU-limits",
)


def make_fake_root(root):
    proc = subprocess.run(
        ["bash", str(MAKE_FAKE_ROOT), str(root)],
        capture_output=True, text=True, check=True,
    )
    return dict(line.split("=", 1) for line in proc.stdout.splitlines() if line)


class CliContractTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.env = make_fake_root(self.tmp)
        self.profiles = Path(self.env["LEGION_POWERCTL_ETC_DIR"]) / "profiles.d"

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_cli(self, *args, extra_env=None):
        env = dict(os.environ)
        env.update(self.env)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(CLI), *args], capture_output=True, text=True, env=env, check=False
        )

    def test_real_status_json_parses_into_the_model(self):
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(proc.stdout)
        self.assertEqual(status.active_profile, "balanced-plus")
        self.assertEqual(status.cpu_driver, "amd-pstate-epp")
        self.assertEqual(status.cpu_epp, "balance_performance")
        self.assertEqual({p.name for p in status.profiles}, {"balanced-plus", "quiet"})
        active = next(p for p in status.profiles if p.name == "balanced-plus")
        self.assertTrue(active.valid)
        self.assertIsInstance(active.stapm_w, int)
        self.assertLessEqual(active.stapm_w, active.slow_w)
        self.assertLessEqual(active.slow_w, active.fast_w)
        self.assertEqual(status.last_apply["profile"], "balanced-plus")

    def test_real_output_matches_the_fixture_value_for_value(self):
        real = json.loads(self.run_cli("status", "--json").stdout)
        fixture = json.loads((FIXTURES / "status.json").read_text())
        hint = "run gui/tests/fixtures/regenerate-status.sh"

        def without_paths(document):
            return {k: v for k, v in document.items() if k not in ("profiles", "ryzenadj")}

        self.assertEqual(set(real), set(fixture), f"top-level keys drifted; {hint}")
        self.assertEqual(without_paths(real), without_paths(fixture), hint)

        real_profiles = {p["name"]: p for p in real["profiles"]}
        fixture_profiles = {p["name"]: p for p in fixture["profiles"]}
        shared = sorted(set(real_profiles) & set(fixture_profiles))
        self.assertEqual(shared, ["balanced-plus", "quiet"], f"the two roots diverged; {hint}")
        for name in shared:
            self.assertEqual(real_profiles[name], fixture_profiles[name], f"{name} drifted; {hint}")

    def test_schema_version_is_the_one_the_gui_supports(self):
        real = json.loads(self.run_cli("status", "--json").stdout)
        self.assertEqual(real["schema_version"], model.SCHEMA_VERSION)

    def test_service_is_null_when_systemctl_is_missing(self):
        real = json.loads(self.run_cli("status", "--json", extra_env={
            "LEGION_POWERCTL_SYSTEMCTL_BIN": str(self.tmp / "absent-systemctl"),
        }).stdout)
        self.assertIsNone(real["service"])
        status = model.parse_status(json.dumps(real))
        self.assertIsNone(status.service_enabled)
        self.assertIsNone(status.service_active)

    def test_waybar_contract_is_json_with_the_documented_keys(self):
        proc = self.run_cli("status", "--waybar")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        doc = json.loads(proc.stdout)
        self.assertEqual(set(doc), {"text", "alt", "class", "tooltip"})
        self.assertEqual(doc["alt"], "balanced-plus")
        self.assertEqual(doc["class"], "balanced-plus")
        self.assertIn("balanced-plus", doc["text"])

    def test_invalid_profile_does_not_break_the_document(self):
        (self.profiles / "broken.conf").write_text("STAPM_W=999\nSLOW_W=1\nFAST_W=1\nTEMP_C=82\n")
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        broken = next(p for p in status.profiles if p.name == "broken")
        self.assertFalse(broken.valid)
        self.assertTrue(next(p for p in status.profiles if p.name == "quiet").valid)

    def test_real_doctor_output_is_entirely_parseable(self):
        proc = self.run_cli("doctor")
        report = model.parse_doctor(proc.stdout, proc.returncode)
        for raw in proc.stdout.splitlines():
            if not raw.strip():
                continue
            self.assertTrue(
                model.DOCTOR_LINE_RE.match(raw) or model.DOCTOR_RESULT_RE.match(raw.strip()),
                f"doctor printed a line the GUI silently drops: {raw!r}",
            )
        self.assertTrue(report.lines, "doctor produced no check lines at all")
        self.assertEqual(report.failures, sum(1 for x in report.lines if x.status == "FAIL"))
        self.assertEqual(report.warnings, sum(1 for x in report.lines if x.status == "WARN"))

    def test_doctor_fixture_covers_every_check_the_cli_can_emit(self):
        emitted = set(re.findall(r"^\s*doctor_line \S+ (\S+)", CLI.read_text(), re.M))
        fixture = model.parse_doctor((FIXTURES / "doctor.txt").read_text(), 0)
        self.assertEqual(
            {line.label for line in fixture.lines}, emitted,
            "doctor.txt no longer matches the checks the CLI can print; "
            "run gui/tests/fixtures/regenerate-doctor.sh",
        )

    def test_model_constants_match_the_cli(self):
        text = CLI.read_text()

        def cli_bound(name):
            match = re.search(rf'^readonly {name}="\$\{{\w+:-(\d+)\}}"$', text, re.M)
            self.assertIsNotNone(match, f"{name} is no longer a readonly default in the CLI")
            return int(match.group(1))

        def cli_enum(name):
            match = re.search(rf"^readonly -a {name}=\((.*)\)$", text, re.M)
            self.assertIsNotNone(match, f"{name} is no longer a one-line array in the CLI")
            return tuple(match.group(1).split())

        self.assertEqual(model.POWER_MIN_W, cli_bound("MIN_POWER_W"))
        self.assertEqual(model.POWER_MAX_W, cli_bound("MAX_POWER_W"))
        self.assertEqual(model.TEMP_MIN_C, cli_bound("MIN_TEMP_C"))
        self.assertEqual(model.TEMP_MAX_C, cli_bound("MAX_TEMP_C"))
        self.assertEqual(model.POWER_PROFILES, cli_enum("POWER_PROFILE_VALUES"))
        self.assertEqual(model.BOOST_VALUES, cli_enum("BOOST_VALUES"))
        self.assertEqual(model.EPP_VALUES, cli_enum("EPP_VALUES"))
        self.assertIn(model.PROFILE_NAME_RE.pattern, text)

    def test_a_new_profile_starts_where_the_cli_would_start_it(self):
        block = re.search(r"^set_profile_defaults\(\) \{\n(.*?)^\}", CLI.read_text(), re.M | re.S)
        self.assertIsNotNone(block, "set_profile_defaults is no longer a plain block")
        cli_defaults = {
            key: value
            for key, _, value in re.findall(r'^\s*(\w+)=("?)(.*?)\2$', block.group(1), re.M)
        }
        self.assertEqual(len(cli_defaults), 13, cli_defaults)
        self.assertEqual(
            {key: value for key, value in cli_defaults.items() if key.startswith("GPU_")},
            {"GPU_POWER_LIMIT": "", "GPU_CLOCK_MAX": ""},
            "a new profile must leave the GPU untouched",
        )
        self.assertEqual(
            cli_defaults.pop("X3D_MODE"), "", "a new profile must leave the X3D preference untouched"
        )
        draft = model.Profile(name="draft")
        self.assertEqual(
            {
                "STAPM_W": str(draft.stapm_w),
                "SLOW_W": str(draft.slow_w),
                "FAST_W": str(draft.fast_w),
                "TEMP_C": str(draft.temp_c),
                "POWER_PROFILE": draft.power_profile,
                "MIN_FREQ_MHZ": draft.min_freq_mhz,
                "MAX_FREQ_MHZ": draft.max_freq_mhz,
                "BOOST": draft.boost,
                "EPP": draft.epp,
                "GPU_POWER_LIMIT": draft.gpu_power_limit,
                "GPU_CLOCK_MAX": draft.gpu_clock_max,
            },
            {key: value for key, value in cli_defaults.items() if key != "PROFILE_DESCRIPTION"},
        )

    def test_the_balanced_plus_ceiling_is_the_cli_ceiling(self):
        self.assertIn(
            f"readonly BALANCED_PLUS_MAX_TEMP_C={model.BALANCED_PLUS_MAX_TEMP_C}\n",
            CLI.read_text(),
        )

    def test_the_frequency_bounds_are_the_cli_bounds(self):
        text = CLI.read_text()
        self.assertIn("(( value >= 100 && value <= 10000 ))", text)
        self.assertTrue(model.valid_frequency("100"))
        self.assertTrue(model.valid_frequency("10000"))
        self.assertFalse(model.valid_frequency("99"))
        self.assertFalse(model.valid_frequency("10001"))

    def test_description_with_quotes_and_backslashes_round_trips(self):
        tricky = 'He said "hi" \\ and left'
        proc = self.run_cli(
            "configure", "tricky", "--stapm", "50", "--slow", "55",
            "--fast", "60", "--temp", "80", "--description", tricky,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(next(p for p in status.profiles if p.name == "tricky").description, tricky)

    def test_the_configure_argv_the_gui_builds_is_accepted_and_round_trips(self):
        profile = model.Profile(
            name="from-gui", stapm_w=48, slow_w=52, fast_w=61, temp_c=79,
            power_profile="power-saver", min_freq_mhz="1200", max_freq_mhz="4200",
            boost="off", epp="balance_power",
            description='He said "hi" and used a \\ backslash',
        )
        proc = self.run_cli(*model.build_configure_args(profile))
        self.assertEqual(proc.returncode, 0, proc.stderr)

        status = model.parse_status(self.run_cli("status", "--json").stdout)
        written = next(p for p in status.profiles if p.name == "from-gui")
        self.assertTrue(written.valid, "the CLI wrote a profile it then calls invalid")
        self.assertEqual(written, profile)
        self.assertEqual(
            status.active_profile, "balanced-plus",
            "configure without --select changed which profile boots",
        )

    def test_the_gpu_values_the_gui_sends_round_trip_and_empty_clears_them(self):
        profile = model.Profile(
            name="gpu-gui", stapm_w=48, slow_w=52, fast_w=61, temp_c=79,
            gpu_power_limit="120", gpu_clock_max="2100",
        )
        proc = self.run_cli(*model.build_configure_args(profile))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(next(p for p in status.profiles if p.name == "gpu-gui"), profile)
        written = (self.profiles / "gpu-gui.conf").read_text().splitlines()
        self.assertIn("GPU_POWER_LIMIT=120", written)
        self.assertIn("GPU_CLOCK_MAX=2100", written)

        cleared = dataclasses.replace(profile, gpu_power_limit="", gpu_clock_max="")
        proc = self.run_cli(*model.build_configure_args(cleared))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(next(p for p in status.profiles if p.name == "gpu-gui"), cleared)
        written = (self.profiles / "gpu-gui.conf").read_text()
        self.assertNotRegex(written, r"(?m)^GPU_POWER_LIMIT=.")
        self.assertNotRegex(written, r"(?m)^GPU_CLOCK_MAX=.")

    def test_the_real_gpu_numbers_reach_the_gui_as_the_fake_driver_reports_them(self):
        proc = self.run_cli("status", "--json", extra_env={
            "LEGION_FAKE_GPU_LIMIT_W": "87.5", "LEGION_FAKE_GPU_DEFAULT_W": "60.00",
            "LEGION_FAKE_GPU_MIN_W": "10.00", "LEGION_FAKE_GPU_MAX_W": "150.00",
            "LEGION_FAKE_GPU_MAX_CLOCK_MHZ": "2850",
        })
        self.assertEqual(proc.returncode, 0, proc.stderr)
        facts = model.parse_status(proc.stdout).gpu
        self.assertEqual(facts.state, "active")
        self.assertEqual(
            (facts.limit_w, facts.default_w, facts.min_w, facts.max_w, facts.max_clock_mhz),
            (87.5, 60.0, 10.0, 150.0, 2850.0),
        )
        self.assertEqual(gpu.fragment(facts, None), "GPU limit 87.5 W")

        proc = self.run_cli("status", "--json", extra_env={
            "LEGION_FAKE_GPU_POWER_MANAGEMENT": "[Not Supported]",
            "LEGION_FAKE_GPU_MAX_CLOCK_MHZ": "[N/A]",
        })
        facts = model.parse_status(proc.stdout).gpu
        self.assertIs(facts.power_settable, False)
        self.assertIsNone(facts.max_clock_mhz)

    def test_an_applied_cap_reaches_the_spoken_strip_from_the_set_record(self):
        proc = self.run_cli(*model.build_configure_args(
            model.Profile(name="capped", gpu_power_limit="120", gpu_clock_max="2100"),
            apply_now=True,
        ))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        state = runstate.run_state(model.parse_status(self.run_cli("status", "--json").stdout))
        self.assertEqual(state.gpu_cap_mhz, 2100.0)
        self.assertEqual(state.gpu.power_settable, True)
        self.assertEqual(
            gpu.fragment(state.gpu, state.gpu_cap_mhz), "GPU limit 120 W, GPU clock cap 2100 MHz"
        )

    def test_an_asleep_gpu_is_not_woken_by_the_status_poll(self):
        pci = Path(self.env["LEGION_POWERCTL_PCI_ROOT"]) / "0000:01:00.0" / "power"
        (pci / "runtime_status").write_text("suspended")
        calls = Path(self.env["LEGION_FAKE_NVIDIA_SMI_CALLS"])
        calls.write_text("")
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls.read_text(), "", "status --json ran nvidia-smi on an asleep GPU")
        status = model.parse_status(proc.stdout)
        self.assertEqual(status.gpu.state, "asleep")
        self.assertEqual(gpu.fragment(status.gpu, None), "NVIDIA GPU asleep, not read")

    def test_the_select_and_delete_argv_the_gui_builds_are_accepted_by_the_cli(self):
        self.assertEqual(self.run_cli(*model.build_select_args("quiet")).returncode, 0)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(status.active_profile, "quiet")

        proc = self.run_cli(*model.build_delete_args("balanced-plus"))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertNotIn("balanced-plus", [p.name for p in status.profiles])

    def test_the_configure_select_argv_the_pin_builds_writes_and_selects_at_once(self):
        profile = model.Profile(name="pinned", stapm_w=40, slow_w=45, fast_w=50, temp_c=70)
        proc = self.run_cli(*model.build_configure_args(profile, select=True))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(status.active_profile, "pinned")
        written = next(p for p in status.profiles if p.name == "pinned")
        self.assertEqual((written.stapm_w, written.temp_c), (40, 70))

    def test_the_go_back_argv_re_applies_a_saved_profile_and_keeps_it_for_boot(self):
        proc = self.run_cli(*model.build_select_args("quiet", apply_now=True))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(status.last_apply["profile"], "quiet")
        self.assertEqual(status.active_profile, "quiet")

    def test_go_back_restores_the_running_profile_and_the_original_boot_profile(self):
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        quiet = next(p for p in status.profiles if p.name == "quiet")
        pinned = model.Profile(name="pinned", stapm_w=40, slow_w=45, fast_w=50, temp_c=70)
        proc = self.run_cli(*model.build_configure_args(pinned, select=True))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        proc = self.run_cli(*model.build_configure_args(quiet, apply_now=True, select=True))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for argv in (model.build_apply_args("balanced-plus"), model.build_select_args("pinned")):
            proc = self.run_cli(*argv)
            self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(status.last_apply["profile"], "balanced-plus")
        self.assertEqual(status.active_profile, "pinned")
        config = Path(self.env["LEGION_POWERCTL_ETC_DIR"]) / "config.conf"
        self.assertIn("ACTIVE_PROFILE=pinned", config.read_text().splitlines())

    def test_the_profile_apply_now_runs_is_the_one_the_next_boot_applies(self):
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        quiet = next(p for p in status.profiles if p.name == "quiet")
        proc = self.run_cli(*model.build_configure_args(quiet, apply_now=True, select=True))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        proc = self.run_cli("apply", "--boot")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Boot apply: profile 'quiet'", proc.stdout + proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(status.last_apply["profile"], "quiet")

    def test_a_new_profile_is_not_given_another_profiles_description(self):
        proc = self.run_cli("configure", "fresh", "--stapm", "40", "--slow", "45",
                            "--fast", "50", "--temp", "70")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertEqual(next(p for p in status.profiles if p.name == "fresh").description, "")

    def test_a_firmware_revert_reaches_the_gui_as_a_failed_badge(self):
        state_file = self.env["LEGION_FAKE_RYZENADJ_STATE"]
        Path(state_file).write_text("stapm=54000\nslow=65000\nfast=65000\ntctl=95\n")
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stderr, "")
        status = model.parse_status(proc.stdout)
        self.assertEqual(status.live_limits["state"], "reverted")
        self.assertEqual(status.live_limits["source"], "live")
        state = runstate.run_state(status)
        self.assertEqual(state.mark(), ("reverted by firmware", "FAIL"))
        detail = state.mark_detail()
        self.assertTrue(detail.startswith("STAPM wanted 70, reads 54"), detail)

        proc = self.run_cli("status", "--json", extra_env={"LEGION_FAKE_RYZENADJ_NO_INFO": "1"})
        status = model.parse_status(proc.stdout)
        self.assertEqual(status.live_limits["source"], "record")
        state = runstate.run_state(status)
        self.assertEqual(state.mark(), ("reverted by firmware", "FAIL"))
        self.assertIn("(last checked ", state.mark_detail())

    def test_the_live_states_the_cli_can_report_are_the_ones_the_gui_reads(self):
        text = CLI.read_text()
        block = re.search(r"^collect_live_limits\(\) \{\n(.*?)^\}", text, re.M | re.S)
        self.assertIsNotNone(block, "collect_live_limits is no longer a plain block")
        assigned = set(re.findall(r"\bLIVE_STATE=([a-z_]+)", block.group(1)))
        recorded = re.search(r"^readonly -a LIVE_RECORD_STATES=\((.*)\)$", text, re.M)
        self.assertIsNotNone(recorded, "LIVE_RECORD_STATES is no longer a one-line array")
        self.assertEqual(assigned | set(recorded.group(1).split()), set(runstate.LIVE_STATES))
        self.assertLessEqual(set(recorded.group(1).split()), assigned)

    def test_power_source_boot_object_reports_the_ac_profile(self):
        config = Path(self.env["LEGION_POWERCTL_CONFIG_FILE"])
        config.write_text("ACTIVE_PROFILE=balanced-plus\nAC_PROFILE=quiet\n")
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(proc.stdout)
        self.assertEqual(real["schema_version"], 1)
        self.assertEqual(real["boot"]["ac_profile"], "quiet")
        self.assertEqual(real["boot"]["power_source"], "ac")
        self.assertEqual(real["boot"]["profile"], "quiet")
        self.assertIsNone(real["boot"]["battery_profile"])
        status = model.parse_status(proc.stdout)
        cell = runstate.boot_cell(status, "quiet")
        self.assertEqual((cell.caption, cell.text, cell.same),
                         ("ON AC / ON BATTERY", "quiet / balanced-plus", "(same)"))

    def test_the_gpu_object_has_the_documented_keys_in_order(self):
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(proc.stdout)
        keys = list(real)
        self.assertEqual(keys.index("gpu") + 1, keys.index("gpu_set"), "gpu must precede gpu_set")
        self.assertEqual(
            keys.index("gpu_set") + 1, keys.index("profiles"), "gpu_set must precede profiles"
        )
        self.assertEqual(list(real["gpu"]), GPU_KEYS)
        self.assertEqual(real["gpu"]["state"], "active")
        self.assertEqual(model.parse_status(proc.stdout).active_profile, "balanced-plus")

    def test_the_platform_object_has_the_documented_keys_in_order(self):
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(proc.stdout)
        self.assertEqual(list(real)[-1], "platform", "platform must be the last key")
        self.assertEqual(
            list(real["platform"]),
            ["profile", "choices", "bios_version", "bios_date", "charger", "dgpu_outputs"],
        )
        self.assertEqual(list(real["platform"]["charger"]), ["source", "watts"])
        self.assertEqual(model.parse_status(proc.stdout).active_profile, "balanced-plus")

    def test_a_gui_save_keeps_the_gpu_keys_it_does_not_edit(self):
        (self.profiles / "gpu.conf").write_text(
            "STAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\n"
            "GPU_POWER_LIMIT=120\nGPU_CLOCK_MAX=1900\n"
        )
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        profile = next(p for p in status.profiles if p.name == "gpu")
        self.assertTrue(profile.valid)
        proc = self.run_cli(*model.build_configure_args(dataclasses.replace(profile, stapm_w=45)))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = (self.profiles / "gpu.conf").read_text().splitlines()
        self.assertIn("STAPM_W=45", lines)
        self.assertIn("GPU_POWER_LIMIT=120", lines)
        self.assertIn("GPU_CLOCK_MAX=1900", lines)

    def test_a_gui_save_keeps_the_x3d_mode_it_does_not_edit(self):
        (self.profiles / "x3d.conf").write_text(
            "STAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\nX3D_MODE=cache\n"
        )
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        profile = next(p for p in status.profiles if p.name == "x3d")
        self.assertTrue(profile.valid)
        proc = self.run_cli(*model.build_configure_args(dataclasses.replace(profile, stapm_w=45)))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = (self.profiles / "x3d.conf").read_text().splitlines()
        self.assertIn("STAPM_W=45", lines)
        self.assertIn("X3D_MODE=cache", lines)

    def test_the_x3d_object_follows_cpu_epp_and_each_profile_carries_its_mode(self):
        (self.profiles / "x3d.conf").write_text(
            "STAPM_W=50\nSLOW_W=55\nFAST_W=60\nTEMP_C=80\nX3D_MODE=cache\n"
        )
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(proc.stdout)
        keys = list(real)
        self.assertEqual(keys.index("cpu_epp") + 1, keys.index("x3d"), "x3d must follow cpu_epp")
        self.assertEqual(
            list(real["x3d"]),
            ["layout", "cache_cpus", "frequency_cpus", "l3_groups", "mode", "mode_detail", "mode_set"],
        )
        profiles = {p["name"]: p for p in real["profiles"]}
        for name in ("balanced-plus", "quiet"):
            self.assertIn("x3d_mode", profiles[name], name)
            self.assertIsNone(profiles[name]["x3d_mode"], name)
        self.assertEqual(profiles["x3d"]["x3d_mode"], "cache")
        self.assertEqual(list(profiles["x3d"])[-2:], ["gpu_clock_max_mhz", "x3d_mode"])
        self.assertEqual(model.parse_status(proc.stdout).active_profile, "balanced-plus")

    def test_the_battery_object_follows_x3d_and_the_gui_still_parses_the_document(self):
        proc = self.run_cli("status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(proc.stdout)
        expected = {
            "control": "charge_types",
            "conservation": "off",
            "rapid_charge": "off",
            "configured": None,
        }
        self.assertEqual(real["battery"], expected)
        self.assertEqual(list(real["battery"]), list(expected))
        keys = list(real)
        self.assertEqual(keys.index("x3d") + 1, keys.index("battery"), "battery must follow x3d")
        self.assertEqual(model.parse_status(proc.stdout).active_profile, "balanced-plus")

    def test_status_carries_the_gpu_keys_of_each_profile_and_the_limits_set(self):
        proc = self.run_cli(
            "configure", "gpu", "--stapm", "50", "--slow", "55", "--fast", "60", "--temp", "80",
            "--gpu-power-limit", "150", "--gpu-clock-max", "1800",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(self.run_cli("status", "--json").stdout)
        self.assertIn("gpu_set", real)
        self.assertIsNone(real["gpu_set"])
        profiles = {p["name"]: p for p in real["profiles"]}
        for name in ("balanced-plus", "quiet"):
            self.assertIsNone(profiles[name]["gpu_power_limit_w"], name)
            self.assertIsNone(profiles[name]["gpu_clock_max_mhz"], name)
        self.assertEqual(profiles["gpu"]["gpu_power_limit_w"], 150)
        self.assertEqual(profiles["gpu"]["gpu_clock_max_mhz"], 1800)

        proc = self.run_cli("apply", "gpu")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        real = json.loads(self.run_cli("status", "--json").stdout)
        self.assertEqual(real["gpu_set"]["power_limit_w"], 150)
        self.assertEqual(real["gpu_set"]["clock_max_mhz"], 1800)
        self.assertEqual(real["last_apply"]["gpu_power_applied"], "yes")
        self.assertEqual(real["last_apply"]["gpu_clock_applied"], "accepted")
        self.assertEqual(model.parse_status(json.dumps(real)).last_apply["profile"], "gpu")

    def test_the_default_root_doctor_prints_every_gpu_row(self):
        report = model.parse_doctor(self.run_cli("doctor").stdout, 0)
        rows = {line.label: line.status for line in report.lines}
        for label in GPU_DOCTOR_LABELS:
            self.assertEqual(rows.get(label), "OK", f"{label} is missing or not OK")

    def test_an_apply_records_whether_it_could_verify_the_limits(self):
        self.assertEqual(self.run_cli("apply", "quiet").returncode, 0)
        status = model.parse_status(self.run_cli("status", "--json").stdout)
        self.assertIn("verified", status.last_apply)
        self.assertIn(status.last_apply["verified"], ("yes", "no", "partial", "unknown"))


class EnableOutcomeContractTest(unittest.TestCase):
    def outcomes(self):
        block = re.search(r"^cmd_enable\(\) \{\n(.*?)^\}", CLI.read_text(), re.M | re.S)
        self.assertIsNotNone(block, "cmd_enable is no longer a plain block")
        lines = re.findall(r'success "(\$SERVICE_NAME is enabled[^"]*)"', block.group(1))
        return [
            line.replace("$SERVICE_NAME", "legion-powerctl.service").replace("$drift_detail", "Tctl")
            for line in lines
        ]

    def test_enable_ends_on_one_of_three_lines_and_only_the_first_confirms_the_apply(self):
        outcomes = self.outcomes()
        self.assertEqual(
            len(outcomes), 3,
            f"cmd_enable no longer has three success endings; the GUI reads them: {outcomes}",
        )
        for outcome in outcomes:
            self.assertNotIn("$", outcome, "an ending expands a variable this test does not fill in")
        confirmed, *unconfirmed = outcomes
        self.assertEqual(
            runstate.service_on_message(f"{confirmed}\n"),
            "Boot service on; the boot profile was applied.",
        )
        for outcome in unconfirmed:
            with self.subTest(outcome=outcome):
                tail = outcome.partition("reported success; ")[2]
                self.assertTrue(tail, "the ending no longer says what was not read back")
                message = runstate.service_on_message(f"{outcome}\n")
                self.assertEqual(message, f"Boot service on. The service reported success; {tail}")
                self.assertNotIn("applied", message)


class DesktopEntryContractTest(unittest.TestCase):
    def setUp(self):
        self.entry = dict(
            line.split("=", 1)
            for line in (REPO / "desktop" / "legion-powerctl.desktop").read_text().splitlines()
            if "=" in line and not line.startswith("[")
        )

    def test_startup_wm_class_matches_the_application_name(self):
        app_name = re.search(
            r'setApplicationName\("([^"]+)"\)',
            (REPO / "gui" / "legion_powerctl_gui" / "__main__.py").read_text(),
        )
        self.assertIsNotNone(app_name, "the app no longer sets an application name")
        self.assertEqual(self.entry.get("StartupWMClass"), app_name.group(1))

    def test_exec_matches_the_installed_launcher(self):
        self.assertEqual(self.entry["Exec"], "legion-powerctl-gui")
        self.assertTrue((REPO / "bin" / "legion-powerctl-gui").exists())


if __name__ == "__main__":
    unittest.main()
