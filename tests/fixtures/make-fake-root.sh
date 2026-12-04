#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -Eeuo pipefail
fi

if (( EUID == 0 )); then
    printf 'make-fake-root.sh: refusing to run as root. The CLI ignores every test override as root, so it would act on this machine instead of the fake one.\n' >&2
    exit 1
fi

FAKE_ROOT="${1:?usage: make-fake-root.sh ROOTDIR}"
FIXTURE_REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"

ETC="$FAKE_ROOT/etc/legion-powerctl"
PROFILES="$ETC/profiles.d"
STATE="$FAKE_ROOT/run/legion-powerctl"
LIB="$FAKE_ROOT/var/lib/legion-powerctl"
SYSFS="$FAKE_ROOT/sys/devices/system/cpu"
DMI="$FAKE_ROOT/sys/class/dmi/id"
EFIVARS="$FAKE_ROOT/sys/firmware/efi/efivars"
MODULES="$FAKE_ROOT/sys/module"
FAKEBIN="$FAKE_ROOT/bin"
DEV="$FAKE_ROOT/dev"
CPUINFO="$FAKE_ROOT/cpuinfo"
LOCKDOWN="$FAKE_ROOT/lockdown"
SMU_SYSFS_DIR="$FAKE_ROOT/sys/kernel/ryzen_smu_drv"
DEV_MEM="$DEV/mem"
LOG="$FAKE_ROOT/commands.log"
RYZENADJ_STATE="$FAKE_ROOT/ryzenadj-limits"
HWMON="$FAKE_ROOT/sys/class/hwmon"
POWER_SUPPLY="$FAKE_ROOT/sys/class/power_supply"
USBC_SUPPLY="$POWER_SUPPLY/ucsi-source-psy-USBC000:001"
ACPI_PLATFORM_PROFILE="$FAKE_ROOT/sys/firmware/acpi/platform_profile"
PLATFORM_PROFILES="$FAKE_ROOT/sys/class/platform-profile"
PCI_DEVICES="$FAKE_ROOT/sys/bus/pci/devices"
GPU_PCI="$PCI_DEVICES/0000:01:00.0"
IGPU_PCI="$PCI_DEVICES/0000:06:00.0"
DRM="$FAKE_ROOT/sys/class/drm"
FW_ATTRS="$FAKE_ROOT/sys/class/firmware-attributes"
PLATFORM_BUS="$FAKE_ROOT/sys/bus/platform"
X3D_DRIVER="$PLATFORM_BUS/drivers/amd_x3d_vcache"
X3D_ATTR="$FAKE_ROOT/sys/devices/platform/AMDI0101:00/amd_x3d_mode"
FAKE_EXTRA_POLICIES="${LEGION_FAKE_EXTRA_POLICIES:-0}"
FAKE_BOOST_SHAPE="${LEGION_FAKE_BOOST_SHAPE:-amd-pstate-611}"

mkdir -p "$PROFILES" "$STATE" "$SYSFS/cpufreq/policy0" "$DMI" "$EFIVARS" "$MODULES" \
    "$FAKEBIN" "$DEV" "$HWMON/hwmon0" "$HWMON/hwmon1" "$POWER_SUPPLY/BAT0" "$POWER_SUPPLY/ADP0" \
    "$USBC_SUPPLY" "${ACPI_PLATFORM_PROFILE%/*}" "$PLATFORM_PROFILES/platform-profile-0" \
    "$PLATFORM_BUS"
: > "$LOG"

cp "$FIXTURE_REPO/profiles/balanced-plus.conf" "$PROFILES/balanced-plus.conf"
cp "$FIXTURE_REPO/profiles/quiet.conf" "$PROFILES/quiet.conf"
printf 'ACTIVE_PROFILE=balanced-plus\n' > "$ETC/config.conf"
printf 'vendor_id\t: AuthenticAMD\n' > "$CPUINFO"
printf '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\n' > "$FAKE_ROOT/boot_id"

cat > "$STATE/last-apply.env" <<'EOF_STATE'
PROFILE=balanced-plus
RESULT=ok
VERIFIED=yes
STAPM_W=70
SLOW_W=75
FAST_W=85
TEMP_C=72
POWER_PROFILE=balanced
MIN_FREQ_MHZ=stock
MAX_FREQ_MHZ=stock
BOOST=on
EPP=balance_performance
APPLIED_AT=2026-08-07T09:00:00+03:00
EOF_STATE

printf 'LENOVO\n' > "$DMI/sys_vendor"
printf '83RU\n' > "$DMI/product_name"
printf 'Legion Pro 7 16ARX10\n' > "$DMI/product_family"
printf 'Legion Pro 7 16ARX10\n' > "$DMI/product_version"
# Illustrative BIOS strings in the 83RU's reported form, not a recorded reading.
printf 'SMCN19WW\n' > "$DMI/bios_version"
printf '06/18/2025\n' > "$DMI/bios_date"

# The platform profile as both the legacy firmware file and a lenovo-wmi-gamezone class
# device, which the CLI reads and never writes.
printf '%s\n' "${LEGION_FAKE_PLATFORM_PROFILE:-balanced}" > "$ACPI_PLATFORM_PROFILE"
printf 'low-power balanced performance custom\n' > "${ACPI_PLATFORM_PROFILE}_choices"
printf 'lenovo-wmi-gamezone\n' > "$PLATFORM_PROFILES/platform-profile-0/name"
printf 'low-power balanced performance custom\n' > "$PLATFORM_PROFILES/platform-profile-0/choices"
printf '%s\n' "${LEGION_FAKE_PLATFORM_PROFILE:-balanced}" > "$PLATFORM_PROFILES/platform-profile-0/profile"

