# Field test on the Legion

Automated verification is headless. The suite has never displayed a polkit prompt, installed
the package on real Arch, run the GUI on a real desktop, heard it through a screen reader,
or touched a real NVIDIA GPU, SMU or power adapter. This checklist walks the development
machine, a Legion Pro 7 16ARX10 (83RU) with a Ryzen 9 9955HX3D and an RTX 5080, through
every one of those claims once.

It is a procedure, not a report. Nothing here predicts a reading: where a step says what to
expect, that is a message the code prints, a state to observe, or a pass rule. The
observations go in [MEASUREMENTS.md](MEASUREMENTS.md), whose section `M<n>` mirrors section
`F<n>` here and holds one row per item.

How to read an item:

- `- [ ] F<n>.<m>` is the item, ticked when done.
- The fenced block is what to run. Every root command is written with `sudo`. In a
  command, `<...>`, the `W` and `C` after a limit option, and the F6 values `P`, `CAP`, `P+`
  and `CAP+` are values you fill in.
- `Expect:` is the message or state that passes. Inside a quoted message, `<...>` stands for
  a value the command fills in.
- `Record: M<n>` names the section of MEASUREMENTS.md, and the row there carries the item
  id.

The checklist assumes Arch or CachyOS with both a KDE Plasma and a GNOME session. Skip a
desktop column you do not have, and say so in MEASUREMENTS. Which sessions (Wayland, X11)
are covered is your call; note the session type beside each desktop.

The only writes this checklist asks for are the tool's own commands, the package manager,
and the desktop or firmware settings an item names. It never asks for `nvidia-smi -pl`,
`-lgc` or `-rgc` by hand, and it never writes to `/sys/class/firmware-attributes/`.

## F0. Before you start

