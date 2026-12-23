#!/usr/bin/env bash
# Toggle NVIDIA GeForce RTX 3050 Mobile (10de:25e2) VFIO GPU passthrough
# for the win11 VM on CachyOS with Limine bootloader.

set -euo pipefail

readonly GPU_PCI_ADDR="${VFIO_GPU_PCI_ADDR:-01:00.0}"
readonly GPU_PCI_ID="${VFIO_GPU_PCI_ID:-10de:25e2}"

readonly LIMINE_CONF="/etc/default/limine"
readonly VFIO_MODPROBE="/etc/modprobe.d/vfio.conf"
readonly VFIO_MKINITCPIO="/etc/mkinitcpio.conf.d/05-vfio.conf"

readonly MARKER="# VFIO GPU passthrough (managed by toggle-gpu-passthrough.sh)"
readonly CMDLINE_PREFIX="KERNEL_CMDLINE[default]+=\"amd_iommu=on rd.driver.pre=vfio-pci vfio-pci.ids=${GPU_PCI_ID}"
readonly CMDLINE_LINE="${CMDLINE_PREFIX} vfio-pci.disable_idle_d3=1\""

usage() {
    cat <<EOF
Usage: $(basename "$0") [on|off|toggle|status]

Toggle RTX 3050 Mobile (${GPU_PCI_ID}) VFIO GPU passthrough for the win11 VM.

Commands:
  toggle   Toggle passthrough on/off (default if no argument is given)
  on       Enable VFIO passthrough
  off      Disable VFIO passthrough (return GPU to host)
  status   Show current configured and active runtime status
  -h       Show this help message
EOF
}

is_configured_enabled() {
    grep -Fqx "$CMDLINE_LINE" "$LIMINE_CONF" 2>/dev/null \
        && [[ -s "$VFIO_MODPROBE" ]] \
        && [[ -f "$VFIO_MKINITCPIO" ]]
}

get_active_driver() {
    local driver
    driver="$(lspci -nnk -s "$GPU_PCI_ADDR" 2>/dev/null | awk -F': ' '/Kernel driver in use:/ {print $2}')"
    echo "${driver:-none}"
}

show_status() {
    local active_driver
    active_driver="$(get_active_driver)"

    if is_configured_enabled; then
        echo "Configured (next boot): ENABLED (VFIO passthrough for win11 VM)"
    else
        echo "Configured (next boot): DISABLED (Host GPU mode)"
    fi
    echo "Active now (${GPU_PCI_ADDR}):  driver=${active_driver}"
}

require_sudo() {
    if ((EUID != 0)); then
        echo "Root privileges are required to edit Limine/VFIO configs and regenerate boot entries."
        exec sudo -- "$0" "$@"
    fi
}

remove_limine_vfio_lines() {
    local tmp
    tmp="$(mktemp)"
    grep -Fvx "$MARKER" "$LIMINE_CONF" | grep -Fv "$CMDLINE_PREFIX" > "$tmp" || true
    cat "$tmp" > "$LIMINE_CONF"
    rm -f "$tmp"
}

enable_passthrough() {
    echo "==> Enabling RTX 3050 (${GPU_PCI_ID}) VFIO passthrough..."

    if [[ ! -f "$LIMINE_CONF" ]]; then
        echo "ERROR: ${LIMINE_CONF} not found." >&2
        exit 1
    fi

    # 1. Update /etc/default/limine (idempotent)
    remove_limine_vfio_lines
    printf '%s\n%s\n' "$MARKER" "$CMDLINE_LINE" >> "$LIMINE_CONF"

    # 2. Configure /etc/modprobe.d/vfio.conf
    cat > "$VFIO_MODPROBE" <<EOF
${MARKER}
options vfio-pci ids=${GPU_PCI_ID} disable_idle_d3=1
softdep nvidia pre: vfio-pci
softdep nouveau pre: vfio-pci
EOF

    # 3. Load VFIO modules early in initramfs (before 10-chwd.conf loads nvidia)
    cat > "$VFIO_MKINITCPIO" <<EOF
${MARKER}
MODULES+=(vfio_pci vfio vfio_iommu_type1)
EOF

    # 4. Regenerate initramfs and Limine boot entries
    echo "==> Running limine-update..."
    limine-update

    echo ""
    echo "Done! GPU passthrough is now ENABLED."
    echo "Reboot to bind the RTX 3050 (${GPU_PCI_ID}) to vfio-pci for your win11 VM."
}

disable_passthrough() {
    echo "==> Disabling RTX 3050 (${GPU_PCI_ID}) VFIO passthrough..."

    # 1. Remove VFIO kernel parameters from /etc/default/limine
    if [[ -f "$LIMINE_CONF" ]]; then
        remove_limine_vfio_lines
    fi

    # 2. Remove VFIO modprobe and mkinitcpio drop-in configs
    rm -f "$VFIO_MODPROBE" "$VFIO_MKINITCPIO"

    # 3. Regenerate initramfs and Limine boot entries
    echo "==> Running limine-update..."
    limine-update

    echo ""
    echo "Done! GPU passthrough is now DISABLED."
    echo "Reboot to return the RTX 3050 (${GPU_PCI_ID}) to the Linux host."
}

main() {
    local action="${1:-toggle}"

    case "$action" in
        -h|--help)
            usage
            exit 0
            ;;
        status)
            show_status
            exit 0
            ;;
        on|enable)
            require_sudo "$action"
            enable_passthrough
            ;;
        off|disable)
            require_sudo "$action"
            disable_passthrough
            ;;
        toggle)
            require_sudo "$action"
            if is_configured_enabled; then
                disable_passthrough
            else
                enable_passthrough
            fi
            ;;
        *)
            echo "Unknown argument: $action" >&2
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
