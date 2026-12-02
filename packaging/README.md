# Packaging

Notes for preparing the Arch (AUR) and Fedora (COPR) packages. Everything here is
preparation: nothing has been published, tagged or uploaded. Each step marked
**Owner gate** is a publishing action that only the project owner takes, and none of them
is automated.

| Path | What it is |
|---|---|
| `arch/PKGBUILD`, `arch/legion-powerctl.install` | The Arch package. `./install.sh` and CI build it from a local `make dist` tarball. |
| `rpm/legion-powerctl.spec` | The Fedora package. CI builds it in `fedora:latest` and runs `rpmlint`; it has not been installed on Fedora hardware. |
| `rpm/legion-powerctl.rpmlintrc` | The rpmlint findings that are intended, each with its reason. Pass it with `rpmlint -r`. |
| `polkit/io.github.alexmacra.legion-powerctl.policy` | The polkit actions, installed by `make install-files`. |
| `../desktop/io.github.alexmacra.legion-powerctl.metainfo.xml` | The AppStream metainfo, validated by `make lint-metainfo` and installed to `/usr/share/metainfo`. |

This file is not installed: `DOCDIR` takes only `docs/*.md`.

## The release tarball

Both packages build from the same source: the `make dist` tarball, which unpacks to
`legion-powerctl-<version>/`. GitHub's own tag archive unpacks to
`ryzen-legion-powerctl-<version>/` instead, which neither `package()` in the PKGBUILD nor
`%autosetup` in the spec expects, so it is not used.

1. Finish the version bump below and merge it.
2. **Owner gate:** tag the merged commit `v<version>` and push the tag.
3. From a clean checkout of that tag, run `make dist`. It packs the committed `HEAD`, so
   uncommitted edits are never in it.
4. **Owner gate:** create the GitHub release for `v<version>` and upload
   `dist/legion-powerctl-<version>.tar.gz` as a release asset. Its URL is
   `https://github.com/alex-macra/ryzen-legion-powerctl/releases/download/v<version>/legion-powerctl-<version>.tar.gz`,
   which is what the PKGBUILD comment and the spec's `Source0` name.

## AUR

The live `source=` in `arch/PKGBUILD` is the local tarball, with `sha256sums=('SKIP')`, so
CI and `./install.sh` keep working before any release exists. For a submission, in a copy
of `arch/`:

1. Replace `source=` with the commented release-asset line, then run `updpkgsums` so
   `sha256sums` holds the real checksum. `SKIP` must not reach the AUR.
2. Reset `pkgrel=1` for each new `pkgver`; raise it only for a packaging-only change.
3. `makepkg --printsrcinfo > .SRCINFO`, again after every PKGBUILD change.
4. `namcap PKGBUILD`, then `namcap` on the built `legion-powerctl-*.pkg.tar.zst`.
5. Build in a clean chroot. `ryzenadj` is itself an AUR package, so build it first and
   preinstall it:
   `makechrootpkg -c -r "$CHROOT" -I /path/to/ryzenadj-*.pkg.tar.zst`.
6. The AUR repository carries exactly `PKGBUILD`, `.SRCINFO` and
   `legion-powerctl.install`.
7. Read the current
   [AUR submission guidelines](https://wiki.archlinux.org/title/AUR_submission_guidelines)
   before the first push; they change.
8. **Owner gate:** claim the `legion-powerctl` name on the AUR and push to
   `ssh://aur@aur.archlinux.org/legion-powerctl.git`.

## COPR

`rpm/legion-powerctl.spec` declares no dependency on `ryzenadj` or on NVIDIA:

- Fedora has no `ryzenadj` package. Users build RyzenAdj from source into
  `/usr/local/bin`, the only place besides `/usr/bin` that the CLI trusts a root-owned
  `ryzenadj` from, as `install.sh` already tells non-Arch users.
- `nvidia-smi` comes from RPM Fusion's NVIDIA driver packages on Fedora, so the GPU keys
  stay optional and need nothing from this package.
- Fedora kernels tie kernel lockdown to Secure Boot, and lockdown blocks RyzenAdj's
  `/dev/mem` fallback. See
  [Requirements in detail](../docs/INSTALL.md#requirements-in-detail).

Its scriptlets never run `legion-powerctl` and enable nothing; a fresh install boots
`balanced` because `%install` rewrites the packaged `config.conf`, which is
`%config(noreplace)`.

1. Build the source RPM from the release tarball:
   ```bash
   rpmbuild -bs --define "_sourcedir <dist>" packaging/rpm/legion-powerctl.spec
   ```
   where `<dist>` holds `legion-powerctl-<version>.tar.gz`. Build the binary RPM locally
   with `rpmbuild -ba` the same way, and run
   `rpmlint -r packaging/rpm/legion-powerctl.rpmlintrc` on the spec and both RPMs.
2. **Owner gate:** create the COPR project and choose its chroots, for example
   `fedora-<release>-x86_64` for each supported Fedora release. The package is `noarch`,
   so one architecture per release is enough.
3. **Owner gate:** `copr-cli build <project> legion-powerctl-<version>-1.*.src.rpm`.
4. Before announcing it, install the COPR build on a Fedora machine with a supported CPU
   and run `legion-powerctl doctor`. No Fedora install has been tested on hardware yet.

## Version bump checklist

One version lives in eight places, and `make verify-versions` fails until they agree:

- `readonly VERSION=` in `bin/legion-powerctl`
- `pkgver=` in `arch/PKGBUILD` (and `pkgrel=1`)
- a `## <version> - <date>` heading in `CHANGELOG.md`
- `__version__` in `gui/legion_powerctl_gui/__init__.py`
- `readonly VERSION=` in `tools/legion-powerbench`
- the `.TH` line of `man/legion-powerctl.8`
- `Version:` in `rpm/legion-powerctl.spec`, with `Release: 1%{?dist}` and a new
  `%changelog` entry at the top
- a new first `<release version="<version>" date="<date>"/>` in the metainfo, the same
  date as the CHANGELOG heading

Then run `make verify-versions` and `make check`.

## The screenshot URL

The metainfo screenshot points at `docs/design/gui-main-window.png` on `main`, because no
tag exists yet. Once one does, switch it to the tag
(`https://raw.githubusercontent.com/alex-macra/ryzen-legion-powerctl/v<version>/docs/design/gui-main-window.png`),
so a software centre shows the window of the version it installs. That URL policy is the
owner's decision.
