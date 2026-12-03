# legion-powerctl

[![CI](https://github.com/alex-macra/ryzen-legion-powerctl/actions/workflows/ci.yml/badge.svg)](https://github.com/alex-macra/ryzen-legion-powerctl/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Configurable AMD Ryzen CPU power and thermal limits for Lenovo Legion laptops on Arch Linux and CachyOS. It wraps [RyzenAdj](https://github.com/FlyGoat/RyzenAdj).

> RyzenAdj writes low-level CPU power-management values. Support varies by CPU family, firmware, kernel and laptop model, and on an unsupported family a write can hang or lock the machine. Start conservatively, preview with `--dry-run`, test stability before enabling boot persistence, and watch temperatures. If a profile destabilizes your machine, see [Recovery](docs/TROUBLESHOOTING.md#recovery-the-machine-is-unstable-after-applying-a-profile).
>
> Legion is a trademark of Lenovo Group Ltd., used here descriptively. This project is not affiliated with, endorsed by, or supported by Lenovo, AMD, CachyOS, or the RyzenAdj project.

![The control panel: a strip reading RUNNING NOW quiet, 45/50/60 W, 78 C cap, confirmed, beside AT BOOT balanced-plus; a list of four profiles; and the power envelope, thermal ceiling and CPU policy cards above Apply now](docs/design/gui-main-window.png)

The screenshot is captured from the running application offscreen and driven by test fixtures, so it can be regenerated on any machine and cannot go stale.

## Install

```bash
git clone https://github.com/alex-macra/ryzen-legion-powerctl.git
cd ryzen-legion-powerctl
./install.sh --install-ryzenadj --no-enable
```

On Arch and CachyOS this builds a pacman package, so every file is package-owned. `--no-enable` leaves boot persistence off until you have tested a profile. See [docs/INSTALL.md](docs/INSTALL.md) for the manual path, other distributions, updating and uninstalling.

## Use

```bash
legion-powerctl doctor                              # compatibility checks, read-only GPU facts
sudo legion-powerctl apply balanced-plus --dry-run  # preview, write nothing
sudo legion-powerctl apply balanced-plus            # apply once
sudo legion-powerctl enable                         # and at every boot
legion-powerctl status                              # what is running now
legion-powerctl-gui                                 # optional Qt control panel

sudo legion-powerctl baseline --capture             # record the firmware's own limits
legion-powerbench doctor                            # what telemetry this machine offers
```

`status` also reads the limits back and says when firmware has reverted them since the apply (run it with `sudo`; reading the SMU needs root). `status --json` is schema-versioned machine-readable state and `status --waybar` emits what a Waybar custom module expects.

## What it controls

- The STAPM sustained package-power limit, the slow and fast PPT limits, and the Tctl temperature ceiling
- Optionally the `powerprofilesctl` policy, the CPUFreq range, CPU boost, the AMD P-State EPP preference, and the AMD X3D cache or frequency preference
- Optionally an NVIDIA GPU power limit and graphics clock cap, set only through `nvidia-smi` and only within the range the driver reports
- Optionally the battery conservation mode, `sudo legion-powerctl battery conservation on|off|unset`, written only through the battery driver's own attribute and held at boot
- Boot persistence, as a single systemd one-shot with no daemon and no timer, and, only after
  `sudo legion-powerctl enable --reapply-on resume,ac`, one reapply of the boot profile after
  each resume and each AC adapter change

It does not undervolt, overclock, set a GPU limit outside the range the NVIDIA driver reports, apply GPU voltage or clock offsets, change NVIDIA persistence mode, write the Lenovo cTGP or PPAB firmware attributes, flash a VBIOS, write Lenovo EC fan tables, change rapid charge or set custom charge thresholds, or poll in the background.

## Profiles

Profiles are plain `KEY=VALUE` files in `/etc/legion-powerctl/profiles.d/`, parsed as data and never sourced. Four ship as starting examples, not as recommendations. They vary by how loud you want the machine:

| Profile | STAPM / Slow / Fast | Ceiling | Intent |
|---|---:|---:|---|
| `balanced` | 60 / 65 / 70 W | 72 °C | Silent daily driver: boost off, quiet fan curve, full base-clock throughput |
| `balanced-plus` | 70 / 75 / 85 W | 72 °C | Gaming and work: boost on with headroom, held under a firm heat cap |
| `quiet` | 45 / 50 / 60 W | 78 °C | Cooler and quieter for light work |
| `performance-capped` | 65 / 70 / 75 W | 85 °C | Sustained performance under a firm cap |

Validation accepts 5-200 W and 50-100 °C and requires `STAPM_W <= SLOW_W <= FAST_W`. Those are sanity bounds, not a safe range: 200 W is far outside any Legion's power delivery. Stay at or below your machine's stock envelope unless you know exactly why you are not. [docs/PROFILES.md](docs/PROFILES.md) documents every field.

Two optional keys, `GPU_POWER_LIMIT` and `GPU_CLOCK_MAX`, cap the NVIDIA GPU; the shipped profiles leave them empty, which leaves the GPU untouched. See [NVIDIA GPU limits](docs/PROFILES.md#nvidia-gpu-limits).

`balanced-plus` has a 82 °C ceiling cap in the CLI and GUI, starting at 72 °C. Its 70 W
sustained limit was chosen on a Legion Pro 7 16ARX10; an earlier 87/92/102 W version held
at 80 °C still reached Tjmax, because boost spikes outrun a sustained thermal cap, so the
lower 85 W fast limit now does the work. On another model, compare it with
`legion-powerctl baseline --show` before enabling it at boot. Upgrades can keep the old
installed profile (pacman keeps an edited one, script installs keep any existing one unless
`--force-config`), so bring an older copy up to the shipped values with
`sudo legion-powerctl configure balanced-plus --stapm 70 --slow 75 --fast 85 --temp 72 --apply`.

If games and a VM became slow after older profiles or the optional SMU driver were
installed, open **Checks > Repair balanced-plus** in the GUI, or run
`sudo legion-powerctl repair balanced-plus`. This backs up the existing settings,
restores the shipped 70/75/85 W profile at its 72 °C ceiling, enables boost and restores
stock frequency limits. It can unload an incomplete SMU driver that blocks RyzenAdj
when lockdown is off. See the
[recovery and rollback instructions](docs/TROUBLESHOOTING.md#recover-balanced-plus).

## Measuring

Raising a limit only helps if that limit is the one binding, and most of the time it is not. `legion-powerbench` samples temperature, package power, fan and GPU while it steps one limit at a time, then tells you which constraint was actually in the way:

```bash
legion-powerbench doctor
legion-powerbench run --ladder stapm --from 65 --to 105 --step 10 --workload cpu
legion-powerbench report powerbench-stapm.csv
```

It samples unprivileged, changes limits only through `legion-powerctl`, restores the profile that was active when it started, and never writes GPU state. The report also says whether a ladder was GPU-bound: whether the GPU stayed saturated while the CPU limits rose, and what the raise cost in Tctl. [docs/TUNING.md](docs/TUNING.md) is the protocol: what each signature means, where to stop, and how to report a result.

For gaming alongside a VM, [the balanced-plus comparison](docs/TUNING.md#10-balanced-plus-with-a-game-and-a-vm)
compares the shipped 72 °C ceiling with hotter trials at the same 70/75/85 W
limits. It restores your running profile afterward. `balanced-plus` stays capped at
82 °C; keep any higher-temperature result in a separately named profile.

## Requirements

- An Arch-based distribution with systemd and Bash 5. A Fedora RPM spec is prepared in
  [packaging/rpm](packaging/rpm/legion-powerctl.spec), but it is unpublished and has not been
  installed on Fedora hardware; see [packaging/README.md](packaging/README.md)
- An AMD Ryzen processor supported by RyzenAdj
- `ryzenadj` **0.19.0 or newer** from the AUR, the first release with Fire Range/HX support
- `flock` (util-linux) to prevent overlapping power operations
- Python 3 and `setsid` (util-linux) for the measurement harness
- Optional: `powerprofilesctl`; `pyside6` and `polkit` for the GUI; Python 3 for the GUI launcher

The profiles were developed on one Lenovo Legion Pro 7 with a Ryzen 9 9955HX3D, and those observations were informal rather than benchmarks; [docs/TUNING.md](docs/TUNING.md) and `legion-powerbench` exist so the next set of numbers does not have to be. Automated verification is headless: the GUI has been exercised only offscreen, the polkit prompts have never been displayed, and the built package has not been installed on a real Arch system. Compatibility reports from other AMD Legion models are the most useful contribution right now: file one with the [compatibility report form](https://github.com/alex-macra/ryzen-legion-powerctl/issues/new?template=compatibility-report.yml), and reports whose authors agree are listed in [docs/TESTED-MODELS.md](docs/TESTED-MODELS.md). [docs/FIELD-TEST.md](docs/FIELD-TEST.md) is the hardware checklist that closes those gaps on the development machine, and [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md) is where its results go; it has not been run yet.

## Documentation

| | |
|---|---|
| [Why this exists](docs/WHY.md) | The problem the shipped profiles were built for, and why RyzenAdj rather than the kernel's newer interfaces |
| [Installing](docs/INSTALL.md) | Manual builds, other distributions, boot persistence, updating, uninstalling |
| [Profiles](docs/PROFILES.md) | Every profile field and what it accepts |
| [Tuning](docs/TUNING.md) | How to find which limit is binding, and measure a change instead of guessing at it |
| [Troubleshooting](docs/TROUBLESHOOTING.md) | Keyed by the error you actually see, starting with recovery |
| [Tested models](docs/TESTED-MODELS.md) | Machines it has been reported on, from compatibility reports, plus the development machine |
| [Firmware events](docs/FIRMWARE-EVENTS.md) | The protocol for finding out which events (suspend, AC, Fn+Q) revert the limits, and the table its results go in |
| [Field test](docs/FIELD-TEST.md) | The owner's hardware checklist for what automated tests cannot observe: the package, polkit prompts, the GUI on real desktops, Orca, GPU control and firmware events |
| [Measurements](docs/MEASUREMENTS.md) | What was observed on real hardware, filled in from that checklist |
| [Architecture](docs/ARCHITECTURE.md) | How the CLI, the GUI and the boot service fit together |
| [Interface](docs/UI.md) | Why Qt Widgets, how the window is laid out, and the accessibility account |
| [Comparison](docs/COMPARISON.md) | How this differs from LenovoLegionLinux, CoreCtrl, TLP and others |

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening an issue or pull request, and report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

Copyright 2026 Alex Macra. legion-powerctl is [MIT](LICENSE) licensed. RyzenAdj is a separate project under its own licence.
