# Tuning by measurement

The shipped profiles were set by feel. [WHY.md](WHY.md) and the README say so plainly:
the numbers came from one machine, judged by how gaming felt, with no instrumentation.
That was honest but it is not a method, and it cannot answer the question most people
actually have - *how much is my chassis leaving on the table?*

This document is the method. It exists so that a profile change can be defended with a
number instead of an impression.

The short version: **do not raise a limit until you have shown that limit is the one
binding.** Most of the time it is not, and raising it buys heat and noise for nothing.

## 1. Before you touch anything

### Capture stock

Applying a profile overwrites the firmware's own SMU limits and there is no way back
short of a reboot. Record what the machine shipped with, once, before the first apply:

```
sudo legion-powerctl baseline --capture
legion-powerctl baseline --show
```

The capture is written to `/var/lib/legion-powerctl/stock-limits.env` only when
`ryzenadj -i` returns a number for all four limits, and it is never overwritten once it
holds them. A partial or `nan` reading stores nothing and says which limit was missing;
a file without all four numeric limits is not a baseline, and the next capture replaces
it. It is your denominator: "65 W" means nothing until you know whether the firmware was
asking for 55 W or 120 W.

Every apply and repair writes `/run/legion-powerctl/smu-written`, holding the kernel's
boot ID, before its first power write. A capture is refused while that marker names the
current boot, even if the apply was killed before it could leave a record, so the
profile's own limits can never be stored as stock. If the boot service has already run,
disable it, reboot, and capture before anything applies:

```
sudo legion-powerctl disable
# reboot
sudo legion-powerctl baseline --capture
```

### Know the recovery path

Every step below can be undone. If the machine becomes unstable, add
`systemd.mask=legion-powerctl.service` to the kernel command line at the boot loader.
[TROUBLESHOOTING.md](TROUBLESHOOTING.md) has the full procedure. Read it before you
start, not after.

## 2. What is actually limiting you

This is the whole document in one table. Take a steady-state sample - eight to ten
minutes into a sustained load, not thirty seconds - and match the signature:

| Signature at steady state | Binding limiter | What to do |
|---|---|---|
| Package power sits at `STAPM_W`, Tctl more than 5 C below `TEMP_C`, fan below maximum | Your own power cap | Raise `STAPM_W` and `SLOW_W`. **This is the headroom case.** |
| Tctl sits at `TEMP_C`, package power below `STAPM_W` | Thermal ceiling | Raise `TEMP_C`, or improve cooling. Raising power does nothing at all. |
| Neither pinned, effective clock below the hardware maximum | Inconclusive | Check CPU scheduling, VM allocation, memory pressure, workload demand, boost and firmware before raising limits |
| Effective clock pinned at `scaling_max_freq` | CPUFreq policy or boost | `MAX_FREQ_MHZ`, `BOOST` |
| Comfortable at 2 minutes, at the ceiling by 8 | Heat soak | Separate burst from sustained: keep `FAST_W` high, lower `STAPM_W`. |

Two corollaries that catch nearly everyone:

- **A higher temperature is not evidence of a gain.** It is evidence of more heat. The
  gain has to show up in throughput or frametime, separately.
- **If temperature stays flat while you raise the power limit, the limit was never
  binding.** Nothing changed because nothing was being held back. Put it back.

## 3. Reading the machine

None of these sources is universally available, so the harness probes in order and tells
you which one it got. `legion-powerbench doctor` prints the whole ladder.

