# Profile reference

Each profile is a strict `KEY=VALUE` file. Unknown keys are rejected so spelling mistakes do not silently leave a setting unapplied, and a key set twice is rejected with both line numbers rather than letting the last one win.

`config.conf` names the boot profile with `ACTIVE_PROFILE=NAME`. With no `config.conf` at all, boot applies `balanced`. A `config.conf` that exists but sets no `ACTIVE_PROFILE` (for example an empty file) still applies `balanced`, so the machine keeps its limits, but the boot unit then exits with an error saying why and `doctor` flags it, so a damaged file is not mistaken for a choice. A `config.conf` that names a `powerbench-*` scratch profile, which `select`, `configure --select` and `wizard` all refuse, is handled the same way: boot applies `balanced`, exits with an error naming the scratch profile, and `doctor` flags it.

`config.conf` may also name `AC_PROFILE=NAME` and `BATTERY_PROFILE=NAME`, set by hand with `sudoedit /etc/legion-powerctl/config.conf`; an empty value means unset, and a key set twice is refused with its line number, and a key naming an invalid profile name is refused naming the key. When either is set, an apply without a PROFILE - the boot unit, and the resume and AC reapply hooks (`enable --reapply-on resume,ac`), which run that same apply - reads the mains adapter under `/sys/class/power_supply` and applies `AC_PROFILE` on AC power and `BATTERY_PROFILE` on battery, saying which one it took and why. The side whose key is unset applies `ACTIVE_PROFILE`. Only a supply of type `Mains` counts, as systemd decides: any one online is AC, at least one offline with none online is battery. With no such supply, or none that reads `online` as 0 or 1, the source is unknown: the apply warns once, applies `ACTIVE_PROFILE` and exits 0. A key whose profile does not exist, is invalid or is a `powerbench-*` scratch profile makes the apply take `ACTIVE_PROFILE` (with its own fallbacks above), then exit with an error naming the key, and `doctor` fails it whichever source the machine is on. An explicit `apply PROFILE` ignores both keys. `status`, `status --json` (the `boot` object), `doctor` (the `Power-source` row and the `Limits` and `GPU-limits` rows) and `enable` judge the profile the source picks; `select` keeps both keys and says they still apply, and `delete` refuses either profile without `--force`, which clears the key (and only that line when `config.conf` sets no `ACTIVE_PROFILE`). Without `--reapply-on ac`, plugging in or unplugging does not change the profile in force: the other source's profile takes over only at the next boot, resume reapply or `apply`, and until then `doctor` (and the GUI checks badge) fails the `Limits` row as drift.

`config.conf` may also set `BATTERY_CONSERVATION=on` or `off`, which lives only there and never in a profile. Set it with `sudo legion-powerctl battery conservation on|off`, which writes the battery charge mode now and then records the key, or remove it with `sudo legion-powerctl battery conservation unset`; an empty value means unset, any other value or a second line is refused with its line number. Every apply without a PROFILE (the boot unit, the resume and AC reapply hooks, and a plain `apply`) then holds it through the one control the kernel offers: the battery's `charge_types` (`Long_Life` or `Standard`), else ideapad's `conservation_mode`, else LenovoLegionLinux's `battery_conservation` (`1` or `0`), and writes nothing when conservation already reads that value. Rapid charge is only read, never written, so `on` is refused while rapid charge is on, and the boot apply then warns and writes nothing. When rapid charge is not exposed or cannot be read, `on` warns that the driver turns it off if it was on, and goes ahead. A battery problem at apply time is a warning and never changes the apply's result; `apply PROFILE` and `repair` never touch the battery. Without the key nothing is written, and the firmware keeps whatever charge mode it has. `legion-powerctl battery status`, `status` (the `Battery charge:` line), `status --json` (the `battery` object) and `doctor` (the `Charge-mode` row) report it, read only. `select`, `delete --force` and `enable --reapply-on` keep the key.

## Metadata

### `DESCRIPTION`

One line of free text shown by `show`, `status --json`, and the GUI. Set it with `configure NAME --description TEXT` or by editing the field in the GUI. Tabs, newlines and other control characters are rejected; quotes and backslashes round-trip through the file format unchanged.

## RyzenAdj limits

### `STAPM_W`

Sustained package-power limit in watts. This is the long-duration budget.

### `SLOW_W`

Slow or average PPT limit in watts. It should normally be at least as high as `STAPM_W`.

### `FAST_W`

Fast or short-duration PPT limit in watts. It permits brief boost bursts and should normally be the highest of the three power limits.

### `TEMP_C`

Tctl thermal ceiling in Celsius. It is a ceiling, not a target. Raising it only improves performance when temperature is the active limiter; a workload can still be power-limited below this temperature.

## Linux platform policy

### `POWER_PROFILE`

Accepted values:

- `balanced`
- `performance`
- `power-saver`
- `unchanged`

When `powerprofilesctl` is unavailable or rejects a profile, the tool warns and continues with the RyzenAdj limits.