printf '1200000\n' > "$SYSFS/cpufreq/policy0/cpuinfo_min_freq"
printf '5460000\n' > "$SYSFS/cpufreq/policy0/cpuinfo_max_freq"
printf '5460000\n' > "$SYSFS/cpufreq/policy0/amd_pstate_max_freq"
printf '2200000\n' > "$SYSFS/cpufreq/policy0/scaling_min_freq"
printf '3200000\n' > "$SYSFS/cpufreq/policy0/scaling_max_freq"
printf 'amd-pstate-epp\n' > "$SYSFS/cpufreq/policy0/scaling_driver"
printf 'balance_performance\n' > "$SYSFS/cpufreq/policy0/energy_performance_preference"
printf 'performance balance_performance balance_power power\n' \
    > "$SYSFS/cpufreq/policy0/energy_performance_available_preferences"
# Boost controls mirror real kernels: the global file and the per-policy
# files appear together (both are gated on the driver's set_boost), so a
# fixture with only one of them models a machine that does not exist.
rm -f "$SYSFS/cpufreq/boost" "$SYSFS/cpufreq/policy0/boost" "$SYSFS/cpufreq/policy0/cpb"
case "$FAKE_BOOST_SHAPE" in
    amd-pstate-611)
        printf '0\n' > "$SYSFS/cpufreq/boost"
        printf '0\n' > "$SYSFS/cpufreq/policy0/boost"
        ;;
    epp-pre611)
        ;;
    acpi-cpufreq)
        printf 'acpi-cpufreq\n' > "$SYSFS/cpufreq/policy0/scaling_driver"
        rm -f "$SYSFS/cpufreq/policy0/energy_performance_preference" \
              "$SYSFS/cpufreq/policy0/energy_performance_available_preferences" \
              "$SYSFS/cpufreq/policy0/amd_pstate_max_freq"
        printf '0\n' > "$SYSFS/cpufreq/boost"
        printf '0\n' > "$SYSFS/cpufreq/policy0/cpb"
        ;;
    *)
        printf 'make-fake-root.sh: unknown LEGION_FAKE_BOOST_SHAPE %s\n' "$FAKE_BOOST_SHAPE" >&2
        exit 1
        ;;
esac

mkdir -p "$SYSFS/cpu0"
ln -sfn ../cpufreq/policy0 "$SYSFS/cpu0/cpufreq"

: > "$DEV_MEM"

# A hybrid laptop: the AMD iGPU drives the eDP panel and the NVIDIA dGPU is awake. The
# DRM device links are relative, as in sysfs, so readlink -f lands on the PCI directory.
mkdir -p "$PCI_DEVICES/0000:00:00.0" "$GPU_PCI/power" "$IGPU_PCI" \
    "$DRM/card0" "$DRM/card1" "$DRM/card1-eDP-1" "$DRM/card0-DP-1" \
    "$DRM/card0-HDMI-A-1" "$DRM/card1-DP-2" \
    "$MODULES/nvidia" "$MODULES/lenovo_wmi_gamezone" \
    "$FW_ATTRS/lenovo-wmi-other/attributes/ppt_pl1_spl" \
    "$FW_ATTRS/lenovo-wmi-other/attributes/ppt_pl2_sppt" \
    "$FW_ATTRS/lenovo-wmi-other/attributes/ppt_pl3_fppt"
printf '0x1022\n' > "$PCI_DEVICES/0000:00:00.0/vendor"
printf '0x060000\n' > "$PCI_DEVICES/0000:00:00.0/class"
printf '0x10de\n' > "$GPU_PCI/vendor"
printf '0x030000\n' > "$GPU_PCI/class"
printf '0\n' > "$GPU_PCI/boot_vga"
printf 'active\n' > "$GPU_PCI/power/runtime_status"
printf '0x1002\n' > "$IGPU_PCI/vendor"
printf '0x030000\n' > "$IGPU_PCI/class"
printf '1\n' > "$IGPU_PCI/boot_vga"
ln -sfn ../../../bus/pci/devices/0000:01:00.0 "$DRM/card0/device"
ln -sfn ../../../bus/pci/devices/0000:06:00.0 "$DRM/card1/device"
printf 'connected\n' > "$DRM/card1-eDP-1/status"
printf 'disconnected\n' > "$DRM/card0-DP-1/status"
printf 'disconnected\n' > "$DRM/card0-HDMI-A-1/status"
printf 'disconnected\n' > "$DRM/card1-DP-2/status"
printf '580.95.05\n' > "$MODULES/nvidia/version"

fake_add_policy() {
    local index="$1"
    local policy="$SYSFS/cpufreq/policy$index" spec control value
    shift
    mkdir -p "$policy"
    cp -a "$SYSFS/cpufreq/policy0/." "$policy/"
    for spec in "$@"; do
        control="${spec%%=*}"
        value="${spec#*=}"
        if [[ -z "$value" ]]; then
            rm -f "$policy/$control"
        else
            printf '%s\n' "$value" > "$policy/$control"
        fi
    done
    printf '%s' "$policy"
}

fake_add_smu_interface() {
    mkdir -p "$MODULES/ryzen_smu" "$SMU_SYSFS_DIR"
    printf '0.1.7\n' > "$SMU_SYSFS_DIR/drv_version"
    : > "$SMU_SYSFS_DIR/mp1_smu_cmd"
    : > "$SMU_SYSFS_DIR/smu_args"
    : > "$SMU_SYSFS_DIR/smn"
    : > "$SMU_SYSFS_DIR/pm_table_size"
    : > "$SMU_SYSFS_DIR/pm_table"
}