| Signal | Source | Caveat |
|---|---|---|
| Tctl | `/sys/class/hwmon/hwmon*/` where `name` is `k10temp`, then `temp1_input` | This is the sensor the SMU caps against, and the one `TEMP_C` sets |
| Tccd | the same hwmon, every `temp*_input` whose `temp*_label` starts with `Tccd`; the hottest is recorded | Runs hotter than Tctl by design. A 95 C Tccd under an 82 C Tctl cap is not a failed cap - see [TROUBLESHOOTING.md](TROUBLESHOOTING.md) |
| Package power | `sudo -n turbostat --quiet --Summary --show PkgWatt,Bzy_MHz,Busy%` | The most trustworthy source on Zen. Needs root, a cached `sudo` credential and the `msr` module |
| Package power, fallback | `ryzenadj -i`, the `STAPM VALUE` row, from root-owned `/usr/local/bin/ryzenadj` or `/usr/bin/ryzenadj` only | On Fire Range the metrics table is often unavailable without `ryzen_smu`, and the row has an empty parameter column, so it must be matched by name |
| System draw, diagnostic only | `/sys/class/power_supply/BAT*/power_now` | Whole-system, not package. Never stored in `pkg_w` or used for CPU limiter or efficiency conclusions |
| Effective clock | `turbostat` `Bzy_MHz` | `scaling_cur_freq` under `amd-pstate` is a *request*, not what the core ran at. Do not tune against it |
| Fan | the first `/sys/class/hwmon/hwmon*/fan[0-9]_input` | Absent unless a Legion platform driver is loaded. Treat as optional |
| GPU | `nvidia-smi --query-gpu=power.draw,enforced.power.limit,temperature.gpu,utilization.gpu,clocks.gr`, first GPU only, one call per sample | Read only. legion-powerbench never writes GPU state. A reading outside 0-400 W, 0-150 C, 0-100% or 0-5000 MHz, or one the driver reports as `[N/A]` or `[Not Supported]`, is left blank, never stored as 0: laptop drivers have reported 749.67 W. `--no-gpu` skips it |

## 4. The harness

`tools/legion-powerbench` runs the protocol. It samples unprivileged, runs
`sudo legion-powerctl configure ... --apply` for each step, and writes CSV. It runs only
the root-owned `/usr/local/bin/legion-powerctl` or `/usr/bin/legion-powerctl`, the same
binary for its unprivileged status reads and its `sudo` writes, and refuses to start
while any `LEGION_POWERCTL_*` variable the CLI reads is exported, because `sudo` would
drop it for the writes but not for the reads. `LEGION_POWERCTL_GUI_*` variables, such as
`LEGION_POWERCTL_GUI_SCHEME`, are for the GUI and are allowed. Python 3 validates the
CLI status JSON, and `setsid` from util-linux isolates workloads for cleanup. Both
are available with the Arch package and its base-system dependencies.

```
sudo -v
legion-powerbench doctor
legion-powerbench sample --duration 60 --out idle.csv
legion-powerbench run --ladder stapm --from 65 --to 105 --step 10 \
                      --workload cpu --soak 600 --cool 300 --out ladder.csv
legion-powerbench report ladder.csv
```

`report` averages only the final 120 seconds of each completed load, so `run`
requires `--soak` of at least 120 and an `--interval` of 1 to 30 seconds, and
`--to` must be `--from` plus a whole number of `--step`s. Interrupted
steps, runs shorter than two minutes, and missing or malformed package-power or
temperature readings produce an inconclusive verdict. The final window must have
increasing timestamps and no sampling gaps longer than 30 seconds; a few readings
near the end cannot establish sustained behaviour. Elapsed seconds include actual
sampling time, and a failed telemetry read still waits out its sampling interval.
The CSV gained a last column, `gpu_clock_mhz`, after `throughput`; `report` reads files
with or without it, so a CSV from 0.3.0 still reports. `turbostat` is read from stderr in command mode, including its
elapsed-time preamble; a missing `PkgWatt` column cannot turn a clock into watts.

Authenticate with `sudo -v` before probing telemetry. Do not grant blanket
passwordless access to turbostat: it can execute commands as root. A run calls
`sudo -v` before each step, and while each step runs it refreshes the credential
with `sudo -n -v` at every sample, so the restore at the end does not stop for a
password. Without turbostat it warns at the start, because then nothing else uses
`sudo` during a step. If credentials expire anyway, authenticate when the restore
command prompts. A failed
restore exits nonzero and prints the profile to reapply.

Before applying any step, the harness checks the last successfully applied profile,
including its three power limits and optional policy settings, against the profile
on disk. A missing, partially applied, or edited restoration profile blocks the run;
apply the intended profile once first. The selected boot profile is not a substitute
for the running profile. A temperature ladder preserves all three running wattages;
`--temp` is valid only for a power ladder. Scratch profiles leave platform policy,
boost, frequency range and EPP unchanged.