## CPUFreq controls

### `MIN_FREQ_MHZ` and `MAX_FREQ_MHZ`

Accepted values:

- `stock`: restore the hardware-reported boundary
- `unchanged`: do not touch that boundary
- an integer MHz value

Using `stock` does not lock the CPU at that speed. It restores the range available to the governor and hardware-managed P-states.

### `BOOST`

Accepted values:

- `on`
- `off`
- `unchanged`

The kernel exposes one global control, `/sys/devices/system/cpu/cpufreq/boost`, when
the CPU driver supports toggling boost (amd-pstate on kernel 6.11 and newer,
acpi-cpufreq). The tool writes that file and stops, because the kernel applies it to
every policy itself - and because the kernel rejects per-policy boost writes while
global boost is off, so writing the per-policy files after the global one can never
work. Only when the global file is absent does the tool fall back to the legacy
per-policy and per-CPU controls.

When no control exists (amd-pstate-epp before kernel 6.11), or the kernel rejects the
write (for example the SBIOS has Core Performance Boost disabled), BOOST is skipped
with a warning and the rest of the profile still applies. The last-apply record shows
the outcome as `BOOST_APPLIED=yes`, `no`, `skipped` or `unchanged`.

Other services can toggle boost too. On CachyOS, power-profiles-daemon disables boost
on the power-saver profile and re-toggles it when the profile changes, so a profile
combining `POWER_PROFILE=power-saver` with `BOOST=on` will fight it.

### `EPP`

Accepted values:

- `performance`
- `balance_performance`
- `balance_power`
- `power`
- `unchanged`

EPP is a preference hint used by `amd-pstate-epp`; it is not a hard wattage limit. Leave it as `unchanged` unless there is a specific reason to override the value selected by the desktop power-profile service.

## NVIDIA GPU limits

Both keys are optional. Empty or absent means the GPU is left untouched, and every shipped profile leaves both empty. Set them with `configure NAME --gpu-power-limit W --gpu-clock-max MHz`; an empty argument (`--gpu-power-limit ''`) clears a key. The GUI does not edit them yet, and saving a profile from it keeps them.

### `GPU_POWER_LIMIT`

The NVIDIA GPU power limit, in whole watts. The profile accepts 1 to 1000; the real bound is the range the driver reports at apply time (`power.min_limit` to `power.max_limit`). The tool sets it with `nvidia-smi -pl` and reads `power.limit` back.

### `GPU_CLOCK_MAX`

A cap on the NVIDIA graphics clock, in whole MHz. The profile accepts 100 to 10000; at apply time it must lie between the lowest graphics clock the driver supports and `clocks.max.gr`, the design maximum. The tool locks the clock range to `<lowest supported>,<cap>` with `nvidia-smi -lgc`, so the GPU can still idle down. No query field reports a clock lock, so the best outcome is the driver's own confirmation, recorded as `accepted`.

In discrete-GPU (MUX) mode the NVIDIA GPU also draws the desktop, so a low clock cap makes the whole desktop sluggish, not only games.

### How they are applied

- The GPU step runs last, after every CPU limit is in place, under the same power-operation lock, through a root-owned `nvidia-smi` in `/usr/bin` or `/usr/local/bin` only.
- A value outside the driver's range is refused before anything is written. That, a value the driver rejects, or a power limit that does not read back makes the apply `RESULT=partial` and exit 1, with the CPU limits and the other key still applied.
- A control the driver reports as not supported is a warning that skips only that key; GeForce laptop drivers commonly refuse `-pl`. No NVIDIA GPU, no driver, no `nvidia-smi`, no answer within 5 s, or more than one NVIDIA GPU is a warning that skips both keys. If only the supported-clocks query fails or does not answer within 5 s, the warning skips `GPU_CLOCK_MAX` alone, recorded as `unavailable`. The apply still succeeds.
- What the tool set is recorded in `/run/legion-powerctl/gpu-limits.env`. When a later profile has no value for a key, the tool restores only a key that record holds: the power limit goes back to the driver's default, which can differ from the limit in force before the first set, and `nvidia-smi -rgc` removes any graphics clock lock, including one another tool set after this one. A key that cannot be recorded there is never written: apply skips it with a warning naming the record path.
- A `powerbench-*` scratch profile never restores, so a `legion-powerbench` ladder runs with the GPU as the running profile set it.
- Both limits reset when the machine reboots or the nvidia driver reloads. `disable` leaves them set until the next apply or reboot.
- The last-apply record carries `GPU_POWER_APPLIED` and `GPU_CLOCK_APPLIED`: `unchanged`, `yes`, `accepted`, `no`, `refused`, `unsupported`, `unavailable`, `restored` or `restore_failed`. `status` shows what is set and `doctor` checks it on its `GPU-limits` line; neither changes the GPU.

An example only, not a recommendation; uncomment and adjust after checking the range `legion-powerctl doctor` reports on its `GPU-power-limit` and `GPU-clocks` lines:

```ini
# GPU_POWER_LIMIT=120
# GPU_CLOCK_MAX=1800
```

## AMD X3D preference

### `X3D_MODE`

Optional. `cache` asks the kernel's `amd_x3d_vcache` driver to prefer the CCD with the larger (3D V-Cache) L3 when it schedules, and `frequency` the CCD with the smaller L3 and the higher clocks. Empty or absent leaves the preference untouched, and every shipped profile leaves it empty. Set it with `configure NAME --x3d-mode cache`; `--x3d-mode ''` clears it. The GUI does not edit it yet, and saving a profile from it keeps it.

The control is the `amd_x3d_mode` attribute of the `AMDI0101` device under `/sys/bus/platform/drivers/amd_x3d_vcache/`. It exists only on dual-CCD X3D CPUs, with kernel 6.13 or newer and firmware that exposes that device. `legion-powerctl doctor` shows on its `CCD-map` line which CPUs share which L3, and on its `X3D-mode` line whether the control is there and what it reads.

- The step runs right after EPP, under the same power-operation lock. When the driver already reads the value, nothing is written: `AMD X3D mode: cache (already set)`.
- What the tool sets, and the mode the driver read before, is recorded in `/run/legion-powerctl/x3d-mode.env` before the write. A mode that cannot be recorded there is never written: apply skips it with a warning naming the record path.
- When a later profile has no value, the tool writes the recorded earlier mode back, but only while the driver still reads what the tool set (`restored`). A mode changed outside the tool since then is left as it is, and the record is dropped (`released`).
- A `powerbench-*` scratch profile never restores, so a `legion-powerbench` ladder runs with the preference the running profile set.
- `disable` leaves the mode set until the next apply or a reboot.
- A missing or unusable control, a mode that cannot be recorded, or a write the driver does not take is a warning that skips the key. The key never fails an apply or changes its exit status.
- The last-apply record carries `X3D_MODE_APPLIED`: `unchanged`, `yes`, `no`, `unsupported`, `unavailable`, `restored`, `restore_failed` or `released`. `status` shows the map and the mode, and `doctor` checks the mode against the active profile; neither writes it.

An example only, not a recommendation; uncomment it only after `legion-powerctl doctor` shows a `cache CCD` on its `CCD-map` line and a mode on its `X3D-mode` line:

```ini
# X3D_MODE=cache
```

## Creating a profile

Profiles are created with `configure` or the wizard - see the README quickstart.

## The shipped profiles

Four ship, varying by how loud you are willing for the machine to be:

| Profile | STAPM / Slow / Fast | Ceiling |
|---|---:|---:|
| `quiet` | 45 / 50 / 60 W | 78 °C |
| `balanced` | 60 / 65 / 70 W | 72 °C |
| `balanced-plus` | 70 / 75 / 85 W | 72 °C |
| `performance-capped` | 65 / 70 / 75 W | 85 °C |

`balanced-plus` sits between `balanced` and Lenovo's stock Performance mode: 70 W
sustained with boost on, under a 72 °C ceiling you can raise in steps to 82 °C. An
earlier 87/92/102 W version at an 80 °C Tctl cap still reached Tjmax, because boost
drives sub-second power spikes that a sustained thermal cap cannot catch; the lower
85 W fast limit is what keeps those spikes off the ceiling. 70 W sits within AMD's
55-75 W configurable TDP for the 9955HX3D. The values come from hands-on gaming and
work on one Legion Pro 7 16ARX10, not from a benchmark. On another model, compare them
with `legion-powerctl baseline --show` before enabling them at boot.

`balanced-plus` is capped at 82 °C by both the CLI and GUI, even if an older installed
file contains a higher value. Upgrades can keep the old installed profile (pacman keeps an
edited one, script installs keep any existing one unless `--force-config`), so bring an
older copy up to the shipped values with
`sudo legion-powerctl configure balanced-plus --stapm 70 --slow 75 --fast 85 --temp 72 --apply`;
other profile names retain the general 50-100 °C validation range.

`repair balanced-plus` is an explicit recovery action that saves a backup and
replaces the installed profile with the shipped 70/75/85 W at 72 °C, balanced platform
policy, stock frequency bounds, boost on and `balance_performance` EPP. Repair applies
immediately and preserves the selected boot-profile name.

## Tuning method

Do not raise a limit until you have shown that limit is the one binding. Most of the time
it is not, and raising it buys heat and noise for nothing.

[TUNING.md](TUNING.md) is the method: how to tell a power-limited machine from a
thermally limited one, what to sample and from where, the step-ladder protocol, the stop
rules, and how to record a result so it can be compared with someone else's.

Two things worth knowing before you start:

- A higher temperature alone is not proof of better utilization. It is proof of more
  heat. The gain has to show up in throughput or frametime, separately.
- Record the firmware's own limits first with `sudo legion-powerctl baseline --capture`.
  Without them, "65 W" has no denominator, and there is no way back short of a reboot.
