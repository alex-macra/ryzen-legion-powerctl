# SPDX-License-Identifier: MIT

import ast
import json
import unittest
from pathlib import Path

from legion_powerctl_gui import gpu, model

FIXTURE = Path(__file__).parent / "fixtures" / "status.json"
ACTIVE = json.loads(FIXTURE.read_text(encoding="utf-8"))["gpu"]
RANGE = "GPU power limit: driver range 5-175 W, default 80 W."
CLOCK = (
    "GPU clock cap: up to 3090 MHz; the CLI checks the lowest supported clock when it applies."
)
POWER_UNKNOWN = "GPU power limit: driver range unknown; the CLI checks it when it applies."
CLOCK_UNKNOWN = "GPU clock cap: driver range unknown; the CLI checks it when it applies."
POWER_SKIP = (
    "GPU power limit: the driver does not allow changing it on this GPU;"
    " apply skips it with a warning."
)
CLOCK_SKIP = (
    "GPU clock cap: the driver does not allow changing it on this GPU;"
    " apply skips it with a warning."
)


def facts(last_apply=None, **changes):
    return gpu.parse_facts(dict(ACTIVE, **changes), last_apply)


def profile(power="", clock=""):
    return model.Profile(name="p", gpu_power_limit=power, gpu_clock_max=clock)


class ParseFactsTest(unittest.TestCase):
    def test_the_fixture_gpu_reads_as_numbers(self):
        read = facts()
        self.assertEqual(read.state, "active")
        self.assertEqual(
            (read.limit_w, read.default_w, read.min_w, read.max_w, read.max_clock_mhz),
            (175.0, 80.0, 5.0, 175.0, 3090.0),
        )
        self.assertIsNone(read.power_settable, "untested is not a yes")
        self.assertIsNone(read.clock_settable)

    def test_absent_or_null_or_not_an_object_is_no_gpu(self):
        for raw in (None, "active", ["active"], 7, True):
            with self.subTest(raw=raw):
                self.assertIsNone(gpu.parse_facts(raw))

    def test_numbers_may_be_ints_floats_or_plain_decimal_strings(self):
        for raw, expected in ((175, 175.0), (87.5, 87.5), ("175.00", 175.0), ("90", 90.0)):
            with self.subTest(raw=raw):
                self.assertEqual(facts(enforced_power_limit_w=raw).limit_w, expected)

    def test_nothing_that_is_not_a_real_number_in_range_becomes_a_figure(self):
        for raw in (
            "[N/A]", "[Not Supported]", -5, "-5", 0, 0.0, 10000.5, 10**400, True, False,
            "", " 90", "9e1", "\uff19\uff10", float("nan"), float("inf"), [90], {"w": 90}, None,
        ):
            with self.subTest(raw=raw):
                read = facts(enforced_power_limit_w=raw, max_graphics_clock_mhz=raw)
                self.assertIsNone(read.limit_w)
                self.assertIsNone(read.max_clock_mhz)
        self.assertEqual(facts(max_graphics_clock_mhz=10000).max_clock_mhz, 10000.0)
        self.assertIsNone(facts(max_graphics_clock_mhz=10001).max_clock_mhz)
        self.assertEqual(facts(enforced_power_limit_w=1).limit_w, 1.0)
        self.assertEqual(facts(enforced_power_limit_w=1000).limit_w, 1000.0)
        self.assertIsNone(facts(enforced_power_limit_w=1000.5).limit_w)

    def test_a_gpu_that_is_not_active_keeps_no_numbers(self):
        for state in ("asleep", "no_driver", "no_nvidia_smi", "unreadable"):
            with self.subTest(state=state):
                read = facts(state=state)
                self.assertEqual(read.state, state)
                self.assertEqual((read.limit_w, read.max_w, read.max_clock_mhz), (None,) * 3)
        self.assertEqual(facts(state="bogus").state, "unreadable")
        self.assertEqual(facts(state=None).state, "unreadable")

    def test_settable_comes_from_the_control_and_the_last_outcome(self):
        cases = (
            ({}, {}, (None, None)),
            ({"power_limit_control": "not_supported"}, {}, (False, None)),
            ({"clock_lock_control": "not_supported"}, {"gpu_power_applied": "yes"}, (True, False)),
            ({}, {"gpu_power_applied": "unsupported", "gpu_clock_applied": "accepted"},
             (False, True)),
            ({}, {"gpu_power_applied": "accepted", "gpu_clock_applied": "yes"}, (None, None)),
            ({"power_limit_control": "untested"}, {"gpu_power_applied": "refused"}, (None, None)),
            ({"power_limit_control": True}, {}, (None, None)),
        )
        for control, outcome, expected in cases:
            with self.subTest(control=control, outcome=outcome):
                read = facts(outcome, **control)
                self.assertEqual((read.power_settable, read.clock_settable), expected)

    def test_a_last_apply_that_is_not_an_object_counts_as_no_outcome(self):
        for last_apply in (["x"], "yes", 7, None):
            with self.subTest(last_apply=last_apply):
                read = facts(last_apply)
                self.assertEqual((read.power_settable, read.clock_settable), (None, None))
        refused = facts(["x"], power_limit_control="not_supported")
        self.assertFalse(refused.power_settable)

    def test_a_number_is_shown_without_trailing_zeros(self):
        self.assertEqual(gpu.fmt(175.0), "175")
        self.assertEqual(gpu.fmt(87.5), "87.5")
        self.assertEqual(gpu.fmt(100.0), "100")
        self.assertEqual(gpu.fmt(2100), "2100")

    def test_the_set_record_gives_the_cap_only_as_a_number(self):
        self.assertEqual(gpu.recorded_cap({"clock_max_mhz": 2100}), 2100.0)
        for record in (None, [], {}, {"clock_max_mhz": None}, {"clock_max_mhz": "[N/A]"},
                       {"clock_max_mhz": True}, {"clock_max_mhz": -1}):
            with self.subTest(record=record):
                self.assertIsNone(gpu.recorded_cap(record))


