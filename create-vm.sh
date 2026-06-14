#!/usr/bin/env bash

# REQUIRED 
# Setup + Packages:
#   - sudo apt install qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst bridge-utils -y
#   - BIOS of server must be set to allow virtualization (Can check if enabled with kvm-ok)
#   - systemctl start libvirtd (enable on startup with: systemctl enable libvirtd) 

#
# create-vm.sh — download an Ubuntu cloud image and provision a KVM/libvirt VM
#                with cloud-init credentials baked in (no "login incorrect").
#
# It seeds the VM with a cloud-init NoCloud datasource that:
#   - sets the `ubuntu` user's password (alphanumeric, to avoid console
#     keyboard-layout mangling of special characters),
#   - enables SSH password auth,
#   - injects your SSH public key if one is found,
#   - disables password expiry so you aren't forced to change it on first login.
#
# Usage:
#   ./create-vm.sh [options]
#
# Options:
#   -n NAME        VM name                         (default: ubuntu-vm)
#   -r RELEASE     Ubuntu codename (noble/jammy/…) (default: noble = 24.04 LTS)
#   -m MEM_MB      RAM in MB                        (default: 2048)
#   -c VCPUS       vCPU count                       (default: 2)
#   -d DISK_GB     Disk size in GB                  (default: 20)
#   -p PASSWORD    ubuntu password (default: random 16-char alphanumeric, printed)
#   -k PUBKEY      Path to SSH public key (default: autodetect ~/.ssh/*.pub)
#   -h             Show this help
#
set -euo pipefail

# ---- defaults ---------------------------------------------------------------
VM_NAME="ubuntu-vm"
RELEASE="noble"          # 24.04 LTS. Use jammy for 22.04, etc.
MEM_MB=2048
VCPUS=2
DISK_GB=20
PASSWORD=""
PUBKEY=""

IMG_DIR="${HOME}/.cache/cloud-images"     # base images cached here
VM_DIR="/var/lib/libvirt/images"          # per-VM disks live here

# ---- helpers ----------------------------------------------------------------
die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo ">> $*"; }

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

# ---- parse args -------------------------------------------------------------
while getopts ":n:r:m:c:d:p:k:h" opt; do
  case "$opt" in
    n) VM_NAME="$OPTARG" ;;
    r) RELEASE="$OPTARG" ;;
    m) MEM_MB="$OPTARG" ;;
    c) VCPUS="$OPTARG" ;;
    d) DISK_GB="$OPTARG" ;;
    p) PASSWORD="$OPTARG" ;;
    k) PUBKEY="$OPTARG" ;;
    h) usage ;;
    :) die "Option -$OPTARG requires an argument." ;;
    *) die "Unknown option -$OPTARG (use -h for help)." ;;
  esac
done

# ---- dependency checks ------------------------------------------------------
MISSING=()
for cmd in qemu-img virt-install cloud-localds virsh; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
# need a downloader
if ! command -v wget >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1; then
  MISSING+=("wget-or-curl")
