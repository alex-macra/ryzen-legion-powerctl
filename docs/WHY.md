# Why this exists

## The problem the shipped profiles were built for

On the development laptop under Linux, Lenovo's Balanced mode was the best gaming
baseline: it avoided the throttling seen in Performance mode and behaved better
thermally. Its stock balance still felt uneven. CPU package power could spike higher
than useful while the GPU felt constrained by the laptop's shared power and cooling
envelope.

The `balanced-plus` example asks `powerprofilesctl` for the balanced policy, then
applies 70/75/85 W CPU package limits and a 72 °C ceiling, with boost enabled on
the stock frequency range. The wattage gives games and work room to run; the 85 W
fast limit keeps short boosts from driving the die to Tjmax, which a thermal ceiling
alone could not do, while the shared cooler keeps headroom for the GPU. An earlier
87/92/102 W version at an 80 °C ceiling felt quick but still reached Tjmax under
sustained load, so the sustained budget came down and the ceiling is now adjustable
in steps up to 82 °C.

The shipped profiles leave the GPU and the X3D preference untouched, so any GPU benefit
is indirect. A profile can cap the GPU through its driver (see below), but nothing
raises it beyond the range the driver reports. The observations above come from one
Lenovo Legion Pro 7 with a Ryzen 9 9955HX3D and are informal, not controlled benchmarks.
Windows may have a similar trade-off, but neither the project nor this profile has been
tested there. Treat `balanced-plus` as a starting point and measure it on your own
hardware; [TUNING.md](TUNING.md) gives the method, and `legion-powerbench` runs it.

## Why RyzenAdj, when the kernel now exposes these knobs

Since kernel 6.17, Lenovo's mainline WMI drivers (`lenovo-wmi-gamezone`,
`lenovo-wmi-other`) expose SPL/SPPT/FPPT and thermal attributes through
`/sys/class/firmware-attributes/`: no out-of-tree module, no `/dev/mem`, and
unaffected by kernel lockdown. That is a better foundation than RyzenAdj.

It is not the backend today because the attributes appear to be gated behind the
firmware's "custom" platform profile, and BIOS coverage on 2026 AMD Legions is
unverified on real hardware. The intent is to prefer firmware-attributes where the
BIOS exposes them and keep RyzenAdj as the fallback. If you have kernel 6.17+ on a
Legion, the output of `ls /sys/class/firmware-attributes/` in an issue would directly
accelerate that work.

AMD's DPTCi driver, proposed on LKML in March 2026, targets the same knobs
generically and may become a second native backend.

## Measuring the GPU, and limiting it only through the driver

Reading the machine and changing it are different acts with different risk, and the
project treats them differently.

`legion-powerbench` reads temperature, package power, fan speed and GPU telemetry and
never writes GPU state. It does so because a CPU number measured without the GPU beside
it cannot be interpreted: the two share one envelope, and a CPU limit that helps a
compile can cost frames in a game.

A profile may also cap the NVIDIA GPU, with `GPU_POWER_LIMIT` and `GPU_CLOCK_MAX`. The
boundary is narrow on purpose:

- Limits go only through the NVIDIA driver's own interface, `nvidia-smi -pl` and
  `nvidia-smi -lgc`, and only within the range the driver reports at apply time. A value
  outside it is refused before anything is written.
- No voltage or clock offsets, no memory clocks, no overclock beyond the driver's range,
  no fan EC writes, no VBIOS changes, no writes to Lenovo's cTGP or PPAB firmware
  attributes (they stay read-only), and no persistence-mode changes.
- The tool restores only a limit its own record says it set, and the driver forgets both
  limits at a reboot or a driver reload anyway. A restore sets the driver's default power
  limit and clears any graphics clock lock, not the exact state before the first set.

GeForce laptop drivers commonly refuse `nvidia-smi -pl` as not supported, including on
recent Legions. When the driver refuses a control, the key is skipped with a warning and
the CPU limits still apply; it is not an error.

`doctor` names the fixes for a stopped `nvidia-powerd` and for a platform profile that
holds the GPU back, but it never enables a unit or writes the platform profile, and it
adds no file: the BIOS version and date it compares ride in `last-apply.env`.

The harness is also a separate binary rather than a `legion-powerctl` subcommand. The
polkit policy pins `exec.path` to the CLI, so a long-running, load-generating subcommand
would widen what a retained `auth_admin_keep` grant can reach. The harness samples
unprivileged and asks the CLI for anything that needs privilege.

## The X3D cache or frequency preference

On dual-CCD X3D CPUs, where one CCD carries the stacked 3D V-Cache and the other a
smaller L3, the kernel's `amd_x3d_vcache` driver exposes `amd_x3d_mode`: a scheduling
preference the driver offers, `cache` to favour the larger-L3 CCD or `frequency` to favour
the higher-frequency one. It is in scope like EPP. It changes no SMU limit, voltage or
clock, it is written only when a profile sets `X3D_MODE`, and what the tool set is
recorded in `/run/legion-powerctl/x3d-mode.env`. A later profile without the key restores
the earlier mode only when the tool set it and it is still in force; a mode something else
changed is left alone. The record is gone after a reboot. Whether the driver itself goes
back to its module default at boot is a check in
[the field test](FIELD-TEST.md#f13-amd-x3d-map-and-preference), not a claim.

The CCD map that `doctor` and `status` print, which CPUs share which L3, is read only,
from the kernel's cache topology in sysfs. It is there so a VM or a game can be pinned by
hand, as [TUNING.md](TUNING.md#11-pinning-a-vm-to-the-frequency-ccd) describes; the tool
itself pins nothing.

## Battery conservation, through the driver only

Conservation mode is the firmware's own battery-care setting: it stops charging short of
full, at a level the firmware picks. It is in scope as a battery-care setting, written
only through the vendor driver's own attribute (the battery's `charge_types`, ideapad's
`conservation_mode`, or LenovoLegionLinux's `battery_conservation`) and only when the owner
asks for it with `BATTERY_CONSERVATION` in `config.conf`. Rapid charge is only ever read:
the tool never writes it, so it refuses to turn conservation on while rapid charge is on
rather than let the driver turn rapid charge off. There are no custom charge thresholds and
no EC writes. Whether the firmware keeps the mode across a reboot on its own is a check in
[the field test](FIELD-TEST.md#f14-battery-charge-mode), not a claim.

## What this will not become

No fan EC writes, no GPU limit beyond the driver's own range or interface, no voltage
or clock offsets, no Lenovo cTGP or PPAB writes, no persistence-mode changes, no VBIOS
changes, no rapid-charge writes or custom charge thresholds, no CPU pinning, cpusets or
CPU isolation, and no resident daemon or periodic enforcement. Those carry different risk and
support characteristics and should not hide behind a generic CPU-limit profile.

A reapply after resume and after an AC adapter change now ships, but only as an explicit
opt-in, `enable --reapply-on resume,ac`: one apply per event, started by systemd and udev,
with no resident process, timer, delay or retry. Boot-time one-shot persistence stays the
default, and nothing enforces the limits periodically.