class ProfileValuesTest(unittest.TestCase):
    def test_ints_digit_strings_null_and_absent_map_to_text(self):
        for raw, expected in ((120, "120"), ("120", "120"), (None, ""), ("", "")):
            with self.subTest(raw=raw):
                self.assertEqual(
                    gpu.profile_values({"gpu_power_limit_w": raw, "gpu_clock_max_mhz": raw}),
                    {"gpu_power_limit": expected, "gpu_clock_max": expected},
                )
        self.assertEqual(gpu.profile_values({}), {"gpu_power_limit": "", "gpu_clock_max": ""})

    def test_any_other_type_or_text_is_refused(self):
        for raw in (True, 1.5, "1.5", "abc", " 120", "\uff11\uff12", [120], {"w": 1}):
            with self.subTest(raw=raw):
                with self.assertRaises(ValueError):
                    gpu.profile_values({"gpu_clock_max_mhz": raw})

    def test_typed_text_is_collected_stripped_and_leave_as_is_is_empty(self):
        self.assertEqual(gpu.entered("Leave as is"), "")
        self.assertEqual(gpu.entered("  "), "")
        self.assertEqual(gpu.entered(" 120 "), "120")
        self.assertEqual(gpu.entered("abc"), "abc")


class ProblemsTest(unittest.TestCase):
    POWER = "GPU power limit must be a whole number of watts, or Leave as is."
    CLOCK = "GPU clock cap must be a whole number of MHz, or Leave as is."

    def test_the_syntax_is_empty_or_a_whole_number_without_a_leading_zero(self):
        self.assertEqual(gpu.value_problems("", ""), [])
        self.assertEqual(gpu.value_problems("120", "2100"), [])
        for bad in ("0", "012", "12.5", "-5", "abc", "12 W", "\uff11\uff12", "Leave as is"):
            with self.subTest(bad=bad):
                self.assertEqual(gpu.value_problems(bad, bad), [self.POWER, self.CLOCK])

    def test_a_known_range_refuses_values_outside_it(self):
        read = facts()
        self.assertEqual(gpu.range_problems(profile("120", "2100"), read), [])
        self.assertEqual(gpu.range_problems(profile("5", "3090"), read), [])
        self.assertEqual(gpu.range_problems(profile("175", ""), read), [])
        self.assertEqual(
            gpu.range_problems(profile("4", "3091"), read),
            ["GPU power limit must be 5-175 W, the driver's range.",
             "GPU clock cap must be at most 3090 MHz, the driver's design maximum."],
        )
        self.assertEqual(
            gpu.range_problems(profile("176", ""), read),
            ["GPU power limit must be 5-175 W, the driver's range."],
        )

    def test_a_pasted_number_longer_than_the_cli_allows_is_out_of_range_not_a_crash(self):
        huge = "1" * 4301
        self.assertEqual(
            gpu.range_problems(profile(huge, huge), facts()),
            ["GPU power limit must be 5-175 W, the driver's range.",
             "GPU clock cap must be at most 3090 MHz, the driver's design maximum."],
        )
        self.assertEqual(gpu.range_problems(profile("9" * 10, ""), facts()), [
            "GPU power limit must be 5-175 W, the driver's range.",
        ])

    def test_a_minimum_above_the_maximum_is_no_range(self):
        upside_down = facts(min_power_limit_w=175, max_power_limit_w=5)
        self.assertIsNone(upside_down.power_range())
        self.assertEqual(gpu.range_problems(profile("100", ""), upside_down), [])
        self.assertEqual(facts(min_power_limit_w=80, max_power_limit_w=80).power_range(), (80, 80))

    def test_an_unknown_range_checks_nothing_beyond_the_syntax(self):
        far = profile("999", "9999")
        self.assertEqual(gpu.range_problems(far, None), [])
        self.assertEqual(gpu.range_problems(far, facts(state="asleep")), [])
        self.assertEqual(gpu.range_problems(far, facts(state="no_driver")), [])
        self.assertEqual(
            gpu.range_problems(
                far, facts(min_power_limit_w="[N/A]", max_graphics_clock_mhz="[N/A]")
            ),
            [],
        )
        self.assertEqual(gpu.range_problems(profile("abc", "0"), facts()), [])

    def test_a_control_the_driver_refuses_is_not_a_problem(self):
        unsettable = facts(power_limit_control="not_supported", clock_lock_control="not_supported")
        self.assertEqual(gpu.range_problems(profile("999", "9999"), unsettable), [])

    def test_the_model_reports_the_syntax_and_refuses_bad_profiles(self):
        self.assertIn(self.POWER, model.validate_profile(profile("0", "")))
        self.assertIn(self.CLOCK, model.validate_profile(profile("", "x")))
        self.assertEqual(model.validate_profile(profile("120", "2100")), [])