Each run uses a separate scratch profile and removes it on exit. Normal completion,
interruption (SIGINT, SIGTERM or SIGHUP, including a closed terminal or a `tee` that
died first) and failures stop the workload process groups and restore the previously
applied profile once. If the restore fails or that profile was edited during the run,
the command fails and prints the profile to reapply. A scratch profile is applied only by
`legion-powerbench`, through `configure --apply`; `apply`, `select` and `wizard` refuse it. Existing output files are rejected, so use a fresh filename for
each comparison.

Load generation is pluggable. The built-in `cpu` preset probes for `stress-ng`, then
`openssl speed`, then falls back to a portable busy loop; `crossload` adds `vkmark` or
`glmark2`. A crossload preset without either GPU workload is rejected. None is a
mandatory dependency; `doctor` names what is missing. `--workload-cmd` takes a command
you choose, run as your user. It must remain active for the measurement window; an
early exit, including success, makes that step incomplete. Remaining workload
processes are stopped at the end of the window, and every load runs under
`timeout`, so even a harness killed with SIGKILL leaves no load running more than 70
seconds past its soak. A load that ends early names itself, CPU or GPU, and prints
the end of its own log. Use `--workload none` when a game
and VM are already running outside the harness; those processes are never stopped.

Only the built-in stress-ng CPU metrics have a throughput parser: it reads real-time
bogo operations per second from the structured metrics table, over the full load.
OpenSSL, busy loops and custom command logs leave throughput blank. Record game FPS,
frame pacing and VM throughput separately; arbitrary numbers in a log are not a
benchmark result. The harness reports stop-rule evidence; it does not automatically
approve the next rung or enforce your machine's stock envelope.

`--dry-run` validates the restoration state and prints the plan without applying,
loading, probing privileged telemetry, creating a scratch profile, or writing CSV.

## 5. The step ladder

Change one dimension at a time, against a fixed workload, with `TEMP_C` held constant.

1. Idle baseline, 60 s. Record it. A machine that starts at 60 C is not the same
   experiment as one that starts at 45 C.
2. Load, 10 minutes. The first two minutes are boost behaviour, not steady state; the
   number you want is the mean over the last two minutes.
3. Cooldown, 5 minutes, back to within a few degrees of the idle baseline.
4. Step, and repeat.

A reasonable CPU-only ladder: `STAPM_W` 65, 75, 85, 95, 105, with `SLOW_W` at
`STAPM_W + 5` and `FAST_W` at `SLOW_W + 10`, `TEMP_C` fixed at 85. That is
`--ladder stapm`.

Choose the first dimension from the current measurements. At the 72 C balanced-plus
ceiling, test temperature first if Tctl is pinned. A temperature ladder answers how
much more the machine will draw for each degree you give it, at the same power limits.
Raising the ceiling on a machine that was never thermally limited changes only the
worst case.

Record per step: throughput, steady-state Tctl, mean package power, fan RPM, and
**throughput per watt**. That last column is the one that decides where to stop; the
others only explain it.

## 6. Stop rules

Stop climbing when any of these is true:

- Tctl reaches `TEMP_C`. You are now thermally limited and further power does nothing.
- A 10 W step buys less than about 2% throughput. You are paying heat and noise for
  noise.
- `legion-powerctl apply` reports drift, or `doctor` reports the limits did not take.
- Anything at all is unstable. Instability under a *raised* limit means back it off
  toward stock. Instability under a *lowered* one usually means the opposite - a starved
  package stutters. [TROUBLESHOOTING.md](TROUBLESHOOTING.md) covers both directions.

Nothing here overrides the README's warning: the tool's validation bounds are sanity
bounds, not a safe range. 200 W is far outside any Legion's power delivery.

## 7. Workload classes and the shared envelope

A CPU-only ladder will overstate what you can use while gaming, because the CPU and the
GPU share one cooling system and one power budget.

Concretely, on a Legion Pro 7 16ARX10: AMD rates the Ryzen 9 9955HX3D at 55 W default
TDP with a 55 to 75 W configurable range, Lenovo rates ColdFront Vapor on this chassis at
roughly 250 W sustained crossload, and the RTX 5080 laptop GPU is a 175 W part including
Dynamic Boost. Subtract, and the CPU's share of a fully loaded game is somewhere near 75
W. `balanced-plus` allows 70 W sustained, so in a GPU-heavy game its 72 C ceiling, not
its wattage, is what is expected to hold the CPU back.

Those are vendor figures for one configuration, not measurements of your machine. Use
them to predict, then measure.