- [ ] F0.1 Read the recovery procedure before anything is applied:
  [Recovery: the machine is unstable after applying a profile](TROUBLESHOOTING.md#recovery-the-machine-is-unstable-after-applying-a-profile).
  Find the kernel command line editor of your boot loader now, so that adding
  `systemd.mask=legion-powerctl.service` is a known move, not a search.
  Expect: you can open the boot entry editor and know where the kernel parameters go.
  Record: M0.
- [ ] F0.2 Run every section on AC power unless the item says otherwise, with the laptop
  on a hard surface.

  ```bash
  grep . /sys/class/power_supply/*/type /sys/class/power_supply/*/online
  ```

  Expect: the `Mains` supply reads `online` as `1`.
  Record: M0.
- [ ] F0.3 Fill the Machine block of MEASUREMENTS.md. It asks for model, firmware and
  software versions only; do not copy a serial number, a MAC address or a user name.

  ```bash
  cat /sys/class/dmi/id/product_name /sys/class/dmi/id/product_version
  cat /sys/class/dmi/id/bios_version /sys/class/dmi/id/bios_date
  uname -r
  grep '^PRETTY_NAME=' /etc/os-release
  nvidia-smi --query-gpu=driver_version,name --format=csv,noheader
  ryzenadj --help | grep -i '^Version'
  plasmashell --version
  gnome-shell --version
  ```

  Expect: every Machine field has a value or `not available`.
  Record: M0.
- [ ] F0.4 Capture the firmware's own limits on a boot where nothing has applied a profile
  yet, as [TUNING.md section 1](TUNING.md#1-before-you-touch-anything) describes. If
  legion-powerctl is not installed yet, do F1.1 first and come back here before F2. If its
  boot service is on, turn it off and reboot first:

  ```bash
  sudo legion-powerctl disable
  # reboot, then:
  sudo legion-powerctl baseline --capture
  legion-powerctl baseline --show
  ```

  Expect: `Captured the firmware limits to <file>.` or, from an earlier capture,
  `Stock limits were already captured; they are never overwritten.`, then
  `Stock limits recorded in <file>:` with four numeric limits. A capture refused with
  `A profile was already applied this boot` means the boot was not clean: reboot and repeat.
  Record: M0.

## F1. Package install

- [ ] F1.1 Install from a fresh clone, as [INSTALL.md](INSTALL.md) describes:

  ```bash
  ./install.sh --install-ryzenadj --no-enable
  ```

  Expect: `Skipping service enablement (--no-enable). Later: sudo legion-powerctl enable`
  and `Installation complete.`; on a first install, pacman also prints
  `The boot profile is balanced. Nothing was applied.`
  Record: M1.
- [ ] F1.2 Check that pacman owns every file and that none is altered:

  ```bash
  pacman -Qi legion-powerctl
  pacman -Qkk legion-powerctl
  ```

  Expect: `Version` matches F1.4, and no file is reported missing or altered.
  Record: M1.
- [ ] F1.3 Check that the boot service was left off:

  ```bash
  systemctl is-enabled legion-powerctl.service
  ```

  Expect: `disabled`.
  Record: M1.
- [ ] F1.4 Run the version and the unprivileged doctor:

  ```bash
  legion-powerctl version
  legion-powerctl doctor
  ```

  Expect: `legion-powerctl <version>`, then a last line
  `Doctor result: 0 failure(s), <N> warning(s).`; copy every `WARN` row.
  Record: M1.
- [ ] F1.5 Check that the documentation was installed:

  ```bash
  ls /usr/share/doc/legion-powerctl/docs/
  ```

  Expect: the list includes `FIELD-TEST.md` and `MEASUREMENTS.md`.
  Record: M1.
- [ ] F1.6 Edit a shipped profile, rerun the installer as an upgrade, and check that the
  edit survives ([Updating](INSTALL.md#updating)):

  ```bash
  sudo legion-powerctl configure quiet --description 'field test edit'
  ./install.sh --install-ryzenadj --no-enable
  legion-powerctl show quiet
  ls /etc/legion-powerctl/profiles.d/
  ```

  Expect: `show quiet` still carries the description `field test edit`; note whether a
  `quiet.conf.pacnew` appeared.
  Record: M1.

## F2. CLI lifecycle

These steps use `balanced`, the profile a fresh install boots.

- [ ] F2.1 Preview the apply:

  ```bash
  sudo legion-powerctl apply balanced --dry-run
  ```

  Expect: the last line is `Dry run complete; profile '<name>' was not applied.`
  Record: M2.
- [ ] F2.2 Apply it:

  ```bash
  sudo legion-powerctl apply balanced
  ```

  Expect: the last line is `Profile '<name>' applied successfully.`; copy any `WARNING:`
  line.
  Record: M2.
- [ ] F2.3 Read the state back, unprivileged and as root:

  ```bash
  legion-powerctl status
  sudo legion-powerctl status
  ```

  Expect: the root `Live limits:` line reads `in force (read back now)`. The unprivileged
  one reads either that record with `(last checked <time>)` or
  `not checked: reading the SMU needs root`.
  Record: M2.
- [ ] F2.4 Run the root doctor:

  ```bash
  sudo legion-powerctl doctor
  ```

  Expect: an `OK` `Limits` row reading `in force: <stapm>/<slow>/<fast> W, <temp> C`, and
  `Doctor result: 0 failure(s), <N> warning(s).`
  Record: M2.
- [ ] F2.5 Turn on boot persistence:

  ```bash
  sudo legion-powerctl enable
  ```

  Expect: the last line is `<unit> is enabled and the active profile was applied.` If it
  instead says `is enabled and reported success; ` copy the rest of the line.
  Record: M2.
- [ ] F2.6 Reboot, then confirm the boot apply as
  [Confirm boot persistence](TROUBLESHOOTING.md#confirm-boot-persistence) shows:

  ```bash
  systemctl is-enabled legion-powerctl.service
  systemctl show legion-powerctl.service --property=LoadState --property=ActiveState --property=SubState --property=Result --property=ExecMainStatus
  journalctl -u legion-powerctl.service -b --no-pager
  sudo legion-powerctl status
  ```

  Expect: `enabled`, `active`, `exited`, `success` and exit status `0`; the journal holds
  `Boot apply: profile '<name>'`; `Live limits:` reads `in force (read back now)`.
  Record: M2.
- [ ] F2.7 Turn boot persistence off:

  ```bash
  sudo legion-powerctl disable
  ```

  Expect: the last line is
  `<unit> is disabled. Existing SMU settings remain until firmware changes them or the machine reboots.`
  Record: M2.
- [ ] F2.8 Reboot, then compare what the SMU holds with the F0.4 capture:

  ```bash
  legion-powerctl baseline --show
  sudo ryzenadj -i | grep -E 'stapm-limit|slow-limit|fast-limit|tctl-temp'
  sudo legion-powerctl doctor
  ```

  Expect: the four raw readings equal the captured stock limits. The `Limits` row names
  what the profile wanted against what the SMU reads, ending
  `; re-run 'legion-powerctl apply'`, and every figure it reads equals the capture.
  Record: M2.

## F3. GUI with real pkexec

Run every item once in KDE Plasma and once in GNOME, each with its own polkit agent. The
GUI never runs as root; never start it with `sudo`.

- [ ] F3.1 Launch **Legion Power Control** from the application menu.
  Expect: the window opens with no terminal; the strip shows `RUNNING NOW` and `AT BOOT`.
  Record: M3.
- [ ] F3.2 Trigger each privileged action once and copy the text the polkit dialog shows:
  save an edit (configure), `Apply now` (apply), the `SET BOOT` pin (select), the
  `Re-apply at every boot` switch on (enable) and off (disable), `Repair balanced-plus`
  (repair), and deleting a scratch profile you made for this (delete).
  Expect: in that order,
  `Authentication is required to write a CPU power limit profile`,
  `Authentication is required to change CPU power limits`,
  `Authentication is required to change the boot power profile`,
  `Authentication is required to apply power limits at every boot`,
  `Authentication is required to stop applying power limits at boot`,
  `Authentication is required to reset power settings and repair the optional SMU driver`,
  `Authentication is required to delete a power limit profile`. Configure, apply and select
  are `auth_admin_keep`, so a second one within a few minutes asks for nothing; repair,
  delete, enable and disable are `auth_admin` and ask every time.
  Record: M3.
- [ ] F3.3 Start `Apply now` on a profile that is not running, and cancel the polkit
  dialog. Compare the state before and after:

  ```bash
  sudo legion-powerctl status
  ```

  Expect: the block under `Last successful apply:` and the `Live limits:` line are
  unchanged, and the strip still names the profile that was running.
  Record: M3.
- [ ] F3.4 `Apply now` a profile and authenticate.
  Expect: `RUNNING NOW` names it, with the badge `confirmed`, `partly confirmed` or
  `unverified`; it agrees with the `Live limits:` line of `sudo legion-powerctl status`.
  Record: M3.
- [ ] F3.5 Click the `SET BOOT` pin on another profile row and authenticate.
  Expect: the `BOOT` pin moves to that row, `AT BOOT` names it, and
  `legion-powerctl status` shows it as `Active profile:`.
  Record: M3.
- [ ] F3.6 Turn `Re-apply at every boot` on, then off.
  Expect: on, the status bar says `Boot service on; the boot profile was applied.`; off, it
  says `Boot service off. The limits stay until a power cycle.`; `systemctl is-enabled
  legion-powerctl.service` follows the switch each time.
  Record: M3.
- [ ] F3.7 Apply a different profile, then use the button that offers the previous one.
  Expect: the button reads `Go back to '<name>'`, and after it, `RUNNING NOW` names the
  previous profile again.
  Record: M3.
- [ ] F3.8 Open **Checks**, choose `Repair balanced-plus`, accept the repair prompt, and
  cancel the polkit dialog.
  Expect: the repair prompt was shown, and `sudo legion-powerctl status` is unchanged.
  Record: M3.
- [ ] F3.9 With the window open, switch the desktop between its light and dark colour
  schemes.
  Expect: the window follows each switch without a restart, and every text stays legible.
  Record: M3.
- [ ] F3.10 Set the desktop scale to 200%, then drag the window down to its minimum size,
  720x480.
  Expect: nothing is cut off; the editor scrolls, and `Apply now` stays on screen.
  Record: M3.

## F4. Accessibility

Use Orca on both desktops; GNOME is its native home. Compare what you hear and see with
[the accessibility account](UI.md#accessibility). Contrast targets are 4.5:1 for text
and 3:1 for non-text.

- [ ] F4.1 Tab through the main window from the profile list to `Apply now` and back.
  Expect: every stop is reachable, in reading order, and nothing gets focus without a
  visible ring.
  Record: M4.
- [ ] F4.2 Listen to the four stops and the four spin boxes.
  Expect: the stops are announced as `Sustained (STAPM)`, `Slow PPT`, `Fast PPT` and
  `Temperature ceiling`, and each spin box as the same name followed by `in` and its unit.
  Record: M4.
- [ ] F4.3 Save a profile (`Ctrl+S`), cause a validation error, and run the checks.
  Expect: Orca speaks the save, the error (assertively) and the doctor result, once each.
  Record: M4.
- [ ] F4.4 Make the status poll fail: add a line `BROKEN` to `config.conf` with
  `sudoedit /etc/legion-powerctl/config.conf`, wait for the status bar message to time
  out, then remove the line again.
  Expect: a `Status not updating` chip takes Tab focus, Orca reads the error from it, and
  the recovery is announced when a poll succeeds again.
  Record: M4.
- [ ] F4.5 Open **Checks** and Tab through its rows, then press `Alt+C`.
  Expect: each row is read as status, label and detail; `Alt+C` triggers `Copy report`.
  Record: M4.
- [ ] F4.6 With a colour picker, measure in light and dark: body text, each severity chip
  (`OK`, `WARN`, `FAIL`), the focus ring, and the accent.
  Expect: text at or above 4.5:1, the focus ring and other non-text at or above 3:1; record
  each measured pair as you measured it.
  Record: M4.
- [ ] F4.7 Look at the symbolic icon on a light panel in each desktop.
  Expect: record whether it is visible and the contrast you measure.
  Record: M4.

## F5. Measurement

Follow [the harness](TUNING.md#4-the-harness) and
[the game and VM comparison](TUNING.md#10-balanced-plus-with-a-game-and-a-vm) as written.
Record results the way [TUNING.md section 9](TUNING.md#9-recording-a-result) shows; in
MEASUREMENTS.md, keep only the CSV filenames and the Verdict lines.

- [ ] F5.1 Check what telemetry the machine offers:

  ```bash
  sudo -v
  legion-powerbench doctor
  ```

  Expect: copy every line it reports as missing.
  Record: M5.
- [ ] F5.2 Take an idle sample:

  ```bash
  legion-powerbench sample --duration 60 --out idle.csv
  ```

  Expect: `idle.csv` exists and has a GPU column with values.
  Record: M5.
- [ ] F5.3 Run one CPU ladder, then report it:

  ```bash
  legion-powerbench run --ladder stapm --from 65 --to 105 --step 10 --workload cpu --soak 600 --cool 300 --out ladder.csv
  legion-powerbench report ladder.csv
  ```

  Expect: the run restores the profile that was running; the report ends with a `VERDICT`
  section and a `GPU VERDICT` section. Write the TUNING section 9 `Verdict:` line.
  Record: M5.
- [ ] F5.4 Run the game plus VM comparison of TUNING section 10, three runs per condition,
  and report each CSV.
  Expect: every report has a `GPU VERDICT` line. A section 10 run holds one step, so it
  reads `inconclusive: a GPU-bound verdict needs two completed steps with full GPU
  telemetry; this file has 1.`; the GPU-bound check is the ladder of F5.5. Fill the
  TUNING section 10 table there, not here.
  Record: M5.
- [ ] F5.5 Run the same ladder with the GPU loaded too, and report it:

  ```bash
  legion-powerbench run --ladder stapm --from 65 --to 105 --step 10 --workload crossload --soak 600 --cool 300 --out crossload.csv
  legion-powerbench report crossload.csv
  ```

  Expect: the `GPU VERDICT` line, copied as printed.
  Record: M5.

## F6. GPU control on the RTX 5080

Read [NVIDIA GPU limits](PROFILES.md#nvidia-gpu-limits) and
[GPU rows in doctor](TROUBLESHOOTING.md#gpu-rows-in-doctor) first. Every GPU check records
the raw driver output beside the tool's own report, so the tool is checked against the
driver and not against itself. `nvidia-smi` is only ever read here.

Choose the test values on the machine, from what F6.4 reports, and write them in M6:

- `P`: a GPU power limit strictly between the reported minimum and the default.
- `CAP`: a clock cap strictly between the lowest supported graphics clock and the design
  maximum.
- `P+`: the reported maximum power limit plus 1 W, and `CAP+`: the design maximum clock
  plus 1 MHz. Both exist only to be refused.

Nothing in this section raises a GPU limit above the driver's default.

- [ ] F6.1 Check that the driver knows every field the tool queries:

  ```bash
  nvidia-smi --help-query-gpu
  nvidia-smi --help-query-supported-clocks
  ```

  Expect: the first lists `pci.bus_id`, `driver_version`, `persistence_mode`,
  `power.management`, `power.draw`, `power.limit`, `enforced.power.limit`,
  `power.default_limit`, `power.min_limit`, `power.max_limit`, `clocks.gr`,
  `clocks.max.gr`, `temperature.gpu`, `utilization.gpu` and `name`; the second lists
  `graphics`.
  Record: M6.
- [ ] F6.2 Check that an unprivileged query works, that the driver versions agree, and who
  owns `nvidia-smi`:

  ```bash
  nvidia-smi --query-gpu=driver_version,name --format=csv,noheader
  cat /sys/module/nvidia/version
  stat -c '%U %a %n' /usr/bin/nvidia-smi /usr/bin /usr /
  ```

  Expect: the query answers without `sudo`; both versions are equal; every path is owned by
  `root` and writable by no group or other.
  Record: M6.
- [ ] F6.3 With nothing using the dGPU, let it suspend, then check that `status` leaves it
  asleep and `doctor` says when it wakes it. `<BDF>` is the address doctor's `GPU` row
  prints after `at`.

  ```bash
  cat /sys/bus/pci/devices/<BDF>/power/runtime_status
  legion-powerctl status --json
  legion-powerctl status
  cat /sys/bus/pci/devices/<BDF>/power/runtime_status
  legion-powerctl doctor
  cat /sys/bus/pci/devices/<BDF>/power/runtime_status
  ```

  Expect: `suspended` before and after `status`, whose `GPU:` line ends
  `not woken to read it`; after `doctor`, either still `suspended`, or its `GPU` row says
  `and this check woke it`.
  Record: M6.
- [ ] F6.4 Compare the doctor GPU rows and the `status --json` `gpu` object with the raw
  driver output, before any GPU apply:

  ```bash
  legion-powerctl doctor
  legion-powerctl status --json
  nvidia-smi -q -d POWER,CLOCK
  nvidia-smi -q -d SUPPORTED_CLOCKS
  ```

  Expect: rows `GPU`, `GPU-services`, `GPU-power-limit`, `GPU-clocks`, `GPU-mode` and
  `GPU-firmware`; every limit and clock they print equals the raw output, and so do
  `power_limit_w`, `enforced_power_limit_w`, `default_power_limit_w`,
  `min_power_limit_w`, `max_power_limit_w` and `max_graphics_clock_mhz`. Note whether the
  requested power limit equals the default before the tool has touched it.
  Record: M6.
- [ ] F6.5 Record the GPU mode doctor infers beside the BIOS or Fn GPU-mode setting, and
  the firmware interfaces present:

  ```bash
  legion-powerctl doctor
  ls /sys/module | grep lenovo_wmi
  ls /sys/class/firmware-attributes/
  ls /sys/class/firmware-attributes/*/attributes/
  uname -r
  ```

  Expect: the `GPU-mode` row (`discrete (dGPU only)`, `hybrid` or `unknown`) agrees with
  the firmware setting; `GPU-firmware` lists the same attribute names as the `ls`. Nothing
  is written there.
  Record: M6.
- [ ] F6.6 Check that out-of-range values are refused before any GPU value is written. Use the
  CPU limits of your daily profile (`legion-powerctl show <daily>`):

  ```bash
  sudo legion-powerctl configure gpu-over --stapm W --slow W --fast W --temp C --gpu-power-limit P+ --gpu-clock-max CAP+
  sudo legion-powerctl apply gpu-over
  echo "exit $?"
  nvidia-smi -q -d POWER,CLOCK
  ```

  Expect: `is outside the driver's range` for each key, then
  `Profile '<name>' was not fully applied: <problems>. Run 'legion-powerctl doctor'.` and
  `exit 1`; the raw power limit and clocks are unchanged from F6.4.
  Record: M6.
- [ ] F6.7 Set `P` and `CAP` through a profile and read them back:

  ```bash
  sudo legion-powerctl configure gpu-probe --stapm W --slow W --fast W --temp C --gpu-power-limit P --gpu-clock-max CAP
  sudo legion-powerctl apply gpu-probe
  legion-powerctl status
  nvidia-smi -q -d POWER,CLOCK
  ```

  Expect: for the power limit either `NVIDIA GPU power limit: <P> W (driver range <range>)`
  or `The NVIDIA driver does not allow changing the power limit on <name>`; for the clock
  either `NVIDIA GPU clock cap: <CAP> MHz (driver range <range>)` or
  `The NVIDIA driver does not allow locking the graphics clock on <name>`. `status` shows a
  `GPU limits set:` line for what was set, and the raw requested power limit equals `P`
  when the first line printed. Search the raw `CLOCK` output for any field that shows the
  lock, and record what you find.
  Record: M6.
- [ ] F6.8 Under a GPU-bound load, watch the graphics clock against the cap:

  ```bash
  nvidia-smi --query-gpu=clocks.gr,power.draw,enforced.power.limit,utilization.gpu --format=csv -l 5
  ```

  Expect: when F6.7 accepted the cap, `clocks.gr` stays at or below `CAP`.
  Record: M6.
- [ ] F6.9 Check whether what F6.7 set survives the dGPU's runtime suspend and a system
  suspend: let the dGPU suspend (F6.3), wake it with the F6.8 load, then repeat after
  `systemctl suspend` and resume.

  ```bash
  nvidia-smi -q -d POWER,CLOCK
  legion-powerctl status
  ```

  Expect: record, for each, whether the requested power limit is still `P` and whether
  `clocks.gr` still stays at or below `CAP` under load.
  Record: M6.
- [ ] F6.10 Apply your daily profile, which has no GPU keys, so the tool restores only what
  it set:

  ```bash
  sudo legion-powerctl apply <daily>
  legion-powerctl status
  nvidia-smi -q -d POWER,CLOCK
  ```

  Expect: `NVIDIA GPU power limit restored to the driver default <W> W.` only if F6.7 set
  the power limit, and `NVIDIA GPU clock cap removed.` only if it set the cap; no
  `GPU limits set:` line; the raw requested power limit equals the raw default exactly,
  decimals included.
  Record: M6.
- [ ] F6.11 Check that the boot apply carries the GPU keys and that the boot unit can reach
  the driver:

  ```bash
  sudo legion-powerctl select gpu-probe
  sudo legion-powerctl enable
  # reboot, then:
  grep nvidia /proc/devices
  systemctl show legion-powerctl.service -p DevicePolicy -p DeviceAllow
  journalctl -b -u legion-powerctl.service --no-pager
  nvidia-smi -q -d POWER,CLOCK
  ```

  Expect: `DeviceAllow` includes `char-nvidiactl rw`, `char-nvidia rw` and
  `char-nvidia-frontend rw`, and one of those names is a major in `/proc/devices`; the
  journal shows `Boot apply: profile '<name>'` and the same GPU lines as F6.7, with no
  `could not reach the nvidia driver`.
  Record: M6.
- [ ] F6.12 Put boot back on your daily profile:

  ```bash
  sudo legion-powerctl select <daily> --apply
  ```

  Expect: the same restore lines as F6.10.
  Record: M6.
- [ ] F6.13 In the F5 CSVs, check the GPU columns of the harness.
  Expect: `gpu_clock_mhz` holds numbers in the samples; during the game, note the GPU
  utilization against the busy default of 95; during the CPU ladder with `nvidia-powerd`
  active, note whether the enforced limit moved between steps; copy the `GPU VERDICT` line
  of the real ladder.
  Record: M6.

The last items check the GUI against the same driver, on one desktop of your choice (F3 and
F4 cover both). The GUI never runs `nvidia-smi` itself; everything it shows comes from the
`status --json` poll, so wait 15 seconds after a change before reading the window. The
caption and the tooltip print a figure without trailing zeros, so `175.00 W` raw reads
`175 W` there.

- [ ] F6.14 With your daily profile running (F6.12) and nothing using the dGPU, let it
  suspend as in F6.3. Open the GUI, select `gpu-probe` in the profile list, and hover the
  readout of the `RUNNING NOW` cell:

  ```bash
  cat /sys/bus/pci/devices/<BDF>/power/runtime_status
  ```

  Expect: `suspended`. Advanced has opened by itself, since `gpu-probe` sets a GPU value,
  and its fields `GPU power limit (W)` and `GPU clock cap (MHz)` read `P` and `CAP`. The
  caption under them reads
  `The NVIDIA GPU is asleep, so its range was not read; the CLI checks it when it applies.`,
  and the readout tooltip reads `NVIDIA GPU asleep, not read`. If the dGPU did not stay
  suspended, record that instead.
  Record: M6.
- [ ] F6.15 Wake the dGPU with the F6.8 load and leave the load running. After the next
  poll, compare the caption with the driver:

  ```bash
  legion-powerctl status --json
  nvidia-smi --query-gpu=power.min_limit,power.max_limit,power.default_limit,clocks.max.gr --format=csv
  ```

  Expect: the caption reads `GPU power limit: driver range <min>-<max> W, default <W> W.`
  and then
  `GPU clock cap: up to <MHz> MHz; the CLI checks the lowest supported clock when it applies.`,
  where the figures equal `min_power_limit_w`, `max_power_limit_w`,
  `default_power_limit_w` and `max_graphics_clock_mhz` of the `gpu` object and the raw
  query. When `power_limit_control` in that object is `not_supported`, the first line
  reads
  `GPU power limit: the driver does not allow changing it on this GPU; apply skips it with a warning.`
  instead, and the same holds for `GPU clock cap` with `clock_lock_control`. A line
  ending `driver range unknown; the CLI checks it when it applies.` means the driver
  gave no range for that key; copy it. With Orca, Tab to each GPU field: the caption is
  read as its description.
  Record: M6.
- [ ] F6.16 In the same editor, without saving, type `P+` into `GPU power limit (W)` and
  `CAP+` into `GPU clock cap (MHz)`, press `Ctrl+S`, then type `100.5` into the power
  field. Put `P` and `CAP` back afterwards.
  Expect: under the editor,
  `Problem: GPU power limit must be <min>-<max> W, the driver's range.` and
  `Problem: GPU clock cap must be at most <MHz> MHz, the driver's design maximum.`, with
  the F6.15 figures; `Apply now` is disabled, and `Ctrl+S` shows `Fix these first:` with
  the same two problems and asks for no password. `100.5` gives
  `Problem: GPU power limit must be a whole number of watts, or Leave as is.` A key the
  F6.15 caption called not changeable gives no range problem, since apply skips it with a
  warning. With `P` and `CAP` back, no problem line remains.
  Record: M6.
- [ ] F6.17 Check that an empty field leaves the key empty, which leaves the GPU untouched:
  set `GPU clock cap (MHz)` to `Leave as is`, keep `P`, save with `Ctrl+S` and
  authenticate, then read the profile:

  ```bash
  legion-powerctl show gpu-probe
  grep '^GPU_' /etc/legion-powerctl/profiles.d/gpu-probe.conf
  ```

  Expect: the status bar says `Saved profile 'gpu-probe'.`; `show` prints
  `GPU power limit: <P> W` and `GPU clock max:   untouched`; the file holds
  `GPU_POWER_LIMIT=<P>` and an empty `GPU_CLOCK_MAX=`. Then choose `CAP` again, save, and
  check that `show` prints `GPU clock max:   <CAP> MHz`.
  Record: M6.
- [ ] F6.18 With the load still running, press `Apply now` on `gpu-probe` and authenticate
  (this also makes it the boot profile). Hover the readout of the `RUNNING NOW` cell and
  listen to that cell with Orca:

  ```bash
  legion-powerctl status --json
  nvidia-smi --query-gpu=enforced.power.limit --format=csv,noheader
  ```

  Expect: the status bar starts with
  `Applied 'gpu-probe'. It will also be applied at boot.`, followed by the first warning
  when the apply skipped a GPU key; the strip still shows exactly the four CPU figures and no GPU tile. The tooltip reads
  `GPU limit <W> W, GPU clock cap <CAP> MHz` when F6.7 accepted the cap, or
  `GPU limit <W> W` when the apply skipped it. `<W>` equals `enforced_power_limit_w` and
  the raw enforced limit (the GUI and the query read moments apart, and nvidia-powerd can
  move it), and `<CAP>` equals `gpu_set.clock_max_mhz`. What Orca reads ends with `; `
  and the tooltip text. When F6.7 printed that the driver does not allow a change, the
  Advanced caption now reads the `does not allow changing it on this GPU` line for that
  key. `GPU limit unreadable` in place of the figure is a finding; copy it.
  Record: M6.
- [ ] F6.19 Stop the load and put boot back on your daily profile:

  ```bash
  sudo legion-powerctl select <daily> --apply
  ```

  Expect: the same restore lines as F6.10; after the next poll the tooltip reads
  `GPU limit <W> W` with no clock cap, or `NVIDIA GPU asleep, not read` once the dGPU
  suspends again.
  Record: M6.

## F7. Firmware events

- [ ] F7.1 Check that reading the SMU needs root:

  ```bash
  ryzenadj -i
  echo "exit $?"
  legion-powerctl status
  ```

  Expect: `ryzenadj -i` fails without root, and the `Live limits:` line reads
  `not checked: reading the SMU needs root` or a record with `(last checked <time>)`.
  Record: M7.
- [ ] F7.2 Run the whole [firmware events protocol](FIRMWARE-EVENTS.md) with reapply off,
  and fill [its results table](FIRMWARE-EVENTS.md#results), not MEASUREMENTS.
  Expect: `legion-powerctl status` shows `Reapply on:      <events>` reading `off`
  throughout.
  Record: M7.
- [ ] F7.3 Give the protocol's `fw-probe` profile the F6 GPU values, make it the boot
  profile, and turn on the event reapply:

  ```bash
  sudo legion-powerctl configure fw-probe --gpu-power-limit P --gpu-clock-max CAP
  sudo legion-powerctl select fw-probe --apply
  sudo legion-powerctl enable --reapply-on resume,ac
  systemctl is-enabled legion-powerctl-reapply@resume.service
  legion-powerctl status
  legion-powerctl doctor
  ```

  Expect: `Reapply after firmware events: <events>.` reading `resume, ac` before the enable
  line; `enabled`; `Reapply on:      <events>` reading `resume, ac`; an `OK` `Reapply` row
  reading `after <events>`.
  Record: M7.
- [ ] F7.4 Suspend and resume three times. After each resume, wait 10 seconds:

  ```bash
  journalctl -b -u legion-powerctl-reapply@resume.service --no-pager
  sudo legion-powerctl status
  sudo ryzenadj -i | grep -E 'stapm-limit|slow-limit|fast-limit|tctl-temp'
  nvidia-smi -q -d POWER,CLOCK
  ```

  Expect: the journal shows `Reapply after <event>: profile '<name>'` with `resume` as the
  event; the last apply has `TRIGGER=<event>` with `resume`; `Live limits:` reads
  `in force (read back now)` or `REVERTED by firmware`, copied as printed; the raw CPU and
  GPU readings match what was applied, or say what differs.
  Record: M7.
- [ ] F7.5 In a second terminal, watch the power supply events, then unplug and plug the
  AC adapter three times each:

  ```bash
  udevadm monitor --udev --subsystem-match=power_supply
  ```

  and after each change, 10 seconds later:

  ```bash
  journalctl -b -u legion-powerctl-reapply@ac.service --no-pager
  sudo legion-powerctl status
  sudo ryzenadj -i | grep -E 'stapm-limit|slow-limit|fast-limit|tctl-temp'
  nvidia-smi -q -d POWER,CLOCK
  ```

  Expect: a `change` event for the Mains supply on every plug and unplug; the journal shows
  `Reapply after <event>: profile '<name>'` with `ac` as the event, and no
  `Reapply after <event> skipped:` line, which would mean `systemctl is-enabled` failed
  inside the hardened unit; the readings as in F7.4.
  Record: M7.
- [ ] F7.6 After any event in F7.4 or F7.5, wait one more minute and read again:

  ```bash
  sudo legion-powerctl status
  ```

  Expect: record whether a `REVERTED by firmware` line appears only after the one immediate
  reapply.
  Record: M7.
- [ ] F7.7 When a root `status` has seen a revert, look at the GUI.
  Expect: the badge reads `reverted by firmware`, with the drift in its tooltip and in what
  Orca speaks; with no revert seen, record that.
  Record: M7.
- [ ] F7.8 Turn persistence and the hooks off:

  ```bash
  sudo legion-powerctl disable
  systemctl is-enabled legion-powerctl-reapply@resume.service
  legion-powerctl status
  ```

  Expect: `Reapply after firmware events: off.`, then
  `<unit> is disabled. Existing SMU settings remain until firmware changes them or the machine reboots.`;
  `disabled`; `Reapply on:      <events>` reading `off`.
  Record: M7.

## F8. AC and battery profiles

- [ ] F8.1 Check that the adapter is visible as a Mains supply before the boot unit runs:

  ```bash
  grep . /sys/class/power_supply/*/type /sys/class/power_supply/*/online
  ```

  Expect: one supply of type `Mains` whose `online` is `0` or `1`.
  Record: M8.
- [ ] F8.2 Name a profile for each source in `config.conf` (hand-edited; your choice of
  profiles), then read it back:

  ```bash
  sudoedit /etc/legion-powerctl/config.conf
  # add, for example: AC_PROFILE=balanced-plus and BATTERY_PROFILE=quiet
  legion-powerctl status
  legion-powerctl doctor
  ```

  Expect: `status` shows `On AC:`, `On battery:` and `Power source:` lines; doctor shows an
  `OK` `Power-source` row naming the source and the profile boot applies.
  Record: M8.
- [ ] F8.3 Turn on persistence with the ac hook:

  ```bash
  sudo legion-powerctl enable --reapply-on resume,ac
  ```

  Expect: `Reapply after firmware events: <events>.` reading `resume, ac`, and the enable
  line of F2.5.
  Record: M8.
- [ ] F8.4 Reboot on AC, then on battery (shut down, unplug, start):

  ```bash
  journalctl -b -u legion-powerctl.service --no-pager
  sudo legion-powerctl status
  ```

  Expect: on AC, `On AC power: applying AC_PROFILE '<name>'.`; on battery,
  `On battery: applying BATTERY_PROFILE '<name>'.`; never
  `Could not tell AC from battery`; `Live limits:` reads `in force (read back now)`.
  Record: M8.
- [ ] F8.5 With the ac hook on, plug and unplug the adapter:

  ```bash
  journalctl -b -u legion-powerctl-reapply@ac.service --no-pager
  sudo legion-powerctl status
  ```

  Expect: each change reapplies the profile for the new source, and `Power source:` follows.
  Record: M8.
- [ ] F8.6 Look at the GUI strip and listen to it with Orca.
  Expect: the boot cell is captioned `ON AC / ON BATTERY` and shows both names; Orca reads
  `On AC: <name>. On battery: <name>.`
  Record: M8.
- [ ] F8.7 Charge from a USB-C PD charger only, with the barrel adapter unplugged:

  ```bash
  grep . /sys/class/power_supply/*/type /sys/class/power_supply/*/online
  legion-powerctl status
  ```

  Expect: record which supply shows online and what `Power source:` reads.
  Record: M8.

## F9. Packaging extras

- [ ] F9.1 Validate the installed AppStream metainfo:

  ```bash
  appstreamcli validate --no-net /usr/share/metainfo/io.github.alexmacra.legion-powerctl.metainfo.xml
  ```

  Expect: the validation passes with no warning.
  Record: M9.
- [ ] F9.2 Open Discover in KDE and GNOME Software in GNOME and search for the app.
  Expect: `Legion Power Control` is listed as installed.
  Record: M9.

## F10. Report and clean up

Run this section last. If you are running the owner research checks in F11, finish them
first.

- [ ] F10.1 In the GUI, open **Checks** and press `Copy report`, then paste it into a file.
  Expect: the doctor's own output, prefixed with the tool versions.
  Record: M10.
- [ ] F10.2 Restore the daily setup: select and apply your daily profile, decide whether
  boot persistence and `AC_PROFILE`/`BATTERY_PROFILE` stay, put back the `quiet`
  description F1.6 changed if you care to, and delete the probe profiles:

  ```bash
  sudo legion-powerctl select <daily> --apply
  sudo legion-powerctl delete fw-probe
  sudo legion-powerctl delete gpu-probe
  sudo legion-powerctl delete gpu-over
  legion-powerctl status
  ```

  Expect: `Active profile:` is your daily profile, `Live limits:` (as root) reads
  `in force (read back now)`, and no `GPU limits set:` line remains unless your daily
  profile sets one.
  Record: M10.
- [ ] F10.3 Optional, your call: uninstall the package and check what it leaves:

  ```bash
  sudo pacman -R legion-powerctl
  ls /etc/legion-powerctl/ /etc/legion-powerctl/profiles.d/
  ```

  Expect: every edited configuration file is kept as `.pacsave`, as
  [Uninstalling](INSTALL.md#uninstalling) describes. Reinstall with F1.1 if you go on.
  Record: M10.
- [ ] F10.4 File the compatibility report with the form linked from the README, ticking the
  listing box if the machine may appear in [TESTED-MODELS.md](TESTED-MODELS.md). Publishing
  to the AUR or COPR ([packaging/README.md](../packaging/README.md)) is a separate decision
  and also yours.
  Expect: the report is filed by you; nothing here files or publishes it.
  Record: M10.

## F11. Owner research to confirm on this machine

These checks come from owner research that is not verified: most of it was observed on the
Intel twin (Legion Pro 7i Gen 10), which shares the chassis and cooling. Treat every claim
here as something to confirm or refute on this machine, never as a fact. Run each item
beside the section it names.

- [ ] F11.1 Record the BIOS version and date before any test, and again after every BIOS
  update, since updates have been reported to change thermal limits and fan behaviour:

  ```bash
  cat /sys/class/dmi/id/bios_version /sys/class/dmi/id/bios_date
  ```

  Expect: a new row in M11 for each BIOS seen.
  Record: M11.
- [ ] F11.2 Record the state of `nvidia-powerd`, then the GPU power under the same GPU load
  (the F5 game scene) with it stopped and running. Then put it back to the state you
  found: the last line starts it only if it was `active`, and stops it otherwise.

  ```bash
  found="$(systemctl is-active nvidia-powerd)"; echo "$found"
  systemctl is-enabled nvidia-powerd
  sudo systemctl stop nvidia-powerd
  nvidia-smi --query-gpu=power.draw,enforced.power.limit,clocks.gr,utilization.gpu --format=csv -l 5
  sudo systemctl start nvidia-powerd
  nvidia-smi --query-gpu=power.draw,enforced.power.limit,clocks.gr,utilization.gpu --format=csv -l 5
  if [ "$found" = active ]; then sudo systemctl start nvidia-powerd; else sudo systemctl stop nvidia-powerd; fi
  ```

  Expect: record both states and the power draw and enforced limit in each;
  `systemctl is-active nvidia-powerd` reads what it read first.
  Record: M11.
- [ ] F11.3 Under the same load, record GPU power and the game's FPS in each platform
  profile the machine offers, switched with Fn+Q. Note whether the BIOS offers a "Silent
  Performance Mode" or similar, and its effect when on. The research says that in the
  custom profile a GPU power setting above about 80 W selects a louder fan table. That
  setting is the firmware's own custom-mode GPU power value (set in Lenovo's tools or the
  BIOS), not this tool's `GPU_POWER_LIMIT`, which goes through `nvidia-smi -pl`. In
  custom, record both: the firmware GPU setting, and the `GPU_POWER_LIMIT` of the applied
  profile (`legion-powerctl show`), with the fan noise and which side of 80 W each is,
  both in the one M11 fan-noise row.

  ```bash
  cat /sys/firmware/acpi/platform_profile_choices
  cat /sys/firmware/acpi/platform_profile
  nvidia-smi --query-gpu=power.draw,enforced.power.limit,clocks.gr --format=csv -l 5
  ```

  Expect: one row per profile, with power, FPS and fan noise in your words.
  Record: M11.
- [ ] F11.4 Find which external ports are wired to the NVIDIA card, in hybrid and in
  dGPU-only mode:

  ```bash
  ls -l /sys/class/drm/
  grep . /sys/class/drm/card*-*/status
  legion-powerctl doctor
  ```

  Expect: for each connector, the card it belongs to, matched against the NVIDIA address
  in doctor's `GPU` row, and the `GPU-mode` row for each mode.
  Record: M11.
- [ ] F11.5 Check that Wi-Fi and Bluetooth still work after suspend and resume (the Intel
  twin reportedly drops Wi-Fi):

  ```bash
  nmcli radio
  nmcli -t -f TYPE,STATE device
  bluetoothctl show | grep -E 'Powered|PowerState'
  ```

  Expect: record only up or down, and connected or not, for Wi-Fi and Bluetooth after each
  resume of F7.4; never the controller address or a network name.
  Record: M11.
- [ ] F11.6 Check that both fans spin under the F5 CPU and GPU loads (one owner reported a
  stalled fan):

  ```bash
  grep . /sys/class/hwmon/hwmon*/name /sys/class/hwmon/hwmon*/fan*_input
  ```

  Expect: record each fan reading under load; a fan at zero while the other spins is a
  finding.
  Record: M11.
- [ ] F11.7 Under a sustained F5 load, compare the barrel charger with a USB-C charger:

  ```bash
  grep . /sys/class/power_supply/*/type /sys/class/power_supply/*/online
  sudo legion-powerctl status
  legion-powerbench sample --duration 600 --out charger-barrel.csv
  legion-powerbench sample --duration 600 --out charger-usbc.csv
  ```

  Expect: record whether `Live limits:` stays `in force (read back now)` on each charger,
  and any drop in package power, flicker or slowdown.
  Record: M11.

## F12. Platform rows in doctor

`doctor` now names what can hold the GPU back: `GPU-services`, `GPU-power-limit`,
`GPU-outputs`, and the `Platform-profile`, `BIOS`, `Charger` and `Fans` rows that
[Platform, BIOS, charger and fan rows in doctor](TROUBLESHOOTING.md#platform-bios-charger-and-fan-rows-in-doctor)
describes. Each item here puts a raw read beside the row, so the row is checked against
sysfs and the driver, not against itself. Where F11 already holds the raw read, the item
names it and adds only the comparison. Run this section beside F11, before F10. It only
reads: no `nvidia-smi` write, no sysfs write and no `systemctl` change.

- [ ] F12.1 Compare the platform profile with the `Platform-profile` row:

  ```bash
  grep -H . /sys/class/platform-profile/*/name /sys/class/platform-profile/*/profile /sys/class/platform-profile/*/choices
  cat /sys/firmware/acpi/platform_profile /sys/firmware/acpi/platform_profile_choices
  uname -r
  legion-powerctl doctor
  ```

  Expect: the row names the profile and choices of the handler named
  `lenovo-wmi-gamezone`, or of the legacy file when there is no such handler, and says
  which one it read. Record the kernel version beside it.
  Record: M12.
- [ ] F12.2 In each platform profile F11.3 visits, under its load, compare the driver's
  power limits with the `GPU-power-limit` row:

  ```bash
  nvidia-smi -q -d POWER
  legion-powerctl doctor
  ```

  Expect: the row's enforced and default limits are the ones `nvidia-smi` prints. Record
  whether the row WARNs in each profile and which cause it names. The power and FPS
  readings stay in F11.3.
  Record: M12.
- [ ] F12.3 With the `nvidia-powerd` states F11.2 found, compare them with the
  `GPU-services` row:

  ```bash
  systemctl is-enabled nvidia-powerd
  systemctl is-active nvidia-powerd
  legion-powerctl doctor
  ```

  Expect: the row quotes both states as `systemctl` prints them, and WARNs with
  `sudo systemctl enable --now nvidia-powerd` exactly when the unit is not installed, or
  installed but not both active and enabled.
  Record: M12.
- [ ] F12.4 On the barrel charger and on the USB-C charger of F11.7, compare the power
  supplies with the `Charger` row and `status --json`:

  ```bash
  grep -H . /sys/class/power_supply/*/type /sys/class/power_supply/*/online
  grep -H . /sys/class/power_supply/*/usb_type /sys/class/power_supply/*/voltage_now /sys/class/power_supply/*/current_now
  legion-powerctl doctor
  legion-powerctl status --json
  ```

  Expect: on the barrel the row is `OK` with the AC adapter; on USB-C it WARNs, and the
  watts in the row and in `platform.charger` are `voltage_now` times `current_now` of the
  online USB supply (microvolts times microamps), or `not reported` when `usb_type` has no
  bracketed `PD` mode. The sustained-load results stay in F11.7.
  Record: M12.
- [ ] F12.5 In hybrid and in dGPU-only mode, compare the connectors F11.4 found with the
  `GPU-outputs` row, and check that `status` leaves an asleep dGPU asleep. Take
  `<address>` from doctor's `GPU` row:

  ```bash
  ls -l /sys/class/drm/
  cat /sys/bus/pci/devices/<address>/power/runtime_status
  legion-powerctl status --json
  cat /sys/bus/pci/devices/<address>/power/runtime_status
  legion-powerctl doctor
  ```

  Expect: `platform.dgpu_outputs`, and the NVIDIA part of the row, list exactly the
  connectors whose card links to the NVIDIA address, with the states
  `grep . /sys/class/drm/card*-*/status` shows; the row also lists the other cards'
  connectors. When the first `runtime_status` reads `suspended`, the second reads it too.
  Record: M12.
- [ ] F12.6 At idle and under the F5 load of F11.6, compare the fan inputs with the `Fans`
  row:

  ```bash
  grep -H . /sys/class/hwmon/*/name
  grep -H . /sys/class/hwmon/*/fan*_input
  legion-powerctl doctor
  ```

  Expect: the row lists the same fans grouped by sensor name, with readings close to the
  raw ones (they are read moments apart), and WARNs only when `fan1` or `fan2` reads
  0 rpm while the other on the same chip spins above 1000 rpm. Record whether a third
  fan reads 0 rpm at idle; it is listed but never compared. The fan readings under load
  stay in F11.6.
  Record: M12.
- [ ] F12.7 After any apply (the boot apply counts), compare the BIOS that F11.1 records
  with what the apply stored and the `BIOS` row:

  ```bash
  cat /sys/class/dmi/id/bios_version /sys/class/dmi/id/bios_date
  grep BIOS_ /run/legion-powerctl/last-apply.env
  legion-powerctl doctor
  ```

  Expect: `BIOS_VERSION` and `BIOS_DATE` equal the DMI values, and the row reads
  `as recorded by the last apply`. After a BIOS update and reboot the record is of the
  new boot, so the row compares the new BIOS with itself; it reads
  `no apply in this boot has recorded it` until an apply runs.
  Record: M12.

## F13. AMD X3D map and preference

These items check assumptions the X3D support was built on; none of them is verified on
this machine, so treat each as a claim to confirm or refute. The CPU lists and L3 sizes
named here are the layout expected on a Ryzen 9 9955HX3D, an example to check, never a
fact: take your own from the `CCD-map` row. The mode changes only through a profile apply;
nothing here writes sysfs by hand. Run this section before F10, with `AC_PROFILE` and
`BATTERY_PROFILE` unset (F8.2) and the resume reapply off (F7.8). `<daily>` is your daily
profile, the boot profile, which sets no `X3D_MODE`; `<C>` and `<F>` are the first CPU of
the cache list and of the frequency list in the `CCD-map` row.

- [ ] F13.1 Check that the firmware exposes the device and that the driver binds:

  ```bash
  ls /sys/bus/acpi/devices/ | grep AMDI0101
  ls /sys/bus/platform/drivers/amd_x3d_vcache/
  uname -r
  legion-powerctl doctor
  ```

  Expect: an `AMDI0101:` entry in both lists, and an `OK` `X3D-mode` row reading
  `<mode>, the driver's current preference; the active profile leaves it untouched`.
  That mode is `<prior>` below. Without the device or the driver the row reads
  `not available: the amd_x3d_vcache driver is not bound (it needs kernel 6.13 or newer and firmware that exposes the AMDI0101 device); X3D_MODE would be skipped`,
  and F13.4 to F13.9 can only record that the key is skipped.
  Record: M13.
- [ ] F13.2 Compare the L3 topology with the `CCD-map` row. The first line shows which cache
  index reads level 3; if it is not `index3`, use its number in the second:

  ```bash
  grep -H . /sys/devices/system/cpu/cpu0/cache/index*/level
  grep -H . /sys/devices/system/cpu/cpu*/cache/index3/size /sys/devices/system/cpu/cpu*/cache/index3/shared_cpu_list
  lscpu -C
  cat /sys/devices/system/cpu/online /sys/devices/system/cpu/smt/active
  legion-powerctl doctor
  legion-powerctl status --json
  ```

  Expect: the row reads
  `cache CCD (<size> L3): CPUs <list>; frequency CCD (<size> L3): CPUs <list>`, with the
  lists the `shared_cpu_list` files print and the sizes the `size` files print (`K` divided
  by 1024 for MB), matching the L3 column of `lscpu -C`; `x3d.cache_cpus` and
  `x3d.frequency_cpus` in `status --json` are the same lists. The example to check is
  `0-7,16-23` sharing 96 MB and `8-15,24-31` sharing 32 MB. With SMT off or CPUs offline,
  the lists hold only the CPUs the kernel lists. When the row reads anything else, such as
  `no 3D V-Cache split; L3 groups: <groups>`, copy it as printed.
  Record: M13.
- [ ] F13.3 Read which CCD clocks higher, and the preferred-core rankings in the mode the
  driver holds now:

  ```bash
  cat /sys/devices/system/cpu/amd_pstate/status /sys/devices/system/cpu/amd_pstate/prefcore
  grep -H . /sys/devices/system/cpu/cpu<C>/cpufreq/cpuinfo_max_freq /sys/devices/system/cpu/cpu<F>/cpufreq/cpuinfo_max_freq
  grep -H . /sys/devices/system/cpu/cpu<C>/cpufreq/amd_pstate_prefcore_ranking /sys/devices/system/cpu/cpu<F>/cpufreq/amd_pstate_prefcore_ranking
  legion-powerctl status
  ```

  Expect: record each value and the mode at the end of the `X3D:` line. The label
  "frequency CCD" assumes `cpu<F>` has the higher `cpuinfo_max_freq`, and the mode is
  assumed to steer only through these rankings, so a missing file is a finding too.
  Record: M13.
- [ ] F13.4 Set `cache` through a probe profile with the limits of your daily profile, read
  it back, and repeat the F13.3 rankings. If F13.1 read `cache`, use
  `--x3d-mode frequency` and swap the two modes in what follows:

  ```bash
  legion-powerctl show <daily>
  sudo legion-powerctl configure x3d-probe --stapm W --slow W --fast W --temp C --x3d-mode cache --apply
  cat /sys/bus/platform/drivers/amd_x3d_vcache/AMDI0101:*/amd_x3d_mode
  legion-powerctl status
  legion-powerctl status --json
  grep -H . /sys/devices/system/cpu/cpu<C>/cpufreq/amd_pstate_prefcore_ranking /sys/devices/system/cpu/cpu<F>/cpufreq/amd_pstate_prefcore_ranking
  ```

  Expect: `AMD X3D mode: cache (the scheduler prefers the larger-L3 CCD)`, then
  `Profile 'x3d-probe' applied successfully.`; the attribute reads `cache`; the `X3D:`
  line ends `mode cache (set by legion-powerctl, was <prior>)`; `x3d.mode` is `cache` and
  `x3d.mode_set` is `{"mode":"cache","prior":"<prior>","set_at":"<time>"}`. Record
  whether the two rankings changed order against F13.3.
  Record: M13.
- [ ] F13.5 With `cache` still set, suspend and resume once:

  ```bash
  legion-powerctl status
  systemctl suspend
  # resume, then:
  cat /sys/bus/platform/drivers/amd_x3d_vcache/AMDI0101:*/amd_x3d_mode
  legion-powerctl status
  ```

  Expect: `Reapply on:      <events>` reading `off` before the suspend (with the reapply on,
  the resume applies the boot profile, which restores the mode, and the item says nothing
  about the driver). Record whether the attribute still reads `cache` after the resume, and
  whether the `X3D:` line still ends `mode cache (set by legion-powerctl, was <prior>)`.
  Record: M13.
- [ ] F13.6 Compare the SMU limits before and after a mode switch, restoring the mode by
  applying your daily profile:

  ```bash
  sudo legion-powerctl doctor
  sudo legion-powerctl apply <daily>
  cat /sys/bus/platform/drivers/amd_x3d_vcache/AMDI0101:*/amd_x3d_mode
  grep X3D_ /run/legion-powerctl/last-apply.env
  sudo legion-powerctl doctor
  ```

  Expect: the first doctor has a `WARN` `X3D-mode` row reading
  `cache is still set by an earlier apply; applying '<daily>' restores <prior>` and a
  `Limits` row reading `in force: <stapm>/<slow>/<fast> W, <temp> C`. The apply prints
  `AMD X3D mode restored to <prior>.`; the attribute reads `<prior>`; the record holds
  `X3D_MODE_APPLIED=restored`. The second doctor's `X3D-mode` row reads
  `<prior>, the driver's current preference; the active profile leaves it untouched`, and
  its `Limits` row the same figures as the first; any other difference between the two
  `Limits` rows is a finding.
  Record: M13.
- [ ] F13.7 Check that a reboot clears the record: set the mode again, reboot with your daily
  profile still the boot profile, and read again:

  ```bash
  sudo legion-powerctl apply x3d-probe
  ls /run/legion-powerctl/
  # reboot, then:
  ls /run/legion-powerctl/
  cat /sys/bus/platform/drivers/amd_x3d_vcache/AMDI0101:*/amd_x3d_mode
  legion-powerctl status --json
  ```

  Expect: `x3d-mode.env` is listed before the reboot and not after it, and `x3d.mode_set`
  is `null`. Record what the attribute reads after the reboot beside `<prior>`; the
  assumption is that the driver goes back to its module default at boot.
  Record: M13.
- [ ] F13.8 Check that the boot apply reaches the driver: make the probe the boot profile,
  enable boot persistence, reboot, and read:

  ```bash
  sudo legion-powerctl select x3d-probe
  sudo legion-powerctl enable
  # reboot, then:
  journalctl -b -u legion-powerctl.service --no-pager
  cat /sys/bus/platform/drivers/amd_x3d_vcache/AMDI0101:*/amd_x3d_mode
  grep X3D_ /run/legion-powerctl/last-apply.env
  ```

  Expect: the journal shows `Boot apply: profile 'x3d-probe'`, then
  `AMD X3D mode: cache (the scheduler prefers the larger-L3 CCD)` or
  `AMD X3D mode: cache (already set)`; the attribute reads `cache`; the record holds
  `X3D_MODE_APPLIED=yes`. If the journal instead shows
  `X3D_MODE=cache was skipped: the amd_x3d_vcache driver is not bound (it needs kernel 6.13 or newer and firmware that exposes the AMDI0101 device); the CPU limits still apply.`
  with `X3D_MODE_APPLIED=unsupported` while the attribute exists, the driver bound after
  the boot unit ran; copy the lines. Changing the boot unit's order is the owner's call,
  not part of this check.
  Record: M13.
- [ ] F13.9 Put boot back on your daily profile and delete the probe:

  ```bash
  sudo legion-powerctl select <daily> --apply
  sudo legion-powerctl delete x3d-probe
  legion-powerctl status
  ```

  Expect: `AMD X3D mode restored to <mode>.`, naming the mode F13.7 read after the reboot;
  `Active profile:` names your daily profile, and the `X3D:` line ends with that mode.
  If F13.8 printed `AMD X3D mode: cache (already set)`, the tool recorded nothing, so no
  restore line is printed and the `X3D:` line still ends with `mode cache`.
  Whether boot persistence stays is decided in F10.2.
  Record: M13.

## F14. Battery charge mode

These items check hardware assumptions the charge-mode support was built on; none of them is
verified on this machine, so treat each as a claim to confirm or refute. The tool takes the
first `Battery` supply whose `charge_types` lists `Long_Life` or cannot be read, else
ideapad_acpi's `conservation_mode`, else LenovoLegionLinux's `battery_conservation`;
`<file>` below is the one the `Charge-mode` row names. The only writes here are the tool's own `battery`
commands: never write these attributes by hand, never turn rapid charge on for a check,
and never touch `charge_behaviour`, a different control this tool neither reads nor writes.
Run this section before F10.

- [ ] F14.1 Find the controls the kernel exposes:

  ```bash
  uname -r
  ls /sys/class/power_supply/
  cat /sys/class/power_supply/BAT*/charge_types
  ls /sys/bus/platform/drivers/ideapad_acpi/ /sys/bus/platform/devices/legion/ /sys/bus/platform/drivers/legion/
  ```

  Expect: record each output; a directory `ls` cannot open is a finding, not a failure.
  The assumption to check is that the battery is `BAT0`, that `ideapad_acpi` lists a
  `VPC2004:` device, and that on kernel 6.19 or newer `charge_types` reads like
  `Fast [Standard] Long_Life`, with `Fast` only when the firmware supports rapid charge.
  If LenovoLegionLinux is loaded, record whether its attributes sit under
  `devices/legion/` or `drivers/legion/PNP0C09:00/`.
  Record: M14.
- [ ] F14.2 Read the charge mode as your own user, never with `sudo`, and compare it with
  the raw reads of F14.1:

  ```bash
  legion-powerctl battery status
  legion-powerctl doctor
  legion-powerctl status --json
  cat /sys/class/power_supply/BAT*/charge_types
  ```

  Expect: `battery status` prints `Charge control:  <control> (<file>)`,
  `Conservation:    <on|off>`, `Rapid charge:    <on|off|not exposed>` and
  `Configured:      not set; the firmware's setting is left alone`; the `OK` `Charge-mode`
  row reads
  `conservation <on|off>, rapid charge <on|off|not exposed> (<file>); BATTERY_CONSERVATION is not set, so the firmware's setting is left alone`;
  and the JSON `battery` object, right after `x3d`, holds the same `control`,
  `conservation` and `rapid_charge` with `"configured":null`. All of it matches the
  bracketed token of the raw read. `Conservation:    unreadable` as your own user means
  either that the attribute is not world-readable or that the kernel refused the read
  because the firmware reports conservation and rapid charge both on. Compare with
  `sudo cat <file>`: if it reads, record a permission problem; if it fails too, record
  both modes on. The last `cat` reads the same as in F14.1: a read changes nothing.
  Record: M14.
- [ ] F14.3 With rapid charge off, turn conservation on, then let the battery charge with the
  charger plugged in and read where charging stops:

  ```bash
  sudo legion-powerctl battery conservation on
  cat /sys/class/power_supply/BAT*/charge_types
  legion-powerctl battery status
  cat /sys/class/power_supply/BAT*/capacity /sys/class/power_supply/BAT*/status
  ```

  Expect:
  `Battery conservation is on; BATTERY_CONSERVATION=on in /etc/legion-powerctl/config.conf holds it at every boot apply.`,
  after
  `WARNING: Rapid charge cannot be read through <control>, so if the firmware had it on, the driver turns it off as conservation goes on.`
  when rapid charge is `not exposed` or `unreadable`; the tool then goes ahead. The raw read shows `[Long_Life]` (or `1`), and
  `battery status` shows `Conservation:    on` and
  `Configured:      BATTERY_CONSERVATION=on`. Record the capacity at which `status` stops
  reading `Charging`; no value is predicted.
  Record: M14.
- [ ] F14.4 Look for a deprecation line in the kernel log:

  ```bash
  sudo journalctl -k -b | grep -i -e conservation -e charge_types
  ```

  Expect: record every line, or none. The assumption is that only `conservation_mode`
  logs a deprecation warning on 6.17 or newer, and the tool never reads it while
  `charge_types` is present.
  Record: M14.
- [ ] F14.5 Check that conservation survives a reboot with the boot service enabled, then a
  suspend and resume. Run `sudo legion-powerctl enable` first if the first line does not
  print `enabled`:

  ```bash
  systemctl is-enabled legion-powerctl.service
  # reboot, then:
  journalctl -b -u legion-powerctl.service --no-pager
  cat /sys/class/power_supply/BAT*/charge_types
  systemctl suspend
  # resume, then:
  cat /sys/class/power_supply/BAT*/charge_types
  legion-powerctl doctor
  ```

  Expect: the boot journal shows `Battery conservation is already on (BATTERY_CONSERVATION).`
  when the firmware kept it, or `Battery conservation set to on (BATTERY_CONSERVATION).`
  when the tool had to write it; record which. Both raw reads show `[Long_Life]` (or `1`)
  and the `Charge-mode` row is `OK` and ends `BATTERY_CONSERVATION=on holds`.
  Record: M14.
- [ ] F14.6 Remove the key, then reboot and read what the firmware keeps on its own:

  ```bash
  sudo legion-powerctl battery conservation unset
  # reboot, then:
  cat /sys/class/power_supply/BAT*/charge_types
  journalctl -b -u legion-powerctl.service --no-pager
  ```

  Expect:
  `Removed BATTERY_CONSERVATION from /etc/legion-powerctl/config.conf; the battery charge mode stays as it is and boot leaves it alone.`
  The boot journal has no `Battery conservation` line. Record the raw read after the
  reboot: whether the firmware kept conservation on without the tool.
  Record: M14.
- [ ] F14.7 Only if the F14.2 `Charge-mode` row already showed `rapid charge on`, check the
  refusal. Do not turn rapid charge on for this check; otherwise record "not run":

  ```bash
  cat /sys/class/power_supply/BAT*/charge_types
  sudo legion-powerctl battery conservation on
  cat /sys/class/power_supply/BAT*/charge_types
  ```

  Expect:
  `ERROR: Rapid charge is on, and turning conservation on would turn it off. legion-powerctl never turns rapid charge off; turn it off first, then run this again. BATTERY_CONSERVATION was not changed.`
  with exit status 1, and the two raw reads are the same.
  Record: M14.
- [ ] F14.8 Turn conservation off, then remove the key so boot leaves the firmware alone
  again:

  ```bash
  cat /sys/class/power_supply/BAT*/charge_types
  sudo legion-powerctl battery conservation off
  cat /sys/class/power_supply/BAT*/charge_types
  sudo legion-powerctl battery conservation unset
  ```

  Expect: `Battery conservation is off; BATTERY_CONSERVATION=off in /etc/legion-powerctl/config.conf holds it at every boot apply.`,
  or `Battery conservation is already off.` first when F14.6 left it off. The second raw
  read shows `[Standard]` (or `0`), and rapid charge reads as it did before the command.
  Record: M14.
- [ ] F14.9 Only if LenovoLegionLinux is loaded, compare its attributes with what the tool
  reports; otherwise record "not run":

  ```bash
  cat /sys/bus/platform/devices/legion/battery_conservation /sys/bus/platform/devices/legion/rapidcharge
  cat /sys/bus/platform/drivers/legion/PNP0C09:00/battery_conservation /sys/bus/platform/drivers/legion/PNP0C09:00/rapidcharge
  legion-powerctl doctor
  legion-powerctl status --json
  ```

  Expect: record which file the `Charge-mode` row names and which `control` the JSON
  `battery` object names; `rapid_charge` there matches `rapidcharge` (`1` is `on`). Only
  one of the two `cat` lines finds the files.
  Record: M14.