# The L3 map of a dual-CCD X3D part as a model, not a recorded reading: CPUs 0-31, core
# n % 16, CCD core / 8, so each CCD holds 8 cores and their SMT siblings. split gives CCD 0
# the larger L3; uniform gives both the same. cpu0 keeps its cpufreq link.
fake_add_l3_topology() {
    local shape="$1" n core ccd dir
    local -a sizes=(98304K 32768K) lists=('0-7,16-23' '8-15,24-31')
    case "$shape" in
        split) ;;
        uniform) sizes=(32768K 32768K) ;;
        *) printf 'fake_add_l3_topology: unknown shape %s\n' "$shape" >&2; return 1 ;;
    esac
    for (( n = 0; n < 32; n++ )); do
        core=$(( n % 16 )) ccd=$(( n % 16 / 8 )) dir="$SYSFS/cpu$n/cache"
        mkdir -p "$dir/index2" "$dir/index3"
        printf '2\n' > "$dir/index2/level"
        printf 'Unified\n' > "$dir/index2/type"
        printf '1024K\n' > "$dir/index2/size"
        printf '%s,%s\n' "$core" "$(( core + 16 ))" > "$dir/index2/shared_cpu_list"
        printf '3\n' > "$dir/index3/level"
        printf 'Unified\n' > "$dir/index3/type"
        printf '%s\n' "${sizes[ccd]}" > "$dir/index3/size"
        printf '%s\n' "${lists[ccd]}" > "$dir/index3/shared_cpu_list"
    done
}

# The amd_x3d_vcache driver bound to AMDI0101:00, its mode MODE (default frequency); the
# driver entry is the relative device symlink sysfs has.
fake_add_x3d_driver() {
    mkdir -p "${X3D_ATTR%/*}" "$X3D_DRIVER"
    printf '%s\n' "${1:-frequency}" > "$X3D_ATTR"
    ln -sfn ../../../../devices/platform/AMDI0101:00 "$X3D_DRIVER/AMDI0101:00"
}

# ideapad_acpi bound to VPC2004:00 with conservation_mode VALUE. The files live under
# sys/devices/platform, and the driver entry is the relative symlink sysfs has. Prints the
# attribute path.
fake_add_ideapad() {
    local dev="$FAKE_ROOT/sys/devices/platform/VPC2004:00"
    mkdir -p "$dev" "$PLATFORM_BUS/drivers/ideapad_acpi"
    printf '%s\n' "$1" > "$dev/conservation_mode"
    ln -sfn ../../../../devices/platform/VPC2004:00 "$PLATFORM_BUS/drivers/ideapad_acpi/VPC2004:00"
    printf '%s' "$dev/conservation_mode"
}

# LenovoLegionLinux with battery_conservation CONS and rapidcharge RAPID (empty leaves it
# out). device is the kernel 7.0 layout, bus/platform/devices/legion; driver is the older
# one, linked only from bus/platform/drivers/legion/PNP0C09:00. Prints the
# battery_conservation path.
fake_add_legion_module() {
    local layout="$1" cons="$2" rapid="${3:-}" name dev
    case "$layout" in
        device) name=legion ;;
        driver) name=PNP0C09:00 ;;
        *) printf 'fake_add_legion_module: unknown layout %s\n' "$layout" >&2; return 1 ;;
    esac
    dev="$FAKE_ROOT/sys/devices/platform/$name"
    mkdir -p "$dev"
    printf '%s\n' "$cons" > "$dev/battery_conservation"
    [[ -z "$rapid" ]] || printf '%s\n' "$rapid" > "$dev/rapidcharge"
    if [[ "$layout" == device ]]; then
        mkdir -p "$PLATFORM_BUS/devices"
        ln -sfn ../../../devices/platform/legion "$PLATFORM_BUS/devices/legion"
    else
        mkdir -p "$PLATFORM_BUS/drivers/legion"
        ln -sfn ../../../../devices/platform/PNP0C09:00 "$PLATFORM_BUS/drivers/legion/PNP0C09:00"
    fi
    printf '%s' "$dev/battery_conservation"
}

FAKE_CLI="$FIXTURE_REPO/bin/legion-powerctl"

run_cli() {
    env "${FAKE_ENV[@]}" \
        LEGION_POWERCTL_RYZENADJ_BIN="${LEGION_TEST_RYZENADJ_BIN-$FAKEBIN/ryzenadj}" \
        ${LEGION_TEST_ENV[@]+"${LEGION_TEST_ENV[@]}"} \
        "$FAKE_CLI" "$@"
}

cat > "$FAKEBIN/ryzenadj" <<'EOF_FAKE'
#!/usr/bin/env bash
if [[ -n "${LEGION_FAKE_RYZENADJ_NO_SMU:-}" ]]; then
    printf 'no compatible ryzen_smu kernel module found, fallback to /dev/mem\n' >&2
fi
if [[ "${1:-}" == "--help" || "${1:-}" == "--version" ]]; then
    cat <<EOF_USAGE
Usage: ryzenadj [options]
    --oc-volt=<u32>   Forced Core VID: Must follow this calculation (1.55 - [VID you want to set e.g. 1.25 for 1.25v]) / 0.00625 (Renoir and up Only)

WARNING: Use at your own risk!
By Jiaxun Yang <jiaxun.yang@flygoat.com>, Under LGPL.
Version: v${RYZENADJ_FAKE_VERSION:-0.19.0}
EOF_USAGE
    [[ "${1:-}" == "--version" ]] && { printf 'error: unknown option `--version`\n' >&2; exit 1; }
    exit 0