fi
if ((${#MISSING[@]})); then
  cat >&2 <<EOF
ERROR: missing required tools: ${MISSING[*]}

On Debian/Ubuntu install them with:
  sudo apt update
  sudo apt install -y qemu-kvm libvirt-daemon-system virtinst \\
                      cloud-image-utils wget
  sudo systemctl enable --now libvirtd
  sudo usermod -aG libvirt,kvm "\$USER"   # then log out/in
EOF
  exit 1
fi

# ---- KVM detection (fall back to plain qemu emulation if no /dev/kvm) -------
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  VIRT_TYPE="kvm"
else
  VIRT_TYPE="qemu"
  info "WARNING: /dev/kvm not accessible — using software emulation (slow)."
  info "         If this is a VM, enable nested virtualization for speed."
fi

# ---- password / ssh key -----------------------------------------------------
if [[ -z "$PASSWORD" ]]; then
  # alphanumeric only: avoids the console keyboard-layout problem with symbols
  PASSWORD="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16)"
  GENERATED_PW=1
fi

if [[ -z "$PUBKEY" ]]; then
  for f in "$HOME"/.ssh/id_ed25519.pub "$HOME"/.ssh/id_rsa.pub "$HOME"/.ssh/*.pub; do
    [[ -f "$f" ]] && { PUBKEY="$f"; break; }
  done
fi
PUBKEY_LINE=""
if [[ -n "$PUBKEY" && -f "$PUBKEY" ]]; then
  PUBKEY_LINE="$(cat "$PUBKEY")"
  info "Will inject SSH key: $PUBKEY"
else
  info "No SSH public key found — password login only."
fi

# ---- don't clobber an existing domain ---------------------------------------
if virsh dominfo "$VM_NAME" >/dev/null 2>&1; then
  die "A libvirt domain named '$VM_NAME' already exists.
     Remove it first with:  virsh destroy '$VM_NAME'; virsh undefine '$VM_NAME' --remove-all-storage"
fi

# ---- download base cloud image (cached) -------------------------------------
mkdir -p "$IMG_DIR"
BASE_IMG="${IMG_DIR}/${RELEASE}-server-cloudimg-amd64.img"
IMG_URL="https://cloud-images.ubuntu.com/${RELEASE}/current/${RELEASE}-server-cloudimg-amd64.img"

if [[ -f "$BASE_IMG" ]]; then
  info "Using cached base image: $BASE_IMG"
else
  info "Downloading $IMG_URL"
  if command -v wget >/dev/null 2>&1; then
    wget -O "$BASE_IMG" "$IMG_URL" || { rm -f "$BASE_IMG"; die "download failed (is RELEASE='$RELEASE' a valid codename?)"; }
  else
    curl -fL -o "$BASE_IMG" "$IMG_URL" || { rm -f "$BASE_IMG"; die "download failed (is RELEASE='$RELEASE' a valid codename?)"; }
  fi
fi

# ---- create the per-VM disk (copy of base, resized) -------------------------
# Needs write access to VM_DIR; fall back to a local dir if not permitted.
if [[ ! -w "$VM_DIR" ]]; then
  VM_DIR="${PWD}/vms"
  info "No write access to /var/lib/libvirt/images — using $VM_DIR instead."
fi
mkdir -p "$VM_DIR"
DISK="${VM_DIR}/${VM_NAME}.qcow2"

info "Creating disk $DISK (${DISK_GB}G)"
qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$DISK" "${DISK_GB}G" >/dev/null
# cloud-init's growpart will expand the root filesystem to fill ${DISK_GB}G on boot.

# ---- build cloud-init seed --------------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SEED="${VM_DIR}/${VM_NAME}-seed.iso"

cat > "${WORK}/user-data" <<EOF
#cloud-config
hostname: ${VM_NAME}
ssh_pwauth: true
chpasswd:
  expire: false
  users:
    - name: ubuntu
      password: "${PASSWORD}"
      type: text
EOF

if [[ -n "$PUBKEY_LINE" ]]; then
  cat >> "${WORK}/user-data" <<EOF
ssh_authorized_keys:
  - ${PUBKEY_LINE}
EOF
fi

cat > "${WORK}/meta-data" <<EOF
instance-id: iid-${VM_NAME}
local-hostname: ${VM_NAME}
EOF

info "Building cloud-init seed: $SEED"
cloud-localds "$SEED" "${WORK}/user-data" "${WORK}/meta-data"

# ---- create + boot the VM ---------------------------------------------------
info "Creating VM '$VM_NAME' (${MEM_MB}MB RAM, ${VCPUS} vCPU, virt-type=${VIRT_TYPE})"
virt-install \
  --name "$VM_NAME" \
  --virt-type "$VIRT_TYPE" \
  --memory "$MEM_MB" \
  --vcpus "$VCPUS" \
  --disk path="$DISK",format=qcow2,bus=virtio \
  --disk path="$SEED",device=cdrom \
  --os-variant "ubuntu${RELEASE}" \
  --import \
  --network network=default,model=virtio \
  --graphics none \
  --noautoconsole \
  2>/dev/null \
|| virt-install \
  --name "$VM_NAME" \
  --virt-type "$VIRT_TYPE" \
  --memory "$MEM_MB" \
  --vcpus "$VCPUS" \
  --disk path="$DISK",format=qcow2,bus=virtio \
  --disk path="$SEED",device=cdrom \
  --os-variant generic \
  --import \
  --network network=default,model=virtio \
  --graphics none \
  --noautoconsole
# (second attempt uses --os-variant generic in case osinfo-db doesn't know this release)

# ---- wait for an IP and print connection info -------------------------------
info "VM created. Waiting for it to get an IP (cloud-init runs on first boot)…"
IP=""
for _ in $(seq 1 30); do
  IP="$(virsh domifaddr "$VM_NAME" 2>/dev/null | awk '/ipv4/ {print $4}' | cut -d/ -f1 | head -n1)"
  [[ -n "$IP" ]] && break
  sleep 5
done

echo
echo "============================================================"
echo " VM '$VM_NAME' is up."
echo " Username: ubuntu"
if [[ "${GENERATED_PW:-0}" == "1" ]]; then
  echo " Password: $PASSWORD     <-- generated, save this"
else
  echo " Password: (the one you passed with -p)"
fi
if [[ -n "$IP" ]]; then
  echo " IP:       $IP"
  echo
  echo " Connect with:   ssh ubuntu@$IP"
else
  echo
  echo " No IP detected yet. Find it with:  virsh domifaddr $VM_NAME"
  echo " Or use the serial console:         virsh console $VM_NAME   (Ctrl-] to exit)"
fi
echo
echo " Tip: SSH avoids the console keyboard-mapping issue. If you must use"
echo "      the console and login fails, type the password in the username"
echo "      field first to verify the characters are landing correctly."
echo "============================================================"
