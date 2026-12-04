# Troubleshooting

## Recovery: the machine is unstable after applying a profile

Read this first. The boot service reapplies the selected profile at **every**
boot, so a profile that destabilizes the machine does not go away by rebooting.

RyzenAdj settings themselves are volatile - they are gone after a power cycle -
so the fix is to stop the service from reapplying them.

**If the system still boots and is usable:**

```bash
sudo systemctl disable --now legion-powerctl.service
```

Limits stay as they are until you reboot; reboot to return to firmware defaults.

**If the system is too unstable to reach a terminal**, stop the service before
it runs. At the boot loader, use its edit-entry command to change the kernel
command line for one boot and append:

```text
systemd.mask=legion-powerctl.service
```

The key and menu differ between systemd-boot, GRUB, Limine, and rEFInd. Use the
on-screen help or your boot loader's documentation, then boot and disable the
service permanently with the command above.

These also stop the opt-in reapply after resume and AC changes: an event applies nothing
while `legion-powerctl.service` is disabled or masked. `sudo legion-powerctl disable`
does the same and also clears `REAPPLY_ON`.

**Then pick something safer.** Select a lower profile before re-enabling:

```bash
sudo legion-powerctl select quiet --apply
sudo legion-powerctl enable
```

If you are not sure which value caused it, `sudo legion-powerctl apply quiet
--dry-run` prints exactly what would be written without writing anything.

Instability under a *lower* power limit usually means the limit is too low for
the workload rather than too high - a starved package can stutter. Raise STAPM
first. Instability under a raised limit points the other way: back it off toward
the machine's stock envelope.

## `no compatible ryzen_smu kernel module found, fallback to /dev/mem`

This is informational when followed by `Successfully set ...`. RyzenAdj first tries a compatible `ryzen_smu` module and then falls back to `/dev/mem`. The apply operation is successful when RyzenAdj exits with status zero and prints successful setting lines.