fi
if [[ "${1:-}" == "-i" || "${1:-}" == "--info" ]]; then
    [[ -n "${LEGION_FAKE_RYZENADJ_NO_INFO:-}" ]] && exit 1
    if [[ -n "${LEGION_FAKE_RYZENADJ_EMPTY_TABLE:-}" ]]; then
        printf 'CPU Family: Fire Range\n'
        printf 'request_table_ver_and_size is not supported on this family\n'
        exit 0
    fi
    state="${LEGION_FAKE_RYZENADJ_STATE:-}"
    stapm=70000 slow=75000 fast=85000 tctl=72
    [[ -n "$state" && -r "$state" ]] && . "$state"
    # LEGION_FAKE_RYZENADJ_OMIT drops limit rows and LEGION_FAKE_RYZENADJ_NAN prints nan
    # for them, both as space-separated parameter names, e.g. "slow-limit tctl-temp".
    limit_row() {
        local name="$1" value="$2" parameter="$3"
        [[ " ${LEGION_FAKE_RYZENADJ_OMIT:-} " == *" $parameter "* ]] && return 0
        [[ " ${LEGION_FAKE_RYZENADJ_NAN:-} " == *" $parameter "* ]] && value=nan
        printf '| %s | %s | %s |\n' "$name" "$value" "$parameter"
    }
    printf 'CPU Family: Fire Range\n'
    printf '| Name | Value | Parameter |\n'
    limit_row 'STAPM LIMIT' "$((stapm / 1000)).000" stapm-limit
    limit_row 'PPT LIMIT SLOW' "$((slow / 1000)).000" slow-limit
    limit_row 'PPT LIMIT FAST' "$((fast / 1000)).000" fast-limit
    limit_row 'THM LIMIT CORE' "${LEGION_FAKE_RYZENADJ_TCTL:-$tctl}.000" tctl-temp
    printf '| STAPM VALUE | %s |  |\n' "${LEGION_FAKE_PKG_W:-30.000}"
    printf '| PPT VALUE FAST | %s |  |\n' "${LEGION_FAKE_PKG_W:-30.000}"
    printf '| THM VALUE CORE | %s |  |\n' "${LEGION_FAKE_TCTL_C:-55.000}"
    exit 0
fi
printf 'ryzenadj %s\n' "$*" >> "${LEGION_TEST_LOG:?}"
for arg in "$@"; do
    if [[ "$arg" == "--tctl-temp=${LEGION_FAKE_RYZENADJ_FAIL_TEMP:-never}" ]]; then
        printf 'Could not set test limits\n' >&2
        exit 1
    fi
done
if [[ -n "${LEGION_FAKE_RYZENADJ_SET_RC:-}" ]]; then
    printf 'ryzenadj: error while loading shared libraries\n' >&2
    exit "$LEGION_FAKE_RYZENADJ_SET_RC"
fi
if [[ -n "${LEGION_FAKE_RYZENADJ_STATE:-}" ]]; then
    : > "$LEGION_FAKE_RYZENADJ_STATE"
    for arg in "$@"; do
        case "$arg" in
            --stapm-limit=*) printf 'stapm=%s\n' "${arg#*=}" ;;
            --slow-limit=*) printf 'slow=%s\n' "${arg#*=}" ;;
            --fast-limit=*) printf 'fast=%s\n' "${arg#*=}" ;;
            --tctl-temp=*) printf 'tctl=%s\n' "${arg#*=}" ;;
        esac >> "$LEGION_FAKE_RYZENADJ_STATE"
    done
fi
printf 'Successfully set test limits\n'
if [[ -n "${LEGION_FAKE_RYZENADJ_KILL_PARENT:-}" ]]; then
    kill -KILL "$PPID"
fi
EOF_FAKE

cat > "$FAKEBIN/powerprofilesctl" <<'EOF_FAKE'
#!/usr/bin/env bash
case "${1:-}" in
    get) printf 'balanced\n' ;;
    set) printf 'powerprofilesctl set %s\n' "${2:-}" >> "${LEGION_TEST_LOG:?}" ;;
    list) printf 'balanced\nperformance\npower-saver\n' ;;
    *) exit 2 ;;
esac
EOF_FAKE

# hwmon mirrors what legion-powerbench probes: k10temp carries Tctl on temp1 and the
# per-CCD sensors on labelled temp3/temp4, and the fan lives on a different hwmon, so
# the probe has to walk more than one directory to find it.
printf 'k10temp\n' > "$HWMON/hwmon0/name"
printf '%s\n' "${LEGION_FAKE_TCTL_MC:-55000}" > "$HWMON/hwmon0/temp1_input"
printf 'Tctl\n' > "$HWMON/hwmon0/temp1_label"
printf 'Tccd1\n' > "$HWMON/hwmon0/temp3_label"
printf '%s\n' "${LEGION_FAKE_TCCD_MC:-65000}" > "$HWMON/hwmon0/temp3_input"
printf 'Tccd2\n' > "$HWMON/hwmon0/temp4_label"
printf '%s\n' "${LEGION_FAKE_TCCD2_MC:-63000}" > "$HWMON/hwmon0/temp4_input"

# LenovoLegionLinux names its hwmon legion_hwmon. fan1 stays the first fan input, the
# one legion-powerbench samples.
printf 'legion_hwmon\n' > "$HWMON/hwmon1/name"
printf '%s\n' "${LEGION_FAKE_FAN_RPM:-3000}" > "$HWMON/hwmon1/fan1_input"
printf '%s\n' "${LEGION_FAKE_FAN2_RPM:-3000}" > "$HWMON/hwmon1/fan2_input"

