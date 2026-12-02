# Contributing

Contributions are welcome, especially compatibility reports from additional Lenovo Legion AMD models.

Before opening a pull request:

```bash
make check-strict
```

`make check-strict` refuses to run until ShellCheck, fish, ruff and PySide6 are
installed, then runs everything CI runs - including the end-to-end tier, which
needs an X server, a session bus, an accessibility bus and a window manager.
`make test-e2e` names what is missing and stops; on a machine without the stack,
`make test-e2e-podman` builds it in a container instead.

`make check` is the same set with the missing tools skipped, which is fine while
you work but will not tell you whether CI passes: without PySide6 the offscreen
GUI tests skip themselves, report `OK` and exit 0.

Both targets end with a `Gate summary` block: the commit, the machine, the tool
versions, one `SKIPPED:` line for each gate, test tier or suite case that did
not run, and the result. A refused `make check-strict` runs nothing and prints
none, and neither does a run that was interrupted. Wherever you state a gate
result - a pull request, an issue, a review - paste that block with it. A
skipped gate is not a pass: `PASSED WITH 3 SKIPS` means three things were not
checked on that machine.

On Arch/CachyOS: `sudo pacman -S shellcheck fish ruff pyside6`, and for the
end-to-end tier `sudo pacman -S xorg-server-xvfb xorg-xprop xorg-xdpyinfo xdotool
openbox at-spi2-core python-atspi`.

Please keep these design constraints:

- Profiles must remain plain data, not sourced shell code.
- No repeating timer or resident daemon by default.
- New low-level controls must be opt-in and documented.
- Avoid unofficial EC, VBIOS, or voltage manipulation in this repository.
- Error messages should state what changed, what did not, and how to recover.

File a hardware report with the
[compatibility report form](https://github.com/alex-macra/ryzen-legion-powerctl/issues/new?template=compatibility-report.yml).
It asks for the laptop model, CPU, GPU, distribution and kernel, the legion-powerctl and
RyzenAdj versions, the profile, `legion-powerctl doctor` output, and whether the settings
survived boot, suspend, Fn+Q changes and AC transitions. Tick **Listing** if the report may
be added to [docs/TESTED-MODELS.md](docs/TESTED-MODELS.md); the table's columns are the
form's fields.
