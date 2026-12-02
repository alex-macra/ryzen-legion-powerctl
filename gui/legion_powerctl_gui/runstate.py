# SPDX-License-Identifier: MIT

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime

from . import gpu, model

ASCII_DIGITS = re.compile(r"[0-9]+")

LIVE_STATES = ("in_force", "reverted", "not_in_force", "partly_read", "unreadable", "needs_root")
LIVE_MARKS = {
    "reverted": ("reverted by firmware", "FAIL"),
    "not_in_force": ("limits not in force", "FAIL"),
    "in_force": ("confirmed", "OK"),
}

LIMITS = (
    ("Sustained", "stapm_w", "W"),
    ("Slow PPT", "slow_w", "W"),
    ("Fast PPT", "fast_w", "W"),
    ("Ceiling", "temp_c", "C"),
)


@dataclass
class RunState:
    profile: str = ""
    stapm_w: int | None = None
    slow_w: int | None = None
    fast_w: int | None = None
    temp_c: int | None = None
    result: str = ""
    verified: str = ""
    applied_at: str = ""
    live: str = ""
    live_detail: str = ""
    live_checked_at: str = ""
    gpu: gpu.Facts | None = None
    gpu_cap_mhz: float | None = None

    @property
    def applied(self) -> bool:
        return bool(self.profile)

    @property
    def partial(self) -> bool:
        return self.result == "partial"

    def headline(self) -> str:
        if not self.applied:
            return "Firmware defaults"
        return f"{self.profile} - PARTIALLY APPLIED" if self.partial else self.profile

    def limits(self) -> list[int] | None:
        values = [getattr(self, key) for _label, key, _unit in LIMITS]
        return values if self.applied and None not in values else None

    def summary(self) -> str:
        if not self.applied:
            return "nothing applied since this boot"
        values = self.limits()
        if values is None:
            return ""
        stapm, slow, fast, temp = values
        return f"{stapm}/{slow}/{fast} W, {temp} C cap"

    def mark(self) -> tuple[str, str]:
        if not self.applied:
            return ("", "NEUTRAL")
        if self.partial:
            return ("limits did not take", "FAIL")
        if self.live in LIVE_MARKS:
            return LIVE_MARKS[self.live]
        if self.verified == "yes":
            return ("confirmed", "OK")
        if self.verified == "no":
            return ("limits did not take", "FAIL")
        if self.verified == "partial":
            return ("partly confirmed", "WARN")
        return ("unverified", "WARN")

    def mark_detail(self) -> str:
        if self.live not in ("reverted", "not_in_force", "partly_read") or not self.live_detail:
            return ""
        checked = f" (last checked {self.live_checked_at})" if self.live_checked_at else ""
        return f"{self.live_detail}{checked}"

    def announcement(self, mark: str) -> str:
        extra = gpu.fragment(self.gpu, self.gpu_cap_mhz)
        return self.cpu_announcement(mark) + (f"; {extra}" if extra else "")

    def cpu_announcement(self, mark: str) -> str:
        if not self.applied:
            return "Running now: firmware defaults, nothing applied since this boot"
        detail = self.summary()
        tail = f", {mark}" if mark else ""
        why = self.mark_detail()
        tail += f": {why}" if why else ""
        return f"Running now: {self.headline()}{', ' + detail if detail else ''}{tail}"

    def when(self, now: datetime | None = None) -> str:
        if not self.applied_at:
            return ""
        try:
            stamp = datetime.fromisoformat(self.applied_at)
        except ValueError:
            return f"applied {self.applied_at}"
        reference = now or datetime.now(tz=stamp.tzinfo)
        if stamp.date() == reference.date():
            return f"applied {stamp:%H:%M} today"
        return f"applied {stamp:%Y-%m-%d %H:%M}"


def run_state(status: model.Status) -> RunState:
    record = status.last_apply or {}
    state = RunState(
        profile=str(record.get("profile", "")),
        result=str(record.get("result", "")),
        verified=str(record.get("verified", "")),
        applied_at=str(record.get("applied_at", "")),
    )
    live = status.live_limits or {}
    state.live = live.get("state") if live.get("state") in LIVE_STATES else ""
    state.live_detail = str(live.get("detail") or "")
    state.live_checked_at = str(live.get("checked_at") or "")
    state.gpu, state.gpu_cap_mhz = status.gpu, gpu.recorded_cap(status.gpu_set)
    for _label, key, _unit in LIMITS:
        raw = str(record.get(key))
        setattr(state, key, int(raw) if ASCII_DIGITS.fullmatch(raw) else None)
    return state


@dataclass
class Delta:
    label: str
    was: int
    now: int
    unit: str


def raising_deltas(running: RunState, profile: model.Profile) -> list[Delta]:
    if not running.applied:
        return []
    deltas = []
    for label, key, unit in LIMITS:
        was, target = getattr(running, key), getattr(profile, key)
        if was is not None and target > was:
            deltas.append(Delta(label, was, target, unit))
    return deltas


def service_badge(enabled: str | None, active: str | None) -> tuple[str, str]:
    if not enabled:
        return ("Boot service: unavailable", "NEUTRAL")
    text = f"Boot service: {enabled} / {active}"
    if active == "failed":
        return (text, "FAIL")
    if enabled == "enabled" and active == "active":
        return (text, "OK")
    if enabled == "disabled" and active in (None, "", "inactive", "dead"):
        return (text, "NEUTRAL")
    return (text, "WARN")


@dataclass
class BootCell:
    caption: str
    text: str
    spoken: str
    same: str


SOURCE_SPOKEN = {"ac": " Now on AC power.", "battery": " Now on battery."}


def _boot_name(value: object) -> str:
    return value if isinstance(value, str) and model.valid_profile_name(value) else ""


def boot_cell(status: model.Status, running_profile: str) -> BootCell:
    active = status.active_profile
    boot = status.boot or {}
    on_ac, on_battery = _boot_name(boot.get("ac_profile")), _boot_name(boot.get("battery_profile"))
    if not on_ac and not on_battery:
        same = "(same)" if active and active == running_profile else ""
        return BootCell("AT BOOT", active or "-", "", same)
    on_ac, on_battery = on_ac or active or "-", on_battery or active or "-"
    spoken = f"On AC: {on_ac}. On battery: {on_battery}."
    spoken += SOURCE_SPOKEN.get(str(boot.get("power_source")), "")
    profile = _boot_name(boot.get("profile"))
    same = "(same)" if profile and profile == running_profile else ""
    return BootCell("ON AC / ON BATTERY", f"{on_ac} / {on_battery}", spoken, same)


ENABLE_APPLIED = "is enabled and the active profile was applied."
ENABLE_REPORTED = "is enabled and reported success; "


def service_on_message(stdout: str) -> str:
    lines = [line.strip() for line in stdout.splitlines() if line.strip()]
    outcome = lines[-1] if lines else ""
    if outcome.endswith(ENABLE_APPLIED):
        return "Boot service on; the boot profile was applied."
    _unit, reported, tail = outcome.partition(ENABLE_REPORTED)
    if reported:
        return f"Boot service on. The service reported success; {tail}"
    return "Boot service on."