printf 'Battery\n' > "$POWER_SUPPLY/BAT0/type"
printf '%s\n' "${LEGION_FAKE_BATTERY_UW:-0}" > "$POWER_SUPPLY/BAT0/power_now"
# ideapad's charge_types in its 6.19 read form: rapid charge (Fast) offered, Standard
# selected, so conservation and rapid charge both read off.
printf 'Fast [Standard] Long_Life\n' > "$POWER_SUPPLY/BAT0/charge_types"
# The mains adapter the CLI reads to pick AC_PROFILE or BATTERY_PROFILE; online 1 is AC.
printf 'Mains\n' > "$POWER_SUPPLY/ADP0/type"
printf '%s\n' "${LEGION_FAKE_AC_ONLINE:-1}" > "$POWER_SUPPLY/ADP0/online"
# A UCSI USB-C port, offline unless LEGION_FAKE_USBC_ONLINE says otherwise; online it
# holds a 20 V, 5 A PD contract, 100 W.
printf 'USB\n' > "$USBC_SUPPLY/type"
printf '%s\n' "${LEGION_FAKE_USBC_ONLINE:-0}" > "$USBC_SUPPLY/online"
printf 'C [PD] PD_PPS\n' > "$USBC_SUPPLY/usb_type"
printf '20000000\n' > "$USBC_SUPPLY/voltage_now"
printf '5000000\n' > "$USBC_SUPPLY/current_now"

# turbostat is invoked as `sudo -n turbostat ... -- sleep N`, so the fixture needs a
# sudo that runs the rest of the line rather than a real privilege escalation.
cat > "$FAKEBIN/sudo" <<'EOF_FAKE'
#!/usr/bin/env bash
while [[ "${1:-}" == -* ]]; do shift; done
exec "$@"
EOF_FAKE

cat > "$FAKEBIN/turbostat" <<'EOF_FAKE'
#!/usr/bin/env bash
[[ -n "${LEGION_FAKE_NO_TURBOSTAT:-}" ]] && exit 1
if [[ -n "${LEGION_FAKE_TURBOSTAT_READ_COUNTER:-}" ]]; then
    reads=0
    [[ ! -r "$LEGION_FAKE_TURBOSTAT_READ_COUNTER" ]] || reads="$(<"$LEGION_FAKE_TURBOSTAT_READ_COUNTER")"
    reads=$(( reads + 1 ))
    printf '%s\n' "$reads" > "$LEGION_FAKE_TURBOSTAT_READ_COUNTER"
    (( reads <= ${LEGION_FAKE_TURBOSTAT_FAIL_AFTER:-1} )) || exit 1
fi
while (( $# )); do
    if [[ "$1" == -- ]]; then
        shift
        "$@"
        break
    fi
    shift
done
printf '1.000123 sec\n' >&2
printf 'Busy%%\tPkgWatt\tBzy_MHz\n' >&2
printf '%s\t%s\t%s\n' "${LEGION_FAKE_BUSY_PCT:-99.0}" \
    "${LEGION_FAKE_PKG_W:-30.0}" "${LEGION_FAKE_BZY_MHZ:-4200}" >&2
EOF_FAKE

cat > "$FAKEBIN/stress-ng" <<'EOF_FAKE'
#!/usr/bin/env bash
while (( $# )); do
    if [[ "$1" == --timeout ]]; then
        sleep "${2%s}"
        break
    fi
    shift
done
cat >&2 <<'EOF_METRICS'
stress-ng: metrc: [4242] stressor       bogo ops real time  usr time  sys time   bogo ops/s     bogo ops/s
stress-ng: metrc: [4242]                           (secs)    (secs)    (secs)   (real time) (usr+sys time)
stress-ng: metrc: [4242] cpu                2401      2.00      7.00      0.10      1200.50         338.17
stress-ng: info: [4242] successful run completed in 2.00s
EOF_METRICS
EOF_FAKE

# nvidia-smi answers --query-gpu and --query-supported-clocks in the real
# csv,noheader,nounits shape: the requested fields in order, joined by ", ".
# The defaults are illustrative values from other machines, not the Legion's.
# A leading -i BUS is accepted and stripped. -pl, -lgc and -rgc print what the driver
# prints and keep what they set in LEGION_FAKE_NVIDIA_STATE, so power.limit and
# enforced.power.limit read back a stored -pl unless their own knobs are set.
cat > "$FAKEBIN/nvidia-smi" <<'EOF_FAKE'
#!/usr/bin/env bash
[[ -z "${LEGION_FAKE_NVIDIA_SMI_CALLS:-}" ]] || printf 'nvidia-smi %s\n' "$*" >> "$LEGION_FAKE_NVIDIA_SMI_CALLS"
[[ -z "${LEGION_FAKE_NVIDIA_SMI_SLEEP:-}" ]] || sleep "$LEGION_FAKE_NVIDIA_SMI_SLEEP"
if [[ -n "${LEGION_FAKE_NO_NVIDIA:-}" ]]; then
    message="NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver. Make sure that the latest NVIDIA driver is installed and running."
    printf '%s\n' "${LEGION_FAKE_NVIDIA_SMI_ERROR:-$message}"
    exit 9
fi
all_args="$*"
selected=""
if [[ "${1:-}" == -i ]]; then
    selected="${2:-}"
    shift 2 || shift $#
fi
primary="${LEGION_FAKE_GPU_BUS_ID:-00000000:01:00.0}"
state_file="${LEGION_FAKE_NVIDIA_STATE:-}"
stored_pl="" stored_lgc=""
if [[ -n "$state_file" && -r "$state_file" ]]; then
    while IFS='=' read -r key value; do
        case "$key" in
            pl) stored_pl="$value" ;;
            lgc) stored_lgc="$value" ;;
        esac
    done < "$state_file"
fi
save_state() {
    [[ -n "$state_file" ]] || return 0
    {
        [[ -z "$stored_pl" ]] || printf 'pl=%s\n' "$stored_pl"
        [[ -z "$stored_lgc" ]] || printf 'lgc=%s\n' "$stored_lgc"
    } > "$state_file"
}
unsupported() {
    printf '%s is not supported for GPU: %s.\n' "$1" "$primary"
    printf 'Treating as warning and moving on.\nAll done.\n'
    exit 0
}
query="" supported="" format=""
for arg in "$@"; do
    case "$arg" in
        --query-gpu=*) query="${arg#*=}" ;;
        --query-supported-clocks=*) supported="${arg#*=}" ;;
        --format=*) format="${arg#*=}" ;;
    esac