class CaptionTest(unittest.TestCase):
    def test_every_row_of_the_caption_table(self):
        unsupported = {"gpu_power_applied": "unsupported", "gpu_clock_applied": "unsupported"}
        cases = (
            (facts(), f"{RANGE}\n{CLOCK}"),
            (facts({"gpu_power_applied": "yes", "gpu_clock_applied": "accepted"}),
             f"{RANGE}\n{CLOCK}"),
            (facts(default_power_limit_w=None),
             f"GPU power limit: driver range 5-175 W.\n{CLOCK}"),
            (facts(unsupported), f"{POWER_SKIP}\n{CLOCK_SKIP}"),
            (facts(power_limit_control="not_supported"), f"{POWER_SKIP}\n{CLOCK}"),
            (facts(max_power_limit_w=None, max_graphics_clock_mhz="[N/A]"),
             f"{POWER_UNKNOWN}\n{CLOCK_UNKNOWN}"),
            (None, "No NVIDIA GPU reported; GPU values stay in the profile and are skipped at apply."),
            (facts(state="asleep"),
             "The NVIDIA GPU is asleep, so its range was not read; the CLI checks it when it applies."),
        )
        for read, expected in cases:
            with self.subTest(expected=expected):
                self.assertEqual(gpu.caption(read), expected)
        for state in ("no_driver", "no_nvidia_smi", "unreadable"):
            with self.subTest(state=state):
                self.assertEqual(gpu.caption(facts(state=state)), f"{POWER_UNKNOWN}\n{CLOCK_UNKNOWN}")


class FragmentTest(unittest.TestCase):
    def test_the_spoken_fragment(self):
        self.assertEqual(gpu.fragment(facts(), None), "GPU limit 175 W")
        self.assertEqual(
            gpu.fragment(facts(), 2100.0), "GPU limit 175 W, GPU clock cap 2100 MHz"
        )
        self.assertEqual(
            gpu.fragment(facts(enforced_power_limit_w=None), None), "GPU limit unreadable"
        )
        self.assertEqual(
            gpu.fragment(facts(state="unreadable"), 1500.0),
            "GPU limit unreadable, GPU clock cap 1500 MHz",
        )
        self.assertEqual(gpu.fragment(facts(state="asleep"), 2100.0), "NVIDIA GPU asleep, not read")
        self.assertEqual(gpu.fragment(None, 2100.0), "")

    def test_the_gpu_adds_no_strip_tile(self):
        self.assertFalse(hasattr(gpu, "tiles"), "the strip keeps its four CPU figures")


class BoundaryTest(unittest.TestCase):
    def test_gpu_does_not_import_the_model_or_qt(self):
        tree = ast.parse(Path(gpu.__file__).read_text(encoding="utf-8"))
        imported = {
            node.module or "" for node in ast.walk(tree) if isinstance(node, ast.ImportFrom)
        } | {
            alias.name for node in ast.walk(tree) if isinstance(node, ast.Import)
            for alias in node.names
        }
        self.assertFalse({name for name in imported if "PySide" in name or "model" in name})
        self.assertFalse(
            any(alias.name == "model" for node in ast.walk(tree)
                if isinstance(node, ast.ImportFrom) for alias in node.names)
        )


if __name__ == "__main__":
    unittest.main()
