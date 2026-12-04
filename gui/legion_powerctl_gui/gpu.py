# SPDX-License-Identifier: MIT

from __future__ import annotations

import re
from dataclasses import dataclass

STATES = ("active", "asleep", "no_driver", "no_nvidia_smi", "unreadable")
NOT_SUPPORTED = "not_supported"
POWER_KEY, CLOCK_KEY = "gpu_power_limit_w", "gpu_clock_max_mhz"
POWER_OUTCOME, CLOCK_OUTCOME = "gpu_power_applied", "gpu_clock_applied"
POWER_RANGE_W = (1, 1000)
CLOCK_RANGE_MHZ = (1, 10000)
LEAVE = "Leave as is"

NUMBER_RE = re.compile(r"[0-9]+(\.[0-9]+)?")
DIGITS_RE = re.compile(r"[0-9]+")
VALUE_RE = re.compile(r"[1-9][0-9]*")
CLI_DIGITS = 10

NO_GPU = "No NVIDIA GPU reported; GPU values stay in the profile and are skipped at apply."
ASLEEP = (
    "The NVIDIA GPU is asleep, so its range was not read; the CLI checks it when it applies."
)
UNSETTABLE = (
    "{label}: the driver does not allow changing it on this GPU; apply skips it with a warning."
)
UNKNOWN = "{label}: driver range unknown; the CLI checks it when it applies."


@dataclass(frozen=True)
class Facts:
    state: str
    limit_w: float | None = None
    default_w: float | None = None
    min_w: float | None = None
    max_w: float | None = None
    max_clock_mhz: float | None = None
    power_settable: bool | None = None
    clock_settable: bool | None = None

    @property
    def awake(self) -> bool:
        return self.state != "asleep"

    def power_range(self) -> tuple[float, float] | None:
        if self.min_w is None or self.max_w is None or self.min_w > self.max_w:
            return None
        return self.min_w, self.max_w


def number(raw, bounds: tuple[int, int]) -> float | None:
    if isinstance(raw, str) and NUMBER_RE.fullmatch(raw):
        raw = float(raw)
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        return None
    low, high = bounds
    return float(raw) if low <= raw <= high else None


def fmt(value: float) -> str:
    return f"{value:.2f}".rstrip("0").rstrip(".")


def settable(control, outcome, worked: str) -> bool | None:
    if control == NOT_SUPPORTED or outcome == "unsupported":
        return False
    return True if outcome == worked else None


def parse_facts(raw, last_apply=None) -> Facts | None:
    if not isinstance(raw, dict):
        return None
    state = raw.get("state") if raw.get("state") in STATES else "unreadable"
    if state != "active":
        return Facts(state=state)
    record = last_apply if isinstance(last_apply, dict) else {}
    return Facts(
        state=state,
        limit_w=number(raw.get("enforced_power_limit_w"), POWER_RANGE_W),
        default_w=number(raw.get("default_power_limit_w"), POWER_RANGE_W),
        min_w=number(raw.get("min_power_limit_w"), POWER_RANGE_W),
        max_w=number(raw.get("max_power_limit_w"), POWER_RANGE_W),
        max_clock_mhz=number(raw.get("max_graphics_clock_mhz"), CLOCK_RANGE_MHZ),
        power_settable=settable(raw.get("power_limit_control"), record.get(POWER_OUTCOME), "yes"),
        clock_settable=settable(
            raw.get("clock_lock_control"), record.get(CLOCK_OUTCOME), "accepted"
        ),
    )


def recorded_cap(gpu_set) -> float | None:
    if not isinstance(gpu_set, dict):
        return None
    return number(gpu_set.get("clock_max_mhz"), CLOCK_RANGE_MHZ)


def profile_text(raw) -> str:
    if raw is None:
        return ""
    if type(raw) is int:
        return str(raw)
    if isinstance(raw, str) and (raw == "" or DIGITS_RE.fullmatch(raw)):
        return raw
    raise ValueError(f"a GPU limit must be whole digits or empty, not {raw!r}")


def profile_values(entry: dict) -> dict[str, str]:
    return {
        "gpu_power_limit": profile_text(entry.get(POWER_KEY)),
        "gpu_clock_max": profile_text(entry.get(CLOCK_KEY)),
    }


def entered(text: str) -> str:
    text = text.strip()
    return "" if text in ("", LEAVE) else text


def value_problems(power: str, clock: str) -> list[str]:
    problems = []
    if power and not VALUE_RE.fullmatch(power):
        problems.append("GPU power limit must be a whole number of watts, or Leave as is.")
    if clock and not VALUE_RE.fullmatch(clock):
        problems.append("GPU clock cap must be a whole number of MHz, or Leave as is.")
    return problems


def whole(text: str) -> float:
    return int(text) if len(text) <= CLI_DIGITS else float("inf")


def range_problems(profile, facts: Facts | None) -> list[str]:
    if facts is None:
        return []
    problems = []
    power, clock = profile.gpu_power_limit, profile.gpu_clock_max
    span = facts.power_range()
    if span and facts.power_settable is not False and VALUE_RE.fullmatch(power):
        low, high = span
        if not low <= whole(power) <= high:
            problems.append(f"GPU power limit must be {fmt(low)}-{fmt(high)} W, the driver's range.")
    top = facts.max_clock_mhz
    if top is not None and facts.clock_settable is not False and VALUE_RE.fullmatch(clock):
        if whole(clock) > top:
            problems.append(
                f"GPU clock cap must be at most {fmt(top)} MHz, the driver's design maximum."
            )
    return problems


def caption(facts: Facts | None) -> str:
    if facts is None:
        return NO_GPU
    if not facts.awake:
        return ASLEEP
    power, clock = "GPU power limit", "GPU clock cap"
    if facts.power_settable is False:
        power_line = UNSETTABLE.format(label=power)
    elif span := facts.power_range():
        default = f", default {fmt(facts.default_w)} W" if facts.default_w is not None else ""
        power_line = f"{power}: driver range {fmt(span[0])}-{fmt(span[1])} W{default}."
    else:
        power_line = UNKNOWN.format(label=power)
    if facts.clock_settable is False:
        clock_line = UNSETTABLE.format(label=clock)
    elif facts.max_clock_mhz is not None:
        clock_line = (
            f"{clock}: up to {fmt(facts.max_clock_mhz)} MHz;"
            " the CLI checks the lowest supported clock when it applies."
        )
    else:
        clock_line = UNKNOWN.format(label=clock)
    return f"{power_line}\n{clock_line}"


def fragment(facts: Facts | None, cap: float | None) -> str:
    if facts is None:
        return ""
    if not facts.awake:
        return "NVIDIA GPU asleep, not read"
    live = facts.limit_w if facts.state == "active" else None
    text = f"GPU limit {fmt(live)} W" if live is not None else "GPU limit unreadable"
    return f"{text}, GPU clock cap {fmt(cap)} MHz" if cap is not None else text