done
if [[ -z "$query" && -z "$supported" ]]; then
    printf 'nvidia-smi %s\n' "$all_args" >> "${LEGION_TEST_LOG:?}"
    case "${1:-}" in
        -pl)
            want="${2:-}"
            case "${LEGION_FAKE_GPU_PL_UNSUPPORTED:-}" in
                1) unsupported 'Changing power management limit' ;;
                scope)
                    printf 'Changing power management limit is not supported in current scope for GPU: %s.\n' "$primary"
                    printf 'Treating as warning and moving on.\nAll done.\n'
                    exit 0
                    ;;
            esac
            min="${LEGION_FAKE_GPU_MIN_W:-5.00}" max="${LEGION_FAKE_GPU_MAX_W:-175.00}"
            if ! awk -v w="$want" -v lo="$min" -v hi="$max" 'BEGIN { exit !(w ~ /^[0-9]+(\.[0-9]+)?$/ && w + 0 >= lo + 0 && w + 0 <= hi + 0) }'; then
                printf 'Provided power limit %.2f W is not a valid power limit which should be between %s W and %s W for GPU %s\n' \
                    "$want" "$min" "$max" "$primary"
                printf 'Terminating early due to previous errors.\n'
                exit 2
            fi
            printf 'Power limit for GPU %s was set to %.2f W from %s W.\n' "$primary" "$want" \
                "${LEGION_FAKE_GPU_REQUESTED_W:-${stored_pl:-175.00}}"
            printf 'All done.\n'
            [[ -n "${LEGION_FAKE_GPU_PL_IGNORED:-}" ]] || { stored_pl="$(printf '%.2f' "$want")"; save_state; }
            ;;
        -lgc)
            [[ -z "${LEGION_FAKE_GPU_LGC_UNSUPPORTED:-}" ]] || unsupported 'Setting locked GPU clocks'
            pair="${2:-}" low="${2%%,*}" high="${2#*,}"
            if (( low > high || high > ${LEGION_FAKE_GPU_MAX_CLOCK_MHZ:-3090} )); then
                printf 'Specified clock combination "(gpuClkMin %s, gpuClkMax %s)" is not supported for GPU %s.\n' \
                    "$low" "$high" "$primary"
                printf 'Treating as warning and moving on.\nAll done.\n'
                exit 0
            fi
            printf 'GPU clocks set to "(gpuClkMin %s, gpuClkMax %s)" for GPU %s\n' "$low" "$high" "$primary"
            printf 'All done.\n'
            stored_lgc="$pair"
            save_state
            ;;
        -rgc)
            printf 'All done.\n'
            stored_lgc=""
            save_state
            ;;
        *) printf 'All done.\n' ;;
    esac
    exit 0
fi
[[ "$format" == csv,noheader,nounits ]] || exit 2
if [[ -n "$supported" ]]; then
    [[ "$supported" == graphics || "$supported" == gr ]] || exit 2
    for clock in ${LEGION_FAKE_GPU_SUPPORTED_GR:-3090 2550 1500 900 210}; do
        printf '%s\n' "$clock"
    done
    exit "${LEGION_FAKE_GPU_SUPPORTED_EXIT:-0}"
fi
field_value() {
    case "$1" in
        pci.bus_id) printf '%s' "$2" ;;
        driver_version) printf '%s' "${LEGION_FAKE_GPU_DRIVER:-580.95.05}" ;;
        persistence_mode) printf '%s' "${LEGION_FAKE_GPU_PERSISTENCE:-Disabled}" ;;
        power.management) printf '%s' "${LEGION_FAKE_GPU_POWER_MANAGEMENT:-Supported}" ;;
        power.draw) printf '%s' "${LEGION_FAKE_GPU_W:-140.5}" ;;
        power.limit) printf '%s' "${LEGION_FAKE_GPU_REQUESTED_W:-${stored_pl:-175.00}}" ;;
        enforced.power.limit) printf '%s' "${LEGION_FAKE_GPU_LIMIT_W:-${stored_pl:-175.0}}" ;;
        power.default_limit) printf '%s' "${LEGION_FAKE_GPU_DEFAULT_W:-80.00}" ;;
        power.min_limit) printf '%s' "${LEGION_FAKE_GPU_MIN_W:-5.00}" ;;
        power.max_limit) printf '%s' "${LEGION_FAKE_GPU_MAX_W:-175.00}" ;;
        clocks.gr) printf '%s' "${LEGION_FAKE_GPU_CLOCK_MHZ:-2610}" ;;
        clocks.max.gr) printf '%s' "${LEGION_FAKE_GPU_MAX_CLOCK_MHZ:-3090}" ;;
        temperature.gpu) printf '%s' "${LEGION_FAKE_GPU_TEMP_C:-72}" ;;
        utilization.gpu) printf '%s' "${LEGION_FAKE_GPU_UTIL:-98}" ;;
        name) printf '%s' "$3" ;;
        *) return 1 ;;
    esac
}
IFS=, read -r -a fields <<<"$query"
for field in "${fields[@]}"; do
    field_value "$field" '' '' >/dev/null || {
        printf 'Field "%s" is not a valid field to query.\n' "$field" >&2
        exit 2
    }
