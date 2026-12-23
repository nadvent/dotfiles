#!/usr/bin/env bash
# Set up Linux host side for Linux <-> Windows 11 VM Syncthing + SSH remote build.
# Usage:
#   win-sync-setup.sh [init]                  # Configure SSH key, Syncthing folder, UFW, optional DHCP lease
#   win-sync-setup.sh pair <WIN_ID> [VM_IP]   # Pair Linux Syncthing with Windows VM device ID
#   win-sync-setup.sh status                  # Show current Syncthing, SSH, and UFW status

set -euo pipefail

readonly SYNC_DIR="${AGY_BRIDGE_ROOT:-$HOME/dev/windows}"
readonly FOLDER_ID="${WIN_SYNC_FOLDER_ID:-win-mfc-dev}"
readonly FOLDER_LABEL="${WIN_SYNC_FOLDER_LABEL:-Windows MFC Dev}"
readonly SSH_DIR="${HOME}/.ssh"
readonly SSH_KEY="${SSH_DIR}/id_ed25519_win11"
readonly SSH_CONFIG="${SSH_DIR}/config"
readonly VM_NAME="${WIN_VM_NAME:-win11}"
readonly DEFAULT_VM_IP="${WIN_VM_IP:-192.168.122.100}"
readonly HOST_VIRBR_IP="${HOST_VIRBR_IP:-192.168.122.1}"

usage() {
    cat <<EOF
Usage: $(basename "$0") <command>

Commands:
  init [--no-sudo]           Configure SSH key, Syncthing service & folder, virbr0 UFW rules,
                             and print the ready-to-run Windows setup command. (default)
  ufw                        Add virbr0-only UFW rules for Syncthing (requires sudo).
  pair <WIN_ID> [VM_IP]      Add Windows VM Syncthing device ID and share '${FOLDER_ID}'.
                             VM_IP defaults to ${DEFAULT_VM_IP}.
  pin-ip [VM_IP]             Reserve a static DHCP lease on libvirt 'default' network for '${VM_NAME}'.
  status                     Show Syncthing, SSH, and UFW status.
  -h, --help                 Show this help message.
EOF
}

get_linux_device_id() {
    syncthing cli show system 2>/dev/null \
        | python3 -c "import sys, json; print(json.load(sys.stdin)['myID'])"
}

setup_ssh_key() {
    local vm_ip="${1:-$DEFAULT_VM_IP}"
    local win_user="${WIN_SSH_USER:-$USER}"

    mkdir -p "$SSH_DIR"
    chmod 700 "$SSH_DIR"

    if [[ ! -f "$SSH_KEY" ]]; then
        echo "==> Generating SSH key: ${SSH_KEY}"
        ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -C "linux-host-to-win11-vm"
    else
        echo "==> SSH key already exists: ${SSH_KEY}"
    fi

    touch "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"

    if ! grep -Fq "Host win11-vm" "$SSH_CONFIG"; then
        echo "==> Adding 'Host win11-vm' entry to ${SSH_CONFIG}"
        cat >> "$SSH_CONFIG" <<EOF

# Managed by win-sync-setup.sh (Linux <-> Windows 11 VM MFC build bridge)
Host win11-vm
    HostName ${vm_ip}
    User ${win_user}
    IdentityFile ${SSH_KEY}
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    ConnectTimeout 5
    ServerAliveInterval 15
EOF
    else
        echo "==> 'Host win11-vm' already present in ${SSH_CONFIG} (edit User/HostName there if needed)"
    fi
}

setup_syncthing_linux() {
    echo "==> Enabling and starting syncthing.service (systemd --user)..."
    systemctl --user enable --now syncthing.service

    # Wait briefly for Syncthing REST API to come up
    local i
    for i in $(seq 1 20); do
        if syncthing cli show system >/dev/null 2>&1; then
            break
        fi
        sleep 0.5
    done

    if ! syncthing cli show system >/dev/null 2>&1; then
        echo "ERROR: Syncthing did not respond on its local API after 10s." >&2
        exit 1
    fi

    mkdir -p "$SYNC_DIR"

    if syncthing cli config folders list | grep -Fqx "$FOLDER_ID"; then
        echo "==> Updating existing Syncthing folder '${FOLDER_ID}'..."
        syncthing cli config folders "$FOLDER_ID" fswatcher-enabled set true
        syncthing cli config folders "$FOLDER_ID" fswatcher-delays set 1
        syncthing cli config folders "$FOLDER_ID" ignore-perms set true
    else
        echo "==> Adding Syncthing folder '${FOLDER_ID}' (${SYNC_DIR})..."
        syncthing cli config folders add \
            --id "$FOLDER_ID" \
            --label "$FOLDER_LABEL" \
            --path "$SYNC_DIR" \
            --fswatcher-enabled \
            --fswatcher-delays 1 \
            --ignore-perms
    fi

    # Keep discovery fast and local-friendly
    syncthing cli config options local-ann-enabled set true >/dev/null 2>&1 || true
}

setup_ufw_virbr0() {
    if ! command -v ufw >/dev/null 2>&1; then
        echo "==> ufw not installed; skipping firewall setup."
        return 0
    fi
    echo "==> Allowing Syncthing ports on virbr0 only (requires sudo)..."
    sudo ufw allow in on virbr0 to any port 22000 proto tcp comment "Syncthing VM TCP"
    sudo ufw allow in on virbr0 to any port 22000 proto udp comment "Syncthing VM QUIC"
    sudo ufw allow in on virbr0 to any port 21027 proto udp comment "Syncthing VM local discovery"
}

