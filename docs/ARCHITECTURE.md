# Architecture

## Components

- `/usr/bin/legion-powerctl`: validation, profile management, hardware writes, and diagnostics
- `/etc/legion-powerctl/config.conf`: selected boot profile, optional `AC_PROFILE` and `BATTERY_PROFILE` that an apply without a PROFILE picks by the mains adapter under `/sys/class/power_supply`, `REAPPLY_ON`, and `BATTERY_CONSERVATION`, which `battery conservation` sets and an apply without a PROFILE holds
- `/etc/legion-powerctl/profiles.d/*.conf`: user-editable profiles
- `/usr/lib/systemd/system/legion-powerctl.service`: one-shot boot application
- `/usr/lib/systemd/system/legion-powerctl-reapply@.service`: one-shot reapply of the boot profile after an event, `apply --event %i`, with the boot unit's hardening; only its `resume` instance is ever enabled, into the four sleep targets
- `/usr/lib/udev/rules.d/85-legion-powerctl.rules`: starts `legion-powerctl-reapply@ac.service` with `systemctl --no-block` on a `change` of a `Mains` power supply, and nothing else
- `/run/legion-powerctl/last-apply.env`: volatile record of the most recent successful application, including the DMI BIOS version and date at that apply (`BIOS_VERSION`, `BIOS_DATE`), which `doctor` compares within the boot
- `/run/legion-powerctl/live-limits.env`: what the last root `status` read back from the SMU for that apply - in force, reverted, not in force or partly read - so an unprivileged `status`, and so the GUI, can report it while it belongs to the current apply; written only into an existing state directory
- `/run/legion-powerctl/power-v2.lock`: the power-operation lock, mode 0600 and never unlinked; an older version's `power.lock` is ignored
- `/run/legion-powerctl/smu-written`: the boot ID, written before an apply's first power write; a baseline capture is refused while it names the current boot
- `/var/lib/legion-powerctl/stock-limits.env`: the firmware's own SMU limits, captured once before the first apply overwrote them, and only when all four read back as numbers
- `/usr/bin/legion-powerbench`: the measurement harness. Separate binary, unprivileged, no state of its own
- `/usr/bin/legion-powerctl-gui`: PySide6 launcher; sets `PYTHONSAFEPATH` and `cd /` before importing anything
- `/usr/share/legion-powerctl/gui/legion_powerctl_gui/`: the Qt Widgets application, a flat package
- `/usr/share/polkit-1/actions/io.github.alexmacra.legion-powerctl.policy`: the two-tier authorisation rules the GUI's `pkexec` calls are matched against
- `/usr/share/metainfo/io.github.alexmacra.legion-powerctl.metainfo.xml`: the AppStream component that lets software centres list the GUI; it launches `legion-powerctl.desktop` and is validated by `make lint-metainfo`

The GUI never runs as root. It shells out to the same `/usr/bin/legion-powerctl`
through `pkexec`, reads `status --json`, and parses `doctor` output; it holds no
second implementation of the limits or of the profile format.

`legion-powerbench` is a separate binary for the same reason the CLI is one file: the
polkit policy pins `exec.path` to `/usr/bin/legion-powerctl`, so folding a long-running,
load-generating subcommand into it would widen what a retained `auth_admin_keep` grant
can reach. The harness samples sysfs and `nvidia-smi` unprivileged and shells out to the
CLI for every change, so it holds no second implementation either. It reads GPU state and
writes none: the only GPU writes are the CLI's own, a profile's optional power limit and
clock cap through `nvidia-smi`, within the range the driver reports; see [WHY.md](WHY.md).

## Inside bin/legion-powerctl

One file, by design: the polkit policy pins `exec.path` to the executable and not
to anything it might source, so runtime-sourced library files would hand root a
path-resolution surface the pin does not cover. Four packaging paths also rely on
the CLI being one copyable file. Instead of directories, the file is divided by
`# --- Name ---` banners, in this order:

| Section | What lives there |
| --- | --- |
| Constants | paths, guardrail bounds, and every `LEGION_POWERCTL_*` test override |
| The profile schema | `PROFILE_KEYS`, its reset defaults, `configure`'s flag map, the three enums |
| Output helpers | `info`/`success`/`warn`/`die` |
| Usage | the help text |
| Value predicates | `require_root`, `in_list`, `trim`, `is_uint`, name and description rules |
| External binaries | resolving `ryzenadj` (newest root-owned binary in `/usr/local/bin` or `/usr/bin` wins), `powerprofilesctl`, `systemctl`, `nvidia-smi` |
| Configuration and profile loading | `load_global_config`, `load_profile`, `try_load_profile` |
| Validation | `validate_profile` and the frequency rules |
| Writing configuration and profiles | `write_global_config`, `write_profile`, `print_profile` |
| Hardware application | `run_or_print`, `write_sysfs`, and the `apply_*` steps, with `apply_gpu` last; `apply_battery_conservation` runs before the profile loads and validates and before the RyzenAdj preflight, and only for an apply that took the boot profile from `config.conf` |
| Commands: profiles | `apply`, `configure`, `wizard`, `select`, `list`, `show`, `delete` |
| Status | `collect_status` and the text, JSON and Waybar renderers |
| Doctor | the diagnostic checks and DMI, lockdown and Secure Boot probes |
| Commands: the boot service | `enable`, `disable`, `restore-frequency` |
| Dispatch | `main` |

Every change to the machine passes through `run_or_print` or `write_sysfs`, or for the
GPU through `apply_gpu`, which prints its own dry run before any `nvidia-smi` call, so a
dry run has exactly three places to intercept; a command with no dry run of its own
refuses `LEGION_POWERCTL_DRY_RUN=1` instead. Every file the CLI keeps goes through
`atomic_write`, which renames a temporary file over the target and refuses a symlink.
The profile schema is a table rather than four parallel lists, because the reset, the
key dispatch, the file that gets written and the runtime record all have to agree about
what a profile contains.

## Inside the GUI package

`gui/legion_powerctl_gui/` is flat. There is no build backend - `pyproject.toml`
configures ruff and nothing else - and the Makefile installs the package by
globbing `*.py`, which is also how the PKGBUILD installs it, through `make
install`. Anything in a subdirectory would import from a checkout and then
silently not ship. `gui/tests/test_package_shape.py` holds that rule, and the
length ceiling below.

| Module | What lives there |
| --- | --- |
| `__main__.py` | the entry point: builds the application and shows the window |
| `app.py` | the window: assembles the panels, runs the poll, and arbitrates whether a click on the sidebar may change the editor |
| `actions.py` | every privileged argv the GUI builds - the seven subcommands that reach `pkexec`: `configure`, `select`, `apply` (Go back), `delete`, `enable`, `disable` and `repair` - and what each exit code means |
| `goback.py` | the Go back offer as data: which profile was displaced, which boot profile to restore, the order of the steps that undo an apply, and the `Steps` hooks a privileged run fires in order. Builds no argv and has no Qt |
| `editor.py` | the form for one profile - reads and writes the widgets, validates, and shows an unreadable profile without arming anything |
| `editor_column.py` | the frame around the form: the profile's title above the scrolling cards, and the problems callout and `Apply now` below them, so neither scrolls away |
| `advanced.py` | the collapsed disclosure holding boost, EPP, the frequency range and the two optional NVIDIA GPU limits, with the caption that says what the driver allows |
| `envelope.py` | the power instrument: three linked stops on one track, and the temperature ceiling |
| `tiles.py` | one limit's figure: the frameless spin box in the strip's face, its delta against what runs, its caption and tier swatch |
| `fields.py` | the widget vocabulary the editor is built from - cards, scale labels, combo boxes, the title aside |
| `flow.py` | a wrapping layout, because Qt ships none |
| `sidebar.py` | the profile list, including rows for profiles that have never been written |
| `profile_delegate.py` | how one profile row is painted: the running rail, the boot pin, and the pin's hit test |
| `header.py` | the status strip: what is running now, what applies at boot, the boot-service switch and the checks badge |
| `strip_widgets.py` | the strip's painted pieces: the switch, the dotted badge and the dot icon |
| `runstate.py` | `last_apply` read as a state, with the GPU facts and the clock cap legion-powerctl recorded setting, the deltas that decide whether an apply raises limits (CPU only), and the service badge. No Qt |
| `gpu.py` | the NVIDIA GPU as `status --json` reports it: the facts, the profile values and their problems, the editor caption, and the line the strip's tooltip and spoken text add. Runs nothing, imports neither Qt nor `model` |
| `dialogs.py` | the modal surfaces: the checks dialog, every confirmation, and profile naming |
| `checks_view.py` | the checks dialog's rows, its summary line, and the report it copies |
| `reports.py` | the status line and its transient messages |
| `runner.py` | every child process, and the promise that none outlives the window |
| `model.py` | the CLI's data contract: profile shape, enumerations, validators, and the `status --json` and `doctor` parsers. No Qt |
| `scheme.py` | the Legion light and dark palettes, the only colour literals in the package, and following the desktop between them |
| `theme.py` | colour maths: every colour derived from the running palette and fitted to its contrast floor, and the font roles |
| `styles.py` | the stylesheets, each written from the palette it is handed |
| `a11y.py` | announcing a message, labelling the control pairs `QFormLayout` cannot, and the focus ring a frameless scroll area lacks |

