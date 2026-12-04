# Measurements on real hardware

This file holds what was observed when [FIELD-TEST.md](FIELD-TEST.md) was run on a real
machine, and nothing else: no expectation, no estimate, no figure copied from a vendor or
from another model. The owner fills it on the machine; each section `M<n>` mirrors section
`F<n>` of the checklist, and each row names the checklist item it records.

A section stays `Status: not run` until its checklist section has been run. Then it says
`run` with the date, or `partly run` and what was skipped. An empty cell means not observed
yet, never "fine".

## Machine

Model, firmware and software versions only. Leave out serial numbers, MAC addresses and
user names.

| Field | Value |
|---|---|
| DMI product name | |
| DMI product version | |
| BIOS version | |
| BIOS date | |
| Kernel | |
| Distribution | |
| NVIDIA driver | |
| `ryzenadj` version | |
| MUX mode (BIOS setting) | |
| KDE Plasma version and session type | |
| GNOME version and session type | |
| legion-powerctl version | |
| Date | |

## M0. Before you start

Status: not run

| Check | Result | Notes |
|---|---|---|
| F0.1 Recovery path known | | |
| F0.2 On AC power | | |
| F0.3 Machine block filled | | |
| F0.4 Stock limits captured (`baseline --show`) | | |

## M1. Package install

Status: not run

| Check | Result | Notes |
|---|---|---|
| F1.1 `./install.sh --install-ryzenadj --no-enable` | | |
| F1.2 `pacman -Qi` and `pacman -Qkk` | | |
| F1.3 Service left `disabled` | | |
| F1.4 `version` and unprivileged `doctor` | | |
| F1.5 Docs installed | | |
| F1.6 Upgrade keeps the edited profile | | |

## M2. CLI lifecycle

Status: not run

| Check | Result | Notes |
|---|---|---|
| F2.1 `apply --dry-run` | | |
| F2.2 `apply` | | |
| F2.3 `status`, unprivileged and root | | |
| F2.4 Root `doctor` `Limits` row | | |
| F2.5 `enable` last line | | |
| F2.6 Boot persistence after reboot | | |
| F2.7 `disable` last line | | |
| F2.8 Limits back to the captured stock | | |

## M3. GUI with real pkexec

Status: not run

| Check | KDE Plasma | GNOME | Notes |
|---|---|---|---|
| F3.1 Menu launch | | | |
| F3.2 Prompt text: configure | | | |
| F3.2 Prompt text: apply | | | |
| F3.2 Prompt text: select | | | |
| F3.2 Prompt text: enable | | | |
| F3.2 Prompt text: disable | | | |
| F3.2 Prompt text: repair | | | |
| F3.2 Prompt text: delete | | | |
| F3.2 Second apply within minutes asks again | | | |
| F3.3 Cancelled prompt changes nothing | | | |
| F3.4 Apply now and its badge | | | |
| F3.5 BOOT pin | | | |
| F3.6 Boot switch on and off | | | |
| F3.7 Go back | | | |
| F3.8 Repair prompt shown, then cancelled | | | |
| F3.9 Light and dark switch live | | | |
| F3.10 200% scale at 720x480 | | | |

## M4. Accessibility

Status: not run

| Check | KDE Plasma | GNOME | Notes |
|---|---|---|---|
| F4.1 Tab order | | | |
| F4.2 Names of the stops and spin boxes | | | |
| F4.3 Save, error and doctor announcements | | | |
| F4.4 Status not updating chip | | | |
| F4.5 System checks rows and `Alt+C` | | | |
| F4.6 Contrast, light: body text | | | |
| F4.6 Contrast, light: severity chips | | | |
| F4.6 Contrast, light: focus ring | | | |
| F4.6 Contrast, light: accent | | | |
| F4.6 Contrast, dark: body text | | | |
| F4.6 Contrast, dark: severity chips | | | |
| F4.6 Contrast, dark: focus ring | | | |
| F4.6 Contrast, dark: accent | | | |
| F4.7 Symbolic icon on a light panel | | | |

## M5. Measurement

Status: not run