The consequence is the useful part: **raising CPU power in a GPU-bound game can cost you
frames**, because the budget it takes comes out of the GPU's. But the same raise under a
compile or a render, with the GPU idle, has the whole cooler to itself and no competitor
for the budget.

The shipped profiles do not split by workload. `balanced-plus` is the compromise: 70 W of
sustained headroom for CPU work, and a 72 C ceiling that contains CPU heat when the GPU
needs the cooler. If a measurement shows one workload losing to it, save a tuned copy
under its own name rather than editing the shipped profile.

### GPU verdict

When the file has GPU telemetry, `report` adds a GPU table for the same final 120 seconds
(mean GPU watts, enforced limit, utilization, temperature and graphics clock per step),
and it always ends with one `GPU VERDICT` line computed from the file alone. A step counts only when it passes the same coverage rule as
the CPU verdict (a summary at least 120 seconds in, continuous samples, no row with the
wrong number of fields) and every sample in its window has GPU power, the enforced limit,
utilization within bounds and a numeric Tctl; missing package power does not disqualify it. A step
is *saturated* when the GPU averaged at least `LEGION_POWERBENCH_GPU_BUSY_PCT` percent busy
(default 95), or drew within `LEGION_POWERBENCH_POWER_PIN_TOL_W` watts (default 3) of its
enforced limit. The first and last usable steps are then compared:

- No GPU readings at all says so. Fewer than two usable steps, or an enforced GPU limit
  that differs by more than the tolerance across them (Dynamic Boost can move it), is
  `inconclusive`.
- Any usable step that was not saturated is `not GPU-bound`, and names it.
- With throughput in both steps, a change below `LEGION_POWERBENCH_GAIN_MIN_PCT` percent
  (default 2) is `GPU-bound`; a larger gain means the CPU raise paid off, so it is
  `not GPU-bound` although the GPU stayed saturated.
- Without throughput it is `GPU-bound by telemetry`. Only the built-in stress-ng preset
  records throughput, so a game run always lands here: the GPU stayed saturated, but the
  frame-rate effect of the CPU raise is unmeasured. Record FPS as section 10 describes.

A GPU-bound or not-GPU-bound verdict after a saturated ladder names the CPU limits it
compared and what the raise cost in Tctl. The busy figure in a headroom line is rounded
down. The GPU verdict never changes the exit status.

## 8. GPU: what exists, and what this tool does