done
gpu_row() {
    local field row="" first=1
    for field in "${fields[@]}"; do
        (( first == 1 )) || row+=", "
        first=0
        row+="$(field_value "$field" "$1" "$2")"
    done
    printf '%s\n' "$row"
}
second="${LEGION_FAKE_GPU_SECOND_BUS_ID:-}"
if [[ -n "$second" && ( -z "$selected" || "$selected" == "$second" ) ]]; then
    gpu_row "$second" 'NVIDIA Other GPU'
fi
if [[ -z "$selected" || "$selected" != "$second" ]]; then
    gpu_row "$primary" "${LEGION_FAKE_GPU_NAME:-NVIDIA GeForce RTX 5080 Laptop GPU}"
fi
EOF_FAKE

cat > "$FAKEBIN/systemctl" <<'EOF_FAKE'
#!/usr/bin/env bash
unit_state=""
case "${2:-}" in
    nvidia-powerd.service) unit_state="${LEGION_FAKE_NVIDIA_POWERD:-active}" ;;
    nvidia-persistenced.service) unit_state="${LEGION_FAKE_NVIDIA_PERSISTENCED:-inactive}" ;;
esac
if [[ -n "$unit_state" && ( "${1:-}" == is-enabled || "${1:-}" == is-active ) ]]; then
    if [[ "$1" == is-enabled ]]; then
        [[ "$unit_state" != not-found ]] || { printf 'not-found\n'; exit 1; }
        enabled=enabled
        [[ "$2" != nvidia-powerd.service ]] || enabled="${LEGION_FAKE_NVIDIA_POWERD_ENABLED:-enabled}"
        printf '%s\n' "$enabled"
        [[ "$enabled" == enabled ]]
        exit
    fi
    [[ "$unit_state" != not-found ]] || unit_state=inactive
    printf '%s\n' "$unit_state"
    [[ "$unit_state" == active ]]
    exit
fi
# A reapply unit is enabled while a file of its name is in LEGION_FAKE_UNITS_DIR; enable
# and disable create and remove it, unless LEGION_FAKE_REAPPLY_UNIT_FAILS makes them fail.
units="${LEGION_FAKE_UNITS_DIR:-}"
case "${1:-}" in
    is-enabled)
        if [[ "${2:-}" == *-reapply@* ]]; then
            [[ -n "$units" && -e "$units/$2" ]] || { printf 'disabled\n'; exit 1; }
            printf 'enabled\n'
            exit 0
        fi
        printf '%s\n' "${LEGION_FAKE_SERVICE_ENABLED:-enabled}"
        [[ "${LEGION_FAKE_SERVICE_ENABLED:-enabled}" == enabled ]]
        ;;
    is-active)
        printf '%s\n' "${LEGION_FAKE_SERVICE_ACTIVE:-active}"
        [[ "${LEGION_FAKE_SERVICE_ACTIVE:-active}" == active ]]
        ;;
    *)
        printf 'systemctl %s\n' "$*" >> "${LEGION_TEST_LOG:?}"
        if [[ ( "${1:-}" == enable || "${1:-}" == disable ) && "${2:-}" == *-reapply@* ]]; then
            [[ -z "${LEGION_FAKE_REAPPLY_UNIT_FAILS:-}" ]] || exit 1
            if [[ -n "$units" ]]; then
                mkdir -p "$units"
                if [[ "$1" == enable ]]; then : > "$units/$2"; else rm -f "$units/$2"; fi
            fi
        fi
        [[ "${1:-}" != restart || -z "${LEGION_FAKE_RESTART_FAILS:-}" ]] || exit 1
        # LEGION_FAKE_RESTART_APPLIES names the CLI the restarted unit would run.
        [[ "${1:-}" != restart || -z "${LEGION_FAKE_RESTART_APPLIES:-}" ]] \
            || "$LEGION_FAKE_RESTART_APPLIES" apply --boot >/dev/null
        ;;