Write the full ladder and comparison results in the formats of
[TUNING.md section 9](TUNING.md#9-recording-a-result) and
[section 10](TUNING.md#10-balanced-plus-with-a-game-and-a-vm); here, keep only the CSV
filenames and the Verdict lines.

| Check | CSV file | Verdict line | GPU VERDICT line | Notes |
|---|---|---|---|---|
| F5.1 `legion-powerbench doctor` | | | | |
| F5.2 Idle sample | | | | |
| F5.3 CPU ladder | | | | |
| F5.4 Game plus VM, 80 C, run 1 | | | | |
| F5.4 Game plus VM, 80 C, run 2 | | | | |
| F5.4 Game plus VM, 80 C, run 3 | | | | |
| F5.4 Game plus VM, 85 C, run 1 | | | | |
| F5.4 Game plus VM, 85 C, run 2 | | | | |
| F5.4 Game plus VM, 85 C, run 3 | | | | |
| F5.5 Crossload ladder | | | | |

## M6. GPU control on the RTX 5080

Status: not run

Values chosen on the machine from what F6.4 reported:

| Value | Chosen | Range it was chosen from |
|---|---|---|
| F6 `P` power limit | | |
| F6 `CAP` clock cap | | |
| F6 `P+` power limit to refuse | | |
| F6 `CAP+` clock cap to refuse | | |

| Check | Tool's report | Raw `nvidia-smi` | Notes |
|---|---|---|---|
| F6.1 Query fields known to the driver | | | |
| F6.2 Unprivileged query, versions, ownership | | | |
| F6.3 Runtime status around `status` and `doctor` | | | |
| F6.4 Doctor rows and `gpu` object against raw | | | |
| F6.4 Requested power limit against default, before any GPU apply | | | |
| F6.5 GPU mode against the firmware setting | | | |
| F6.5 `lenovo_wmi_gamezone` in `/sys/module` | | | |
| F6.5 `ls /sys/class/firmware-attributes/` | | | |
| F6.6 Out-of-range refused | | | |
| F6.7 Power limit set and read back | | | |
| F6.7 Clock cap set | | | |
| F6.7 Any `CLOCK` field showing the lock | | | |
| F6.8 `clocks.gr` under load against the cap | | | |
| F6.9 After runtime suspend | | | |
| F6.9 After system suspend | | | |
| F6.10 Restore of only what was set | | | |
| F6.11 Boot apply with GPU keys and device access | | | |
| F6.12 Boot back on the daily profile | | | |
| F6.13 `gpu_clock_mhz` numeric in samples | | | |
| F6.13 GPU utilization during the game | | | |
| F6.13 Enforced limit during the CPU ladder | | | |
| F6.13 `GPU VERDICT` of the real ladder | | | |
| F6.14 GUI caption and tooltip with the dGPU asleep | | | |
| F6.15 GUI caption against the driver range | | | |
| F6.15 Caption read by Orca on the GPU fields | | | |
| F6.16 GUI problems for `P+`, `CAP+` and a decimal | | | |
| F6.17 `Leave as is` saves an empty `GPU_CLOCK_MAX` | | | |
| F6.18 Strip tiles, tooltip and enforced limit after a GUI apply | | | |
| F6.18 Orca reading of the running cell | | | |
| F6.19 Boot back on the daily profile, tooltip without a cap | | | |

## M7. Firmware events

Status: not run

The results with reapply off go in
[the firmware events results table](FIRMWARE-EVENTS.md#results), not here. This section
holds the rerun with reapply on.

| Check | Result | Notes |
|---|---|---|
| F7.1 `ryzenadj -i` without root | | |
| F7.2 Protocol table filled (hooks off) | | |
| F7.3 `enable --reapply-on resume,ac` | | |
| F7.6 A revert that lands after the immediate reapply | | |
| F7.7 GUI after a revert | | |
| F7.8 `disable` clears the hooks | | |

| Event, reapply on | Reapply journal line | Live limits line | Raw CPU readback | Raw GPU readback | Runs | Notes |
|---|---|---|---|---|---|---|
| F7.4 `systemctl suspend` and resume | | | | | | |
| F7.5 AC unplug | | | | | | |
| F7.5 AC plug | | | | | | |
| F7.5 `change` uevent seen on unplug and plug | | | | | | |

## M8. AC and battery profiles

Status: not run

| Check | Result | Notes |
|---|---|---|
| F8.1 Mains supply visible before the boot unit | | |
| F8.2 `AC_PROFILE` and `BATTERY_PROFILE` read back | | |
| F8.3 `enable --reapply-on resume,ac` | | |
| F8.4 Boot on AC | | |
| F8.4 Boot on battery | | |
| F8.5 Plug and unplug with the ac hook | | |
| F8.6 GUI boot cell and spoken text | | |
| F8.7 USB-C PD charger alone | | |

## M9. Packaging extras

Status: not run

| Check | Result | Notes |
|---|---|---|
| F9.1 `appstreamcli validate` on the installed metainfo | | |
| F9.2 Listed as installed in Discover | | |
| F9.2 Listed as installed in GNOME Software | | |

## M10. Report and clean up

Status: not run

| Check | Result | Notes |
|---|---|---|
| F10.1 Copy report | | |
| F10.2 Daily setup restored | | |
| F10.3 Uninstall and `.pacsave` (optional) | | |
| F10.4 Compatibility report filed | | |

## M11. Owner research to confirm on this machine

Status: not run

Every row here tests a claim from unverified owner research. A result that refutes the
claim is as useful as one that confirms it.

| Check | Result | Notes |
|---|---|---|
| F11.1 BIOS version and date, before any test | | |
| F11.1 BIOS version and date, after a BIOS update | | |
| F11.2 `nvidia-powerd` enabled and active state | | |
| F11.2 GPU power and enforced limit, `nvidia-powerd` stopped | | |
| F11.2 GPU power and enforced limit, `nvidia-powerd` running | | |
| F11.3 `platform_profile_choices` | | |
| F11.3 Silent Performance Mode or similar in the BIOS | | |
| F11.3 Fan noise at `P` in custom, and its side of 80 W | | |
| F11.4 Ports on the NVIDIA card, hybrid | | |
| F11.4 Ports on the NVIDIA card, dGPU only | | |
| F11.5 Wi-Fi after resume | | |
| F11.5 Bluetooth after resume | | |
| F11.6 Both fans under load | | |
| F11.7 Barrel charger under load | | |
| F11.7 USB-C charger under load | | |

| Platform profile, F11.3 | GPU power | Game FPS | Fan noise | Notes |
|---|---|---|---|---|
| F11.3 first profile offered | | | | |
| F11.3 second profile offered | | | | |
| F11.3 third profile offered | | | | |
| F11.3 fourth profile offered | | | | |
| F11.3 with Silent Performance Mode on | | | | |

## M12. Platform rows in doctor

Status: not run

| Check | Result | Notes |
|---|---|---|
| F12.1 `Platform-profile` row against the sysfs reads, and `uname -r` | | |
| F12.2 `GPU-power-limit` row per platform profile, and the cause it names | | |
| F12.3 `GPU-services` row against `systemctl` | | |
| F12.4 `Charger` row on the barrel charger | | |
| F12.4 `Charger` row and watts on USB-C | | |
| F12.5 `GPU-outputs` row, hybrid | | |
| F12.5 `GPU-outputs` row, dGPU only | | |
| F12.5 `runtime_status` before and after `status --json` | | |
| F12.6 `Fans` row at idle | | |
| F12.6 `Fans` row under load | | |
| F12.7 `BIOS_` keys in `last-apply.env` and the `BIOS` row | | |

## M13. AMD X3D map and preference

Status: not run

Every row here tests an assumption the X3D support was built on, not a verified fact. A
result that refutes one is as useful as one that confirms it.

| Check | Result | Notes |
|---|---|---|
| F13.1 `AMDI0101` and the `amd_x3d_vcache` driver, and `uname -r` | | |
| F13.1 `X3D-mode` row | | |
| F13.2 Cache index whose `level` reads 3 | | |
| F13.2 L3 sizes and lists against `lscpu -C` and the `CCD-map` row | | |
| F13.2 Online CPUs and SMT | | |
| F13.3 `amd_pstate` status and `prefcore` | | |
| F13.3 `cpuinfo_max_freq`, one CPU per CCD | | |
| F13.3 Prefcore rankings in the mode found | | |
| F13.4 Set line, attribute and `x3d.mode_set` | | |
| F13.4 Prefcore rankings in the mode set | | |
| F13.5 Attribute and `X3D:` line after a resume | | |
| F13.6 `X3D-mode` row and `Limits` row before the restore | | |
| F13.6 Restore line, attribute and `X3D_MODE_APPLIED` | | |
| F13.6 `Limits` row after the restore | | |
| F13.7 Record and attribute after a reboot | | |
| F13.8 Boot journal, attribute and `X3D_MODE_APPLIED` | | |
| F13.9 Back on the daily profile | | |

## M14. Battery charge mode

Status: not run

Every row here tests a hardware assumption the charge-mode support was built on, not a
verified fact. A result that refutes one is as useful as one that confirms it.

| Check | Result | Notes |
|---|---|---|
| F14.1 `uname -r`, power supplies and `charge_types` | | |
| F14.1 `ideapad_acpi` and LenovoLegionLinux directories | | |
| F14.2 `battery status`, `Charge-mode` row and JSON `battery` as your own user | | |
| F14.2 Raw read unchanged after the reads | | |
| F14.3 Command output and raw read after conservation on | | |
| F14.3 Capacity at which charging stops | | |
| F14.4 Kernel log lines | | |
| F14.5 Boot journal line and raw read after a reboot | | |
| F14.5 Raw read and `Charge-mode` row after a resume | | |
| F14.6 Raw read after a reboot with the key unset | | |
| F14.7 Refusal and raw reads with rapid charge on | | |
| F14.8 Raw reads before and after conservation off | | |
| F14.9 LenovoLegionLinux files, control and `rapid_charge` | | |