GPU limits are profile keys of `legion-powerctl` (see
[PROFILES.md](PROFILES.md#nvidia-gpu-limits)); `legion-powerbench` only reads the GPU
during measurement and leaves the running profile's GPU limits in place. A
ladder runs every scratch step with the GPU exactly as the running profile left it, so
the GPU is a constant condition across the steps. The boundary for writing is in
[WHY.md](WHY.md).

A profile can carry two optional GPU keys, both empty in every shipped profile; see
[PROFILES.md](PROFILES.md#nvidia-gpu-limits):

- **`GPU_POWER_LIMIT`** (whole watts) is set with `nvidia-smi -pl` after checking it
  against `power.min_limit` and `power.max_limit`, and read back from `power.limit`. On
  most laptop GPUs the settable range is narrow or the control is locked by the vendor
  BIOS; GeForce laptop drivers commonly answer that changing it is not supported, and
  the key is then skipped with a warning.
- **`GPU_CLOCK_MAX`** (whole MHz) caps the graphics clock with
  `nvidia-smi -lgc <lowest supported clock>,<cap>`, so the GPU can still idle down. It
  must lie between the lowest supported graphics clock and `clocks.max.gr`. The driver
  confirms the lock, but no query field reports it afterwards.

Both reset at a reboot or a driver reload, and a later profile without the key restores
the driver default or removes any clock lock, but only for a key this tool set. When
comparing runs, record whether either key was set; a capped GPU changes how the shared envelope
is split.

The other controls on this class of machine stay outside the tool:

- **`lenovo-wmi-gamezone`**, mainline since kernel 6.17, exposes SPL/SPPT/FPPT and GPU
  cTGP/PPAB through `/sys/class/firmware-attributes/`. `legion-powerctl doctor` lists the
  GPU attribute names and never writes them. This is the only path to the
  firmware's own limits, including the ones that sit *below* whatever you set with
  RyzenAdj and would show up as the third row of the section 2 table. It appears to be
  gated behind the firmware's "custom" platform profile, and BIOS coverage on 2026 AMD
  Legions is unverified.
- **NVIDIA Dynamic Boost** shifts budget between CPU and GPU automatically. It is the
  mechanism behind the crossload arithmetic above, and it means your CPU and GPU numbers
  are never independent.

If you have kernel 6.17 or newer on a Legion, the output of
`ls /sys/class/firmware-attributes/` in an issue is directly useful.

## 9. Recording a result

Report a ladder like this, so it can be compared against someone else's:

```
Machine:        Lenovo Legion Pro 7 16ARX10 (83RU), Ryzen 9 9955HX3D, RTX 5080
Kernel:         6.17.4-cachyos
ryzenadj:       0.19.0, ryzen_smu loaded
Stock limits:   <from `legion-powerctl baseline --show`>
Workload:       stress-ng --cpu 32 --cpu-method matrixprod
Ambient:        22 C, laptop on a hard surface, AC connected

| STAPM/SLOW/FAST | TEMP_C | Throughput | Tctl (8-10 min) | Pkg W | Fan RPM | Per watt |
|-----------------|--------|------------|-----------------|-------|---------|----------|
| 65/70/80        | 85     |            |                 |       |         |          |
| 75/80/90        | 85     |            |                 |       |         |          |
| 85/90/100       | 85     |            |                 |       |         |          |

Verdict: <which row of section 2 matched, and at which step it stopped improving>
GPU verdict: <the GPU VERDICT line, and the FPS or score per step for a game>
```

The `Verdict` line is the point of the exercise. A ladder without it is a table of
numbers; with it, it is a reason to change a profile.

## 10. Balanced-plus with a game and a VM

The experiment sweeps the shipped **balanced-plus** (70/75/85 W) to higher ceilings,
80 C then 85 C, with boost on, stock frequency range, balanced platform policy and
`balance_performance` EPP. It is unmeasured and is applied only through a temporary
scratch profile. `balanced-plus` is capped at 82 C even if this comparison
demonstrates a gain. The 90 C ceiling here
is a bound for temporary experiments on the Ryzen 9 9955HX3D,
not a new global validation limit or a claim that every Legion should use it.
AMD lists a 100 C processor maximum in the
[Ryzen 9 9955HX3D specifications](https://www.amd.com/en/products/processors/laptop/ryzen/9000-series/amd-ryzen-9-9955hx3d.html);
keep this tuning session at or below 90 C.

Use AC power, the same firmware mode, game settings and repeatable scene, and the
same VM task and CPU/RAM allocation throughout. Record the installed version, actual
profile, boost control, frequency range, CPU/GPU watts and temperatures. Check host
memory and CPU contention with the game and VM running:

```bash
legion-powerctl status
legion-powerctl doctor
free -h
vmstat 1 10
cat /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io
sudo -v
legion-powerbench doctor
```

`doctor` runs once and exits; it is not a background service. If boost is off, the
frequency range is restricted, or the host is swapping heavily, resolve that before
attributing lag to the thermal ceiling. Verify stock limits from a clean capture in
the same firmware mode before increasing watts. TDP specifications and a capture
taken after another tuning tool ran are not stock-limit measurements.

With balanced-plus actually applied and matching its saved profile, run one trial at
a time. Keep the real game and VM active during the load window. These commands
change only temperature temporarily and restore the previous profile on exit:

```bash
legion-powerbench run --ladder temp --from 80 --to 80 --workload none \
  --soak 600 --cool 0 --interval 5 --out balanced-plus-80-run1.csv
legion-powerbench report balanced-plus-80-run1.csv

# Pause the game/VM load and cool for at least five minutes before the next run.
legion-powerbench run --ladder temp --from 85 --to 85 --workload none \
  --soak 600 --cool 0 --interval 5 --out balanced-plus-85-run1.csv
legion-powerbench report balanced-plus-85-run1.csv
```

Repeat each condition three times with fresh `run2` and `run3` filenames, alternating
conditions. Compare the final two minutes at steady state and cool back near the
original idle temperature between runs. Record average FPS, 1% lows, and VM task
throughput alongside each CSV. For a timed fixed VM task, use the reciprocal of its
completion time as throughput. A stress-ng or synthetic crossload result does not
substitute for this game-plus-VM comparison.

Only if the 85 C trial is thermally limited, repeat it at 90 C (`--from 90 --to 90`).
If it is power limited instead, test one 10 W step, 80/85/95 W, at the chosen fixed
temperature, and only if each limit is within the verified stock envelope:

```bash
legion-powerbench run --ladder stapm --from 80 --to 80 --temp 85 \
  --workload none --soak 600 --cool 0 --interval 5 --out balanced-plus-80w-run1.csv
```

Use `--temp 90` only if that thermal trial was accepted. Do not run a blind multi-step power ladder while
gaming. Stop on instability, rejected settings, excessive heat, or worse frame pacing.

Use the median of three runs. Accept a candidate only if game 1% lows or VM throughput
improves by at least 5%, while the other metric and average FPS each regress by no
more than 3%. Prefer the lower-power/cooler candidate when gains are within normal
run-to-run variation. If neither improves, leave balanced-plus unchanged and
investigate contention. Attach the CSVs and these results to the tuning PR:

| Condition | Run | Average FPS | 1% low FPS | VM throughput | Tctl / CPU W / GPU W |
|---|---|---|---|---|---|
| 70/75/85 W, 80 C | 1-3 | | | | |
| 70/75/85 W, 85 C | 1-3 | | | | |

### Keep balanced-plus within its cap

Package upgrades preserve edited installed profiles. If your installed
`balanced-plus` was previously raised, correct its saved ceiling and apply it:

```bash
sudo legion-powerctl configure balanced-plus --temp 72 --apply
legion-powerctl status
```

If an 85 C or 90 C candidate passes the comparison, save it under a separate name.
This leaves the `balanced-plus` boot profile capped at 82 C. For an accepted 85 C,
70/75/85 W result:

```bash
sudo legion-powerctl configure gaming-vm --stapm 70 --slow 75 --fast 85 \
  --temp 85 --power-profile balanced --min-mhz stock --max-mhz stock \
  --boost on --epp balance_performance --apply
legion-powerctl status
```

Substitute different watts or 90 C only after that exact candidate passes. To
return to the shipped profile immediately:

```bash
sudo legion-powerctl apply balanced-plus
```

## 11. Pinning a VM to the frequency CCD

This idea comes from unverified owner research (item 3 of the owner's research notes):
on a dual-CCD X3D CPU, keep a VM on the CCD with the smaller L3 and the higher clocks,
and leave the 3D V-Cache CCD to the game. Nothing here has been measured, and the tool
pins nothing; it only reports the CPU lists.

Read the lists from the `CCD-map` line of `doctor`, or from `x3d.frequency_cpus` and
`x3d.cache_cpus` in `status --json`:

```bash
legion-powerctl doctor
legion-powerctl status --json | python3 -c 'import json, sys; x = json.load(sys.stdin)["x3d"]; print(x["layout"], x["cache_cpus"], x["frequency_cpus"])'
```

They are kernel CPU lists that libvirt and `taskset` take as they are. On a Ryzen 9
9955HX3D the frequency list is expected to be `8-15,24-31`; that is an example to check
against your own `CCD-map` line, not a value to copy. Only a `split` layout names a
frequency CCD; with `uniform` or `mixed` there is nothing to pin to.

For a libvirt VM, run `virsh edit <domain>` and pin the vCPUs and the emulator threads to
the frequency list, where `LIST` is that list and `N` the vCPU count:

```xml
<vcpu placement="static" cpuset="LIST">N</vcpu>
<cputune>
  <emulatorpin cpuset="LIST"/>
</cputune>
```

For a bare QEMU, start it as `taskset -c LIST qemu-system-x86_64 <arguments>`. Either way,
check the running QEMU process:

```bash
taskset -cp <pid>
```

It should print the frequency list. Leave the cache CCD to the game; optionally apply a
profile that sets `X3D_MODE=cache`, so the scheduler also prefers that CCD for the work
you did not pin ([PROFILES.md](PROFILES.md#amd-x3d-preference)).

Whether this helps is unmeasured. Compare it with the method of
[section 10](#10-balanced-plus-with-a-game-and-a-vm): the same game scene and VM task at
one profile, pinned against unpinned, three runs per condition, the median and the same
acceptance rule. Write the section 9 `Verdict:` line before keeping it.
