#!/usr/bin/env bash
# Apply root-level battery optimizations for Lenovo Yoga Slim 7 ProX 14ARH7
# (CachyOS + Ryzen 7 6800HS + Radeon 680M + VFIO RTX 3050 Mobile)

set -euo pipefail

if ((EUID != 0)); then
    echo "Root privileges are required to install packages, configure TLP, and update systemd units."
    exec sudo -- "$0" "$@"
fi

echo "==> 1. Replacing power-profiles-daemon with tlp + tlp-pd..."
systemctl stop power-profiles-daemon.service 2>/dev/null || true
pkill -f '^/usr/lib/power-profiles-daemon' 2>/dev/null || true
for _ in 1 2 3 4 5; do
    systemctl is-active --quiet power-profiles-daemon.service || break
    sleep 0.2
done
if [[ "$(pacman -Q power-profiles-daemon 2>/dev/null || true)" == power-profiles-daemon\ * ]]; then
    pacman -R --noconfirm power-profiles-daemon
fi
pacman -S --needed --noconfirm tlp tlp-pd
systemctl daemon-reload

echo "==> 2. Writing /etc/tlp.d/10-yoga-slim7-prox.conf..."
mkdir -p /etc/tlp.d
cat > /etc/tlp.d/10-yoga-slim7-prox.conf <<'EOF'
# Lenovo Yoga Slim 7 ProX 14ARH7 (Ryzen 7 6800HS + Radeon 680M + VFIO RTX 3050)
# TLP 1.11+ profile-based configuration with tlp-pd (Noctalia Power Profiles D-Bus)

TLP_ENABLE=1
TLP_AUTO_SWITCH=2
TLP_PROFILE_AC=BAL
TLP_PROFILE_BAT=SAV

# CPU scaling (amd-pstate-epp active mode: powersave governor + EPP per profile)
CPU_SCALING_GOVERNOR_ON_PRF=powersave
CPU_SCALING_GOVERNOR_ON_BAL=powersave
CPU_SCALING_GOVERNOR_ON_SAV=powersave

CPU_ENERGY_PERF_POLICY_ON_PRF=performance
CPU_ENERGY_PERF_POLICY_ON_BAL=balance_performance
CPU_ENERGY_PERF_POLICY_ON_SAV=power

# Disable CPU turbo boost on battery (power-saver), allow on AC/balanced & performance
CPU_BOOST_ON_PRF=1
CPU_BOOST_ON_BAL=1
CPU_BOOST_ON_SAV=0

# Lenovo ideapad-laptop ACPI platform profile
PLATFORM_PROFILE_ON_PRF=performance
PLATFORM_PROFILE_ON_BAL=balanced
PLATFORM_PROFILE_ON_SAV=low-power

# AMD Radeon 680M panel Adaptive Backlight Modulation (0=off, 1=subtle savings)
AMDGPU_ABM_LEVEL_ON_PRF=0
AMDGPU_ABM_LEVEL_ON_BAL=0
AMDGPU_ABM_LEVEL_ON_SAV=1

# PCIe Runtime PM & ASPM (keeps VFIO 01:00.0 in auto/D3cold; powersave ASPM safer on MT7922/PM9A1)
RUNTIME_PM_ON_PRF=on
RUNTIME_PM_ON_BAL=auto
RUNTIME_PM_ON_SAV=auto

PCIE_ASPM_ON_PRF=default
PCIE_ASPM_ON_BAL=default
PCIE_ASPM_ON_SAV=powersave

# Wi-Fi & Audio power saving
WIFI_PWR_ON_PRF=off
WIFI_PWR_ON_BAL=off
WIFI_PWR_ON_SAV=on

SOUND_POWER_SAVE_ON_PRF=0
SOUND_POWER_SAVE_ON_BAL=0
SOUND_POWER_SAVE_ON_SAV=1
SOUND_POWER_SAVE_CONTROLLER=Y

# Reduce disk writeback wakeups on battery
MAX_LOST_WORK_SECS_ON_PRF=15
MAX_LOST_WORK_SECS_ON_BAL=15
MAX_LOST_WORK_SECS_ON_SAV=60

# USB autosuspend (protect Cayin RU3 DAC & split keyboard; keep MediaTek BT auto-suspending)
USB_AUTOSUSPEND=1
USB_EXCLUDE_AUDIO=1
USB_EXCLUDE_BTUSB=0
USB_DENYLIST="2d87:003a 2d87:003b 6e61:6063"
EOF

echo "==> 3. Enabling and starting tlp.service + tlp-pd.service..."
systemctl reset-failed tlp-pd.service 2>/dev/null || true
systemctl enable tlp.service tlp-pd.service
systemctl restart tlp.service
systemctl restart tlp-pd.service
tlp start

echo "==> 4. Switching docker and libvirtd to socket activation, disabling nvidia-powerd..."
systemctl disable docker.service
systemctl enable --now docker.socket
if systemctl is-active --quiet docker.service; then
    if [[ -z "$(docker ps -q 2>/dev/null || echo 'running')" ]]; then
        systemctl stop docker.service
        echo "Stopped idle docker.service (now socket-activated)."
    else
        echo "Note: docker.service has running containers and was left running; socket activation will apply on next boot/stop."
    fi
fi

systemctl disable libvirtd.service
systemctl enable --now libvirtd.socket libvirtd-ro.socket libvirtd-admin.socket
if systemctl is-active --quiet libvirtd.service; then
    if ! pgrep -f qemu-system >/dev/null 2>&1; then
        systemctl stop libvirtd.service
        echo "Stopped idle libvirtd.service (now socket-activated)."
    else
        echo "Note: libvirtd.service has running QEMU VMs and was left running; socket activation will apply on next boot/stop."
    fi
fi

systemctl disable --now nvidia-powerd.service 2>/dev/null || systemctl disable nvidia-powerd.service

echo ""
echo "=== Verification Summary ==="
tlp-stat -s || true
echo ""
if command -v tlpctl >/dev/null 2>&1; then
    tlpctl list || true
elif command -v powerprofilesctl >/dev/null 2>&1; then
    powerprofilesctl list || true
fi
echo ""
echo "conservation_mode: $(cat /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode 2>/dev/null || echo 'n/a')"
echo "usb_charging:      $(cat /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/usb_charging 2>/dev/null || echo 'n/a')"
echo "0000:01:00.0 state:$(cat /sys/bus/pci/devices/0000:01:00.0/power_state 2>/dev/null || echo 'n/a')"
echo ""
for unit in tlp.service tlp-pd.service docker.service docker.socket libvirtd.service libvirtd.socket nvidia-powerd.service; do
    printf '%-24s %s\n' "${unit}:" "$(systemctl is-enabled "$unit" 2>/dev/null || true)"
done