pin_vm_ip() {
    local vm_ip="${1:-$DEFAULT_VM_IP}"
    if ! command -v virsh >/dev/null 2>&1; then
        echo "==> virsh not found; skipping libvirt DHCP reservation."
        return 0
    fi
    echo "==> Checking '${VM_NAME}' MAC address in libvirt (may require sudo)..."
    local mac
    mac="$(sudo virsh -c qemu:///system domiflist "$VM_NAME" 2>/dev/null | awk '$2 == "network" && $3 == "default" {print $5; exit}')"
    if [[ -z "$mac" ]]; then
        echo "WARN: Could not find a 'default' network interface for VM '${VM_NAME}'. Skipping DHCP pin."
        return 0
    fi

    if sudo virsh -c qemu:///system net-dumpxml default | grep -Fqi "$mac"; then
        echo "==> Static DHCP entry for MAC ${mac} already exists in libvirt 'default' network."
        return 0
    fi

    echo "==> Pinning ${VM_NAME} (${mac}) -> ${vm_ip} in libvirt 'default' network..."
    sudo virsh -c qemu:///system net-update default add ip-dhcp-host \
        "<host mac='${mac}' name='${VM_NAME}' ip='${vm_ip}'/>" \
        --live --config
    echo "==> Done. Reboot '${VM_NAME}' (or run 'ipconfig /renew' in Windows) to receive ${vm_ip}."
}

pair_windows_device() {
    local win_id="${1:-}"
    local vm_ip="${2:-$DEFAULT_VM_IP}"
    if [[ -z "$win_id" ]]; then
        echo "ERROR: Missing Windows Syncthing Device ID." >&2
        echo "Usage: $(basename "$0") pair <WINDOWS_DEVICE_ID> [VM_IP]" >&2
        exit 1
    fi

    echo "==> Registering Windows VM device (${win_id}) at tcp://${vm_ip}:22000..."
    if ! syncthing cli config devices list | grep -Fqx "$win_id"; then
        syncthing cli config devices add \
            --device-id "$win_id" \
            --name "win11-vm" \
            --addresses "tcp://${vm_ip}:22000,dynamic" \
            --compression never
    else
        echo "==> Device already registered; ensuring address and folder share..."
    fi

    if ! syncthing cli config folders "$FOLDER_ID" devices list | grep -Fqx "$win_id"; then
        syncthing cli config folders "$FOLDER_ID" devices add --device-id "$win_id"
    fi

    echo "==> Paired! Syncthing will now sync ${SYNC_DIR} <-> C:\\dev\\windows over virbr0."
    echo "    Check status with: $(basename "$0") status"
}

show_status() {
    echo "=== Syncthing Service ==="
    systemctl --user is-active syncthing.service || true
    if syncthing cli show system >/dev/null 2>&1; then
        echo "Linux Device ID: $(get_linux_device_id)"
    fi
    echo ""
    echo "=== Bridge Status ==="
    python3 -c '
import json, os, sys
sys.path.insert(0, os.path.expanduser("~/dev/windows/.agents/scripts"))
import bridge_mcp
print(json.dumps(bridge_mcp.handle_tool_call("bridge_status", {"check_ssh": True}), indent=2))
'
}

cmd_init() {
    local skip_sudo=0
    if [[ "${1:-}" == "--no-sudo" ]]; then
        skip_sudo=1
    fi

    setup_ssh_key "$DEFAULT_VM_IP"
    setup_syncthing_linux
    if ((skip_sudo == 0)); then
        setup_ufw_virbr0
    else
        echo "==> Skipping UFW setup (--no-sudo). Run 'win-sync-setup.sh ufw' later."
    fi

    local linux_id pub_key
    linux_id="$(get_linux_device_id)"
    pub_key="$(cat "${SSH_KEY}.pub")"

    echo ""
    echo "========================================================================"
    echo "Linux host setup complete!"
    echo ""
    echo "Linux Syncthing Device ID: ${linux_id}"
    echo "SSH Public Key:            ${pub_key}"
    echo ""
    echo "Optional: pin win11 VM to ${DEFAULT_VM_IP} on virbr0:"
    echo "  win-sync-setup.sh pin-ip ${DEFAULT_VM_IP}"
    echo ""
    echo "Next, copy setup-windows.ps1 into the Windows 11 VM and run it in an"
    echo "ELEVATED PowerShell prompt:"
    echo ""
    echo "  powershell -ExecutionPolicy Bypass -File .\\setup-windows.ps1 -LinuxDeviceId \"${linux_id}\" -LinuxHostIp \"${HOST_VIRBR_IP}\" -SshPublicKey \"${pub_key}\""
    echo ""
    echo "When setup-windows.ps1 finishes, it will print the Windows Device ID."
    echo "Finish pairing on Linux with:"
    echo "  win-sync-setup.sh pair <WINDOWS_DEVICE_ID> ${DEFAULT_VM_IP}"
    echo "========================================================================"
}

main() {
    local cmd="${1:-init}"
    shift || true
    case "$cmd" in
        -h|--help)
            usage
            ;;
        init)
            cmd_init "$@"
            ;;
        ufw)
            setup_ufw_virbr0
            ;;
        pair)
            pair_windows_device "$@"
            ;;
        pin-ip)
            pin_vm_ip "$@"
            ;;
        status)
            show_status
            ;;
        *)
            echo "Unknown command: $cmd" >&2
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
