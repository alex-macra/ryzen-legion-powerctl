# SPDX-License-Identifier: MIT
#
# Prepared for Fedora and COPR, not published and not tested on Fedora hardware.
# Source0 is the 'make dist' tarball the owner uploads as a release asset at v<version>;
# see packaging/README.md. A local build places that tarball in SOURCES first.
Name:           legion-powerctl
Version:        0.3.0
Release:        1%{?dist}
Summary:        Ryzen CPU power and thermal limits for Lenovo Legion laptops
License:        MIT
URL:            https://github.com/alex-macra/ryzen-legion-powerctl
Source0:        %{url}/releases/download/v%{version}/%{name}-%{version}.tar.gz
BuildArch:      noarch

BuildRequires:  make
BuildRequires:  systemd-rpm-macros
BuildRequires:  desktop-file-utils
BuildRequires:  /usr/bin/appstreamcli

Requires:       bash
Requires:       /usr/bin/flock
Requires:       /usr/bin/setsid
Requires:       python3
Requires:       hicolor-icon-theme
%{?systemd_requires}
# RyzenAdj is not in Fedora: build it from source into /usr/local/bin. NVIDIA's
# nvidia-smi comes from RPM Fusion, so neither is a dependency here.
Recommends:     polkit
Recommends:     python3-pyside6
Suggests:       power-profiles-daemon

%description
legion-powerctl applies AMD Ryzen CPU power and thermal limits (STAPM, slow
and fast PPT, Tctl) on Lenovo Legion laptops through RyzenAdj, from plain
profile files, once or at every boot. A profile can also cap an NVIDIA GPU
power limit and graphics clock, set only through the NVIDIA driver's own tool
and only within the range the driver reports, and choose the cache or
frequency preference of an AMD X3D CPU. The battery conservation mode can be
held at every boot, written only through the battery driver's own attribute.
It does not lower voltages, overclock, flash a VBIOS or write Lenovo EC fan
tables. It also ships an optional Qt control panel and a measurement harness
that shows which limit is binding.

RyzenAdj writes low-level CPU power values; start conservatively. Legion is a
trademark of Lenovo; this project is not affiliated with Lenovo or AMD.

%prep
%autosetup

%build

%install
%make_install PREFIX=%{_prefix} SYSCONFDIR=%{_sysconfdir} \
    SYSTEMDUNITDIR=%{_unitdir} UDEVRULESDIR=%{_udevrulesdir} DOCDIR=%{_pkgdocdir}
# A fresh install boots balanced, as the script and Arch installs do; the
# shipped file points at balanced-plus. config.conf is noreplace, so an edited
# one survives every upgrade.
sed -i 's/^ACTIVE_PROFILE=.*/ACTIVE_PROFILE=balanced/' \
    %{buildroot}%{_sysconfdir}/legion-powerctl/config.conf
grep -qx 'ACTIVE_PROFILE=balanced' %{buildroot}%{_sysconfdir}/legion-powerctl/config.conf

%check
desktop-file-validate %{buildroot}%{_datadir}/applications/legion-powerctl.desktop
appstreamcli validate --no-net \
    %{buildroot}%{_metainfodir}/io.github.alexmacra.legion-powerctl.metainfo.xml

# The scriptlets never run legion-powerctl and enable nothing: presets leave the
# service disabled, and only 'legion-powerctl enable' turns boot persistence on.
%post
%systemd_post legion-powerctl.service

%preun
%systemd_preun legion-powerctl.service legion-powerctl-reapply@resume.service

%postun
%systemd_postun legion-powerctl.service

%files
%license LICENSE
%{_bindir}/legion-powerctl
%{_bindir}/legion-powerctl-gui
%{_bindir}/legion-powerbench
%dir %{_sysconfdir}/legion-powerctl
%dir %{_sysconfdir}/legion-powerctl/profiles.d
%config(noreplace) %{_sysconfdir}/legion-powerctl/config.conf
%config(noreplace) %{_sysconfdir}/legion-powerctl/profiles.d/*.conf
%{_unitdir}/legion-powerctl.service
%{_unitdir}/legion-powerctl-reapply@.service
%{_udevrulesdir}/85-legion-powerctl.rules
%{_datadir}/legion-powerctl/
%{_pkgdocdir}/
%{_mandir}/man8/legion-powerctl.8*
%{_datadir}/bash-completion/completions/legion-powerctl
%{_datadir}/fish/vendor_completions.d/legion-powerctl.fish
%{_datadir}/applications/legion-powerctl.desktop
%{_metainfodir}/io.github.alexmacra.legion-powerctl.metainfo.xml
%{_datadir}/icons/hicolor/scalable/apps/legion-powerctl.svg
%{_datadir}/icons/hicolor/symbolic/apps/legion-powerctl-symbolic.svg
# polkit is only recommended, so its actions directory is co-owned.
%dir %{_datadir}/polkit-1
%dir %{_datadir}/polkit-1/actions
%{_datadir}/polkit-1/actions/io.github.alexmacra.legion-powerctl.policy

%changelog
* Fri Aug 14 2026 Alex Macra <mail at alexmacra dot com> - 0.3.0-1
- First release; see CHANGELOG.md for what it contains.