`actions.py` is the seam the split was chosen around: polkit pins `exec.path` to
the CLI and `exec.argv1` to the subcommand, so what that one file is able to
construct is the whole of the GUI's privileged surface. Two tests hold that: no
other module may build a privileged command, and every subcommand this one sends
must have a polkit action pinning it.

Every module is under 300 lines except `model.py`, which is deliberately not split
- the exemption, its own ceiling and the reason for both are written down in the
test that would otherwise fail, rather than repeated here where nothing checks them. Only `app.py` knows about more than one panel; the panels reach it
through signals. `actions.py` is the exception: it holds the window to parent its
modal dialogs to, the runner it sends every command through, and the editor and
sidebar because those are what it acts on.

## Apply sequence

1. Parse and validate the selected profile without evaluating shell code.
2. Ask `powerprofilesctl` to select the requested Linux profile, unless unchanged.
3. Invoke RyzenAdj with STAPM, slow PPT, fast PPT, and Tctl values.
4. Apply optional boost control.
5. Apply optional CPUFreq range changes after boost, so `stock` can use the
   hardware maximum exposed for the selected boost state.
6. Apply the optional EPP preference.
7. Apply the optional AMD X3D cache or frequency preference, recording in
   `/run/legion-powerctl/x3d-mode.env` what it set, so that a later profile restores
   only that.
8. Record a small runtime status file after success.

An apply without a PROFILE (boot, an event, or a plain `apply`) first holds
`BATTERY_CONSERVATION`, when `config.conf` sets it, through the one charge-mode attribute the
battery driver offers. A problem there is a warning and never changes the apply's result.
This runs under the power-operation lock but before step 1: before the boot profile is
loaded and validated and before the RyzenAdj preflight. So when the boot profile is broken
or RyzenAdj is missing, the charge mode is still written and the apply then fails. The
order is deliberate: conservation is a machine-wide setting from `config.conf`, independent
of the profile, so a profile that cannot be applied does not stop it being held.

The power-profile request is nonfatal because desktop implementations differ. Missing RyzenAdj is fatal because the central power limits cannot be applied without it.

## Persistence model

RyzenAdj writes volatile hardware state. Persistence is implemented by reapplying the selected profile once during startup through a systemd `Type=oneshot` unit. No timer is installed.

An owner can opt in to one more apply after each resume and each AC adapter change with
`enable --reapply-on resume,ac`, which sets `REAPPLY_ON=` in `config.conf`. Both triggers
are installed and inert: systemd starts the `resume` instance of the reapply template after
a sleep target, udev starts its `ac` instance, and `apply --event` decides at event time,
applying nothing unless `REAPPLY_ON` names the event and the boot unit is `enabled`. The
event apply is the boot apply, through the same boot profile lookup (by power source when
`AC_PROFILE` or `BATTERY_PROFILE` is set) and fallbacks;
it differs only in its info line, `TRIGGER=` in the record and a 30 s wait for the power
lock, so a resume and an AC change that arrive together run one after the other. Every
other command still refuses a held lock at once. There is no daemon, delay, retry or poll.

## Security model

- System-changing commands require root.
- Profile names are restricted to a safe filename character set.
- Profile files are parsed as data; they are not sourced as shell scripts.
- Unknown keys and malformed values are rejected. A key read from a profile is
  assigned indirectly, so the `PROFILE_KEYS` allowlist is load-bearing: it is the
  only thing stopping a hand-edited profile from naming any variable in the shell.
- The installer does not automatically remove an ambiguous Pacman lock.
- The tool does not execute arbitrary extra RyzenAdj arguments from configuration.

## Scope boundaries

The project intentionally avoids fan EC writes, GPU limits outside the NVIDIA driver's own interface and reported range, GPU voltage or clock offsets, Lenovo cTGP/PPAB writes, persistence-mode changes, CPU voltage offsets, VBIOS changes, rapid-charge writes, custom charge thresholds, and automatic periodic enforcement. Those features have different risk and support characteristics and should not be hidden behind a generic CPU-limit profile.
