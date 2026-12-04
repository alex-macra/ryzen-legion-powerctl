# Which firmware events revert the limits

RyzenAdj limits live in the SMU, and the SMU is firmware's as much as ours. Some events
are suspected of writing the firmware's own limits back over an apply: suspend and
resume, a change of power source, Fn+Q, and a desktop power-mode change. None of that
has been measured on a Legion yet. This protocol measures it, one event at a time, and
the table at the end is where the answers go.

The table is filled on the Legion only. A run on any other machine, in a VM, or against
the test fixtures says nothing about this firmware, so its results do not belong here.
Until a row says otherwise, no event is known to revert the limits and none is known
not to.

## How a revert shows up

`legion-powerctl status` compares the SMU's limits with the last apply record and prints
one `Live limits:` line:

| Line | Meaning |
|---|---|
| `in force (read back now)` | The SMU holds exactly what was applied. |
| `REVERTED by firmware: STAPM wanted 70, reads 54; ... (read back now)` | The apply was confirmed when it ran, and the SMU no longer holds it. |
| `NOT in force: ...` | The SMU does not hold it, and nothing showed it ever did. |
| `partly read back, the rest match; not read back: Tctl` | Some limits could not be read; the readable ones match. |
| `unknown: ...` | `ryzenadj -i` returned nothing to compare. |
| `not checked: reading the SMU needs root; ...` | The check ran unprivileged. Use `sudo`. |

Reading the SMU needs root, so every `status` in this protocol runs under `sudo`. A root
`status` also leaves its result in `/run/legion-powerctl/live-limits.env`, which is
how the GUI learns of it: the GUI never runs as root, so it shows `reverted by firmware`
only after a root `status` has seen the revert, and it shows nothing new until the next
one. An apply writes a new record, after which the old check no longer counts.

## Before you start

- The package is installed, and `legion-powerctl doctor` reports no failures.
- `ryzen_smu` is loaded and doctor's `SMU-backend` line is `OK`. Without it, Fire Range
  may not read its limits back at all, and every line would say `unknown`.
- The firmware's own limits are on record. Capture them from a boot where nothing has
  been applied yet, and keep the output:

  ```bash
  sudo legion-powerctl baseline --capture
  sudo legion-powerctl baseline --show
  ```

- A test profile whose four limits all differ from that baseline, so a revert of any
  one of them is visible. Pick each value away from its baseline figure, keeping
  STAPM <= slow <= fast, then save it under a name of its own:

  ```bash
  sudo legion-powerctl configure fw-probe --stapm W --slow W --fast W --temp C
  sudo legion-powerctl show fw-probe
  ```

- The boot service is disabled for the session, so a reboot cannot reapply anything
  behind your back: `sudo systemctl disable --now legion-powerctl.service`. Re-enable it
  when you are done.

## Machine facts to note once

Copy these into the notes column of the first row, or keep them beside the table:

```bash
cat /sys/class/dmi/id/product_name /sys/class/dmi/id/product_version /sys/class/dmi/id/bios_version
uname -r
ryzenadj --help | grep -i '^Version'
cat /sys/kernel/ryzen_smu_drv/drv_version
legion-powerctl version
```

## Steps, for each event

Run every event three times. A revert that happens once in three is still a revert, and
a single clean run proves little.

1. Apply the test profile and confirm it took:

   ```bash
   sudo legion-powerctl apply fw-probe
   sudo legion-powerctl status | grep 'Live limits'
   ```

   The line must read `in force (read back now)`. If it does not, stop: the apply
   itself is the problem, and the event cannot be judged.
2. Note the power source and the platform profile before the event:

   ```bash
   cat /sys/class/power_supply/AC*/online /sys/class/power_supply/ADP*/online 2>/dev/null
   cat /sys/firmware/acpi/platform_profile
   ```

3. Do the event.
4. Wait 10 seconds.
5. Read the result, and copy the `Live limits:` line into the table as printed:

   ```bash
   sudo legion-powerctl status | grep 'Live limits'
   sudo ryzenadj -i | grep -E 'stapm-limit|slow-limit|fast-limit|tctl-temp'
   cat /sys/firmware/acpi/platform_profile
   ```

6. Record the platform profile and power source after the event, and the raw readback.

## Events

- `systemctl suspend`, then resume with the power button.
- Lid-close suspend, then open the lid.
- AC unplug, on a machine that was on AC.
- AC plug, on a machine that was on battery.
- Fn+Q, once for each transition it offers: quiet to balanced, balanced to performance,
  performance to quiet, and any custom mode the firmware adds.
- A desktop power-mode change, for each mode:
  `powerprofilesctl set power-saver`, `powerprofilesctl set balanced`,
  `powerprofilesctl set performance`.

## Results

Reverted is `yes`, `no` or `partly`. Runs is how many of the three runs reverted, for
example `3/3` or `1/3`. Platform profile and power source are before/after.

| Event | Date | BIOS | Power source before/after | Platform profile before/after | Live limits line | Raw readback | Reverted (yes/no/partly) | Runs | Notes |
|---|---|---|---|---|---|---|---|---|---|
| `systemctl suspend` and resume | | | | | | | | | |
| Lid-close suspend | | | | | | | | | |
| AC unplug | | | | | | | | | |
| AC plug | | | | | | | | | |
| Fn+Q quiet to balanced | | | | | | | | | |
| Fn+Q balanced to performance | | | | | | | | | |
| Fn+Q performance to quiet | | | | | | | | | |
| `powerprofilesctl set power-saver` | | | | | | | | | |
| `powerprofilesctl set balanced` | | | | | | | | | |
| `powerprofilesctl set performance` | | | | | | | | | |

When a row says `yes`, the fix for now is the one TROUBLESHOOTING gives: `sudo
legion-powerctl apply`. Nothing reapplies the limits on an event by itself.