esac
EOF_FAKE
chmod +x "$FAKEBIN"/*

UNITS="$FAKE_ROOT/systemd-units"
UDEV_RULE="$FAKE_ROOT/usr/lib/udev/rules.d/85-legion-powerctl.rules"
mkdir -p "${UDEV_RULE%/*}"
cp "$FIXTURE_REPO/udev/85-legion-powerctl.rules" "$UDEV_RULE"

FAKE_ENV=(
    LEGION_POWERCTL_TESTING=1
    LEGION_POWERCTL_ETC_DIR="$ETC"
    LEGION_POWERCTL_CONFIG_FILE="$ETC/config.conf"
    LEGION_POWERCTL_PROFILES_DIR="$PROFILES"
    LEGION_POWERCTL_MODULES_LOAD_CONF="$FAKE_ROOT/etc/modules-load.d/legion-powerctl.conf"
    LEGION_POWERCTL_SMU_BLACKLIST_FILE="$FAKE_ROOT/etc/modprobe.d/legion-powerctl-no-ryzen-smu.conf"
    LEGION_POWERCTL_SERVICE_NAME=legion-powerctl.service
    LEGION_POWERCTL_STATE_DIR="$STATE"
    LEGION_POWERCTL_LIB_DIR="$LIB"
    LEGION_POWERCTL_STOCK_LIMITS_FILE="$LIB/stock-limits.env"
    LEGION_POWERCTL_SYSFS_CPU_ROOT="$SYSFS"
    LEGION_POWERCTL_CPUINFO_PATH="$CPUINFO"
    LEGION_POWERCTL_DMI_ROOT="$DMI"
    LEGION_POWERCTL_EFIVARS_DIR="$EFIVARS"
    LEGION_POWERCTL_SMU_SYSFS_DIR="$SMU_SYSFS_DIR"
    LEGION_POWERCTL_DEV_MEM_PATH="$DEV_MEM"
    LEGION_POWERCTL_LOCKDOWN_PATH="$LOCKDOWN"
    LEGION_POWERCTL_MODULES_ROOT="$MODULES"
    LEGION_POWERCTL_PCI_ROOT="$PCI_DEVICES"
    LEGION_POWERCTL_DRM_ROOT="$DRM"
    LEGION_POWERCTL_FIRMWARE_ATTRS_ROOT="$FW_ATTRS"
    LEGION_POWERCTL_POWER_SUPPLY_ROOT="$POWER_SUPPLY"
    LEGION_POWERCTL_ACPI_PLATFORM_PROFILE="$ACPI_PLATFORM_PROFILE"
    LEGION_POWERCTL_PLATFORM_PROFILE_ROOT="$PLATFORM_PROFILES"
    LEGION_POWERCTL_HWMON_ROOT="$HWMON"
    LEGION_POWERCTL_X3D_DRIVER_DIR="$X3D_DRIVER"
    LEGION_POWERCTL_PLATFORM_BUS_ROOT="$PLATFORM_BUS"
    LEGION_POWERCTL_BOOT_ID_PATH="$FAKE_ROOT/boot_id"
    LEGION_POWERCTL_RYZENADJ_BIN="$FAKEBIN/ryzenadj"
    LEGION_POWERCTL_POWERPROFILESCTL_BIN="$FAKEBIN/powerprofilesctl"
    LEGION_POWERCTL_SYSTEMCTL_BIN="$FAKEBIN/systemctl"
    LEGION_POWERCTL_NVIDIA_SMI_BIN="$FAKEBIN/nvidia-smi"
    LEGION_POWERCTL_UDEV_RULE="$UDEV_RULE"
    LEGION_TEST_LOG="$LOG"
    LEGION_FAKE_UNITS_DIR="$UNITS"
    LEGION_FAKE_RYZENADJ_STATE="$RYZENADJ_STATE"
    LEGION_FAKE_NVIDIA_STATE="$FAKE_ROOT/nvidia-state"
    LEGION_FAKE_NVIDIA_SMI_CALLS="$FAKE_ROOT/nvidia-smi.calls"
)

BENCH_CLI="$FIXTURE_REPO/tools/legion-powerbench"

BENCH_ENV=(
    LEGION_POWERBENCH_TESTING=1
    LEGION_POWERBENCH_HWMON_ROOT="$HWMON"
    LEGION_POWERBENCH_POWER_SUPPLY_ROOT="$POWER_SUPPLY"
    LEGION_POWERBENCH_TURBOSTAT_BIN="$FAKEBIN/turbostat"
    LEGION_POWERBENCH_NVIDIA_SMI_BIN="$FAKEBIN/nvidia-smi"
    LEGION_POWERBENCH_RYZENADJ_BIN="$FAKEBIN/ryzenadj"
    LEGION_POWERBENCH_SUDO_BIN="$FAKEBIN/sudo"
    LEGION_POWERBENCH_CLI_BIN="$FAKEBIN/legion-powerctl"
    LEGION_POWERBENCH_STRESS_NG_BIN="$FAKEBIN/absent-stress-ng"
    LEGION_POWERBENCH_OPENSSL_BIN="$FAKEBIN/absent-openssl"
    LEGION_POWERBENCH_VKMARK_BIN="$FAKEBIN/absent-vkmark"
    LEGION_POWERBENCH_GLMARK2_BIN="$FAKEBIN/absent-glmark2"
    LEGION_TEST_LOG="$LOG"
    LEGION_FAKE_RYZENADJ_STATE="$RYZENADJ_STATE"
)

# The harness shells out to whatever legion-powerctl resolves to, so the fixture wraps
# the real CLI with the fake root's environment rather than stubbing its behaviour.
{
    printf '#!/usr/bin/env bash\n'
    printf 'exec env'
    printf ' %q' "${FAKE_ENV[@]}"
    printf ' %q "$@"\n' "$FAKE_CLI"
} > "$FAKEBIN/legion-powerctl"
chmod +x "$FAKEBIN/legion-powerctl" "$FAKEBIN/sudo" "$FAKEBIN/turbostat" "$FAKEBIN/nvidia-smi"

run_bench() {
    env "${BENCH_ENV[@]}" \
        ${LEGION_BENCH_ENV[@]+"${LEGION_BENCH_ENV[@]}"} \
        "$BENCH_CLI" "$@"
}

for (( fake_policy_index = 1; fake_policy_index <= FAKE_EXTRA_POLICIES; fake_policy_index++ )); do
    fake_add_policy "$fake_policy_index" >/dev/null
done

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    printf '%s\n' "${FAKE_ENV[@]}"
fi
