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

The shipped profiles leave the GPU untouched, so any GPU benefit is indirect. A profile
can cap the GPU through its driver (see below), but nothing raises it beyond the range the
driver reports. The observations above come from one Lenovo Legion Pro 7 with a Ryzen 9 9955HX3D and are
informal, not controlled benchmarks. Windows may have a similar trade-off, but
neither the project nor this profile has been tested there. Treat `balanced-plus` as
a starting point and measure it on your own hardware; [TUNING.md](TUNING.md) gives the
method, and `legion-powerbench` runs it.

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

## What this will not become

No fan EC writes, no GPU limit beyond the driver's own range or interface, no voltage
or clock offsets, no Lenovo cTGP or PPAB writes, no persistence-mode changes, no VBIOS
changes, and no resident daemon or periodic enforcement. Those carry different risk and
support characteristics and should not hide behind a generic CPU-limit profile.

A reapply after resume and after an AC adapter change now ships, but only as an explicit
opt-in, `enable --reapply-on resume,ac`: one apply per event, started by systemd and udev,
with no resident process, timer, delay or retry. Boot-time one-shot persistence stays the
default, and nothing enforces the limits periodically.