Setting limits can work without the module if `/dev/mem` is permitted. RyzenAdj 0.19 uses the module only if its `drv_version` is compatible. Once it selects the module, it requires `smn`, `pm_table_size`, and `pm_table`; if any is missing, initialization fails without a `/dev/mem` fallback. A failed apply must not be treated as an unverified success. A successful apply may still print `Could not read the limits back ... this apply is unverified.` when metrics cannot be read. The module exposes `/sys/kernel/ryzen_smu_drv`, not `/dev/ryzen_smu_drv`. [Fire Range PM-table support remains incomplete](https://github.com/amkillam/ryzen_smu/issues/49).

`legion-powerctl doctor` distinguishes a usable RyzenAdj module interface, missing initialization files, a loaded module that failed to expose its interface, and an unloaded module. For missing files or a missing interface, check `sudo dmesg | grep -i ryzen_smu` for the actual probe error. `./install.sh --install-ryzen-smu` installs and loads the optional `ryzen_smu-dkms-git` module and sets it to load at boot only when its driver version and required files are compatible; see [INSTALL.md](INSTALL.md) for the lockdown and Secure Boot caveats. Installing it cannot by itself add an unsupported PM-table version.

## Recover balanced-plus

For the combination of an invalid old `balanced-plus` temperature and a loaded
`ryzen_smu 0.1.7` missing `pm_table_size` / `pm_table`, use **Checks > Repair
balanced-plus** in the GUI. The CLI equivalent is:

```bash
legion-powerctl repair balanced-plus --dry-run
sudo legion-powerctl repair balanced-plus
```

You can use the current checkout immediately, before reinstalling the app:

```bash
./bin/legion-powerctl repair balanced-plus --dry-run
sudo ./bin/legion-powerctl repair balanced-plus
```

Recovery backs up the original profile, boot selection, last apply record and
existing module configuration under `/var/lib/legion-powerctl/backups/repair-*`.
It applies the shipped **70/75/85 W at 72 C**, balanced platform policy, boost on,
stock frequency bounds and `balance_performance` EPP.

When the compatible module is incomplete, recovery requires known lockdown
`none` and `/dev/mem`, then tries a normal `modprobe -r ryzen_smu`. An in-use
module is never forcibly removed. If RyzenAdj cannot apply the replacement
settings, the old profile and boot configuration remain unchanged and a partial
runtime record reports any attempted power changes. The module may remain
unloaded until reboot. Missing readback after a successful apply stays
**unverified**, not confirmed.

Recovery also refuses to save when a required platform, boost, frequency or EPP
control could not be applied, or when another process reloads the module during
the attempt. An interrupted or failed attempt retains a pending recovery record
for this boot so a successful retry finishes the module-loading changes.

Only after a successful apply does recovery save the profile, write
`/etc/modprobe.d/legion-powerctl-no-ryzen-smu.conf` and remove its own
`/etc/modules-load.d/legion-powerctl.conf` entry. A usable module is left alone.
The blacklist suppresses PCI autoload, but cannot remove a module already in an
initramfs; inspect/rebuild that image with your distribution's tooling if the
module returns on reboot. The installer respects the recovery blacklist.

To undo recovery, use the exact backup directory printed by the command. Restore
the desired profile files, remove the recovery blacklist, and restore the old
module-loading file if it existed. The original profile may still exceed 82 C;
correct that value before applying it. Re-enable the optional driver only when
its PM-table support works on this CPU.

After recovery, check `legion-powerctl status` and `sudo legion-powerctl doctor`,
then repeat the same game scene and VM task. If the slowdown persists, compare
CPU frequency, host memory/swap pressure and GPU power before raising limits.

## `WARNING: The kernel rejected writing BOOST=...`

The boost control file exists but the kernel or firmware refused the value. The rest of the profile - power limits, frequency range, EPP - was still applied; only BOOST was skipped, and `legion-powerctl status` shows `BOOST_APPLIED=no`.

`Invalid argument` (EINVAL) and `Operation not supported` (EOPNOTSUPP) both usually mean boost cannot be toggled on this machine. Run `sudo dmesg | grep -i boost` and look for `Cannot disable BOOST` or `Boost mode is not supported by this processor or SBIOS`, which points at Core Performance Boost being disabled in the firmware setup.

On CachyOS, the patched power-profiles-daemon toggles boost itself when the power profile changes (power-saver disables it), so a profile combining `POWER_PROFILE=power-saver` with `BOOST=on` will fight it. Set `BOOST=unchanged` or align the two settings.

`legion-powerctl doctor` prints the boost control in use and its current value on the `Boost-control` line.

## `request_table_ver_and_size is not supported on this family`

Recent CPU families such as Fire Range may accept adjustments while the monitoring table remains unsupported. Do not use `ryzenadj --info` as the only success test on those systems. Check the direct apply output and the systemd exit status.

## Service shows `active (exited)`

That is correct. `legion-powerctl.service` is `Type=oneshot` with `RemainAfterExit=yes`. It ran once and no process remains.

## Service failed with `203/EXEC`

The executable in `ExecStart` is missing or not executable. Check:

```bash
command -v legion-powerctl
command -v ryzenadj
systemctl cat legion-powerctl.service
```

Reinstall the project with `./install.sh` after ensuring `ryzenadj` (AUR, 0.19.0 or newer) is installed.

## Settings disappeared after suspend or Fn+Q

Some firmware actions reinitialize the SMU and overwrite userspace limits. This project intentionally installs no timer. Reapply explicitly:

```bash
sudo legion-powerctl apply
```

For resume and AC adapter changes, the boot profile can be reapplied once after each
event instead, by opting in:

```bash
sudo legion-powerctl enable --reapply-on resume,ac
```

`status` then shows `Reapply on:      resume, ac`, and the apply record carries
`TRIGGER=resume` or `TRIGGER=ac` after an event. Fn+Q and desktop power-mode changes are
not caught. The reapply runs once, right after the event, so firmware that reverts the
limits later still wins; the check below tells you whether it did.

To find out whether that has happened, run `sudo legion-powerctl status` and read the
`Live limits:` line. It reads the limits back out of the SMU and compares them with the
last apply, so it tells "applied and still in force" from "applied, then overwritten":

```text
Live limits:     REVERTED by firmware: STAPM wanted 70, reads 54.000; ... (read back now). Reapply with 'sudo legion-powerctl apply'.
```

`NOT in force` is the same mismatch after an apply that was never confirmed, so nothing
shows it took in the first place. The check needs root. An unprivileged `status` says
`not checked` unless a root `status` has already checked this apply, in which case it
repeats that result with the time it was taken; that is also how the GUI's badge comes
to read `reverted by firmware`. [FIRMWARE-EVENTS.md](FIRMWARE-EVENTS.md) is the
protocol for finding out which events revert the limits on your machine.

## The CPU still gets hotter than `TEMP_C`

Two different things are usually going on, and they have different answers.

**Check which sensor you are reading.** `TEMP_C` becomes RyzenAdj's `--tctl-temp`, which
governs **Tctl**. On Zen 4 and Zen 5 the kernel's `k10temp` also exposes per-CCD sensors
(`Tccd1`, `Tccd2`), and most monitors label one of those, or a package maximum, simply
"CPU". A CCD hotspot is expected to read above Tctl, so `Tccd1` at 95 C with an 82 C
Tctl cap is not a failed cap. Compare like for like:

```bash
sensors k10temp-pci-*
```

**Check that the profile is not widening the machine.** `MAX_FREQ_MHZ=stock` does not
mean "leave the frequency alone" - it resolves to the highest ceiling the hardware
advertises, which on `amd-pstate` is the boost frequency, and it is then written to
every CPU policy. `BOOST=on` likewise force-enables boost rather than leaving it as
found. Either can raise peak temperatures at an unchanged power limit, because the
package can reach a higher voltage and frequency in a burst while the sustained average
the power limits govern is unchanged. Since 0.3.0 an apply that raises a limit says so:

```
WARNING: MAX_FREQ_MHZ=stock raised the ceiling from 3200 MHz to 5460 MHz on 32 policy(s)
```

If you want a profile that only ever caps, set `MIN_FREQ_MHZ`, `MAX_FREQ_MHZ` and
`BOOST` to `unchanged`, which is what the shipped profiles do. `stock` remains the right
setting for `restore-frequency`, whose job is to undo a cap.

## The GUI does not start, or never appears in the menu

Run `legion-powerctl doctor` and read the `GUI` line. It reports the three
things that have to line up:

- the launcher at `/usr/bin/legion-powerctl-gui`,
- an importable `PySide6` (`sudo pacman -S pyside6`),
- the polkit policy in `/usr/share/polkit-1/actions/`.

`pyside6` is an optional dependency of the package, so `pacman -S legion-powerctl`
alone installs a launcher that only fails when clicked. `./install.sh` installs it
by default unless `--no-gui` was passed.

If the application menu has no entry after a `--script-install`, the desktop
database was not refreshed:

```bash
sudo update-desktop-database /usr/share/applications
sudo gtk-update-icon-cache -f /usr/share/icons/hicolor
```

## `RyzenAdj-version 1.55`, or the wrong ryzenadj is being used

RyzenAdj has no `--version` flag. Pre-0.3.0 parsers misread the usage text and
always reported `1.55`, so the minimum-version check never fired. Read it
directly with:

```bash
ryzenadj --help | grep -i '^Version'
```

legion-powerctl never looks for `ryzenadj` on `PATH`. It considers exactly two
locations, `/usr/local/bin/ryzenadj` and `/usr/bin/ryzenadj`, and uses one only
if it is a regular file owned by root and not writable by group or others, in
directories that are all root-owned and not writable by group or others either. A
binary that fails that check is skipped silently, as if it were not installed.

`doctor`'s `RyzenAdj-shadow` line reports when both locations hold a binary -
typically an old `make install` source build in `/usr/local/bin` next to the
packaged `/usr/bin/ryzenadj`.

legion-powerctl picks the **newest** of the candidates rather than the first,
so the shadow does not affect the tool. The row names every candidate with its
version, because typing `ryzenadj` by hand still runs whichever comes first on
`PATH`.

It is a `WARN` when an older candidate sits beside the chosen one (`Stale:`), or
when a candidate does not print a version its `--help` banner can be parsed
from. In the second case "newest" cannot be proven and the choice falls back to
`/usr/local/bin` first; the line names the binary it could not read and still
names any stale one. Two candidates at the same version are an `OK` row.

Candidates at the *same* version are reported as `Same version:` rather than
`Stale:`, and the line does not offer to delete them. That tie goes to
`/usr/local/bin` rather than to the more recent build, so the binary that loses
it is the packaged `/usr/bin/ryzenadj` - which is a hard dependency,
so deleting it is exactly the wrong move.

The tool never removes a shadowing binary - no package owns `/usr/local` files
- so deleting it is your call:

```bash
command -v -a ryzenadj
pacman -Qo /usr/local/bin/ryzenadj     # "No package owns" confirms it is yours
sudo rm /usr/local/bin/ryzenadj        # only after that check
```

There is no way to point legion-powerctl at another binary: the
`LEGION_POWERCTL_RYZENADJ_BIN` override only works in the test harness (see
[SECURITY.md](../SECURITY.md)). To make it use the packaged binary, remove the
other one as above.

## GPU rows in doctor

The `GPU` rows only read. `doctor` runs `nvidia-smi --query-gpu` and
`--query-supported-clocks`; `status` runs only the first, and only while the dGPU is
awake.

- `untested` means the driver's own fields do not rule the power limit or the clock
  lock out, but nothing short of a write can show whether `nvidia-smi` would accept
  one, and these checks never write. `not supported by the driver` (`not_supported` in
  `status --json`) means the driver ruled it out: `power.management` is not
  `Supported`, the power range is missing or empty, or there is no maximum clock.
  A reading outside a plausible range (over 400 W or 10000 MHz) also counts as
  missing, so it can lead to the same answer.
- `asleep` in `status` means `power/runtime_status` of the dGPU says it is not active
  (suspended, or in transition).
  `status` reports what sysfs shows and does not run `nvidia-smi`, which would wake it.
  `doctor` does run it and says when it woke the GPU.
- The mode comes from the internal panel: the GPU whose connected `eDP` connector
  appears under `/sys/class/drm` drives it. NVIDIA there means discrete (dGPU only),
  AMD or Intel means hybrid. Under Advanced Optimus this can change while running.
- `GPU-firmware` lists the names of the `lenovo-wmi-other` firmware attributes that
  concern the GPU. It never reads their values.
- `GPU-services` warns when `nvidia-powerd` is installed but not both active and
  enabled, or not installed at all, because the GPU may then stay below its rated
  power. The row ends with the fix, `sudo systemctl enable --now nvidia-powerd`,
  preceded by `sudo systemctl unmask nvidia-powerd &&` when the unit is masked, or by
  installing the package that ships it (`nvidia-utils` on Arch) when it is missing. Doctor only asks
  systemd `is-enabled` and `is-active`; it never enables, starts or unmasks a unit.
- `GPU-power-limit` warns when the enforced limit is below `power.default_limit` while
  the requested limit is not, and this tool has no `GPU_POWER_LIMIT` in force. Something
  outside the tool caps the GPU then, and the row names the likely cause: the platform
  profile in force (Balanced is reported, unverified, to hold the GPU near 85 W on a
  related Legion), or the firmware or `nvidia-powerd` when the profile is `performance`,
  `max-power` or `custom`.
- `GPU-outputs` lists the display connectors of each DRM card and whether each is
  connected, with the NVIDIA card named. These are the last states the kernel cached,
  read without waking the GPU, so `status` lists them for an asleep dGPU too. An NVIDIA
  card with no connectors usually means `nvidia-drm` runs without `modeset=1`, or that no
  port is wired to it.

## Platform, BIOS, charger and fan rows in doctor

These four rows print after `GPU-limits`. They only read, and only `BIOS`, `Charger` and
`Fans` can warn; none of them fails.

- `Platform-profile` is the ACPI platform profile the firmware runs in, read from the
  `lenovo-wmi-gamezone` handler under `/sys/class/platform-profile`, else from
  `/sys/firmware/acpi/platform_profile`. A profile's `POWER_PROFILE=balanced` asks
  power-profiles-daemon for balanced, and power-profiles-daemon sets the platform profile
  from it. It never selects `custom`, the only profile in which manual power and fan
  settings take effect, so in any other profile the firmware's own limits for that
  profile apply. legion-powerctl never writes the platform profile.
- `BIOS` compares the BIOS version and date in DMI with the pair the last apply recorded
  in `/run/legion-powerctl/last-apply.env`. A mismatch means a BIOS update since that
  apply; BIOS updates are reported to have changed thermal limits on a related Legion
  model, so re-apply, re-check `Limits` and the GPU rows, and re-measure
  ([TUNING.md](TUNING.md)). The next apply records the new pair and clears the warning.
  The record lives in `/run`, so a flash across a reboot is not tracked.
- `Charger` warns when a USB-C supply is online, with the watts negotiated over USB
  Power Delivery when the kernel reports them. Sustained CPU and GPU limits may not hold
  on USB-C power; use the barrel adapter for sustained load. sysfs does not report the
  barrel adapter's watts.
- `Fans` lists every fan speed sensor, grouped by sensor chip, and warns when `fan1` or
  `fan2` reads 0 rpm while the other on the same chip spins above 1000 rpm. Check that
  fan under load before trusting a profile's temperatures. Any other fan is listed but
  never compared: a small third fan (`fan4`) is reported to idle at 0 rpm on the 83RU.

## `Not identified as a Lenovo Legion` on a Legion

The warning is cosmetic and does not stop anything. On Lenovo firmware
`product_name` holds the machine-type code (`83RU`) rather than the model, so
the model name has to be read from the other DMI fields. Confirm what your
firmware reports with:

```bash
cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name \
    /sys/class/dmi/id/product_family /sys/class/dmi/id/product_version
```

## `Pacman is currently in use`

Do not delete `/var/lib/pacman/db.lck` while a package manager is running. Finish or close Discover, the CachyOS updater, `paru`, `yay`, or another Pacman transaction. Remove the lock manually only after verifying it is stale.

## `powerprofilesctl` is unavailable

RyzenAdj limits can still be applied. Install the power-profile implementation used by the desktop, or set `POWER_PROFILE=unchanged` in the profile.

## Profile validation failed

The tool requires integer watts, an integer temperature, and ordered power limits:

```text
STAPM_W <= SLOW_W <= FAST_W
```

Run:

```bash
legion-powerctl show PROFILE
legion-powerctl doctor
```

Then update the profile through `sudo legion-powerctl configure ...` rather than editing around validation.

## Confirm boot persistence

```bash
systemctl is-enabled legion-powerctl.service
systemctl show legion-powerctl.service \
  --property=LoadState \
  --property=ActiveState \
  --property=SubState \
  --property=Result \
  --property=ExecMainStatus
journalctl -u legion-powerctl.service -b --no-pager
```

Success is `enabled`, `active`, `exited`, `success`, and exit status `0`.
