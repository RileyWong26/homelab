#!/usr/bin/env bash
#
# create-vm.sh — provision a libvirt/KVM guest from an Ubuntu live-server ISO.
#
# Wraps virt-install with sane defaults and parameters for RAM, vCPUs and disk
# size. Also handles the two things that bit us during setup:
#   - auto-detects the kernel/initrd paths inside the ISO, so you don't hit
#     "couldn't find kernel for install tree"
#   - warns up front about the qemu/libvirt-qemu home-directory permission trap
#
# Run as a user in the 'libvirt' group (or with sudo) since it uses qemu:///system.
# ISO Path is /var/lib/libvirt/images/ubuntu-26.04-live-server-amd64.iso 
#
# REQUIRED 
# Packages:
#   - sudo apt install qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst bridge-utils -y
#   - BIOS of server must be set to allow virtualization (Can check with kvm-ok)
#   - systemctl start libvirtd (enable on startup with: systemctl enable libvirtd) 

set -euo pipefail

# ---- defaults ---------------------------------------------------------------
NAME="vm1"
RAM_MB=4096
VCPUS=2
DISK_GB=40
OS_VARIANT="ubuntu24.04"
NETWORK="default"
ISO=""
DISK_PATH=""
KERNEL=""
INITRD=""
FORCE=0
POOL_DIR="/var/lib/libvirt/images"

usage() {
  cat <<'EOF'
Usage: create-vm.sh --iso PATH [options]

Required:
  -i, --iso PATH         Path to the Ubuntu live-server ISO.

Options:
  -n, --name NAME        VM name                 (default: vm1)
  -r, --ram MB           Memory in MB            (default: 4096)
  -c, --vcpus N          Number of vCPUs         (default: 2)
  -d, --disk GB          Disk size in GB         (default: 40)
      --disk-path PATH   Full qcow2 path         (default: POOL/NAME.qcow2)
      --os-variant V     libosinfo variant       (default: ubuntu24.04)
      --network NET      libvirt network         (default: default)
      --kernel PATH      Kernel path inside ISO  (default: auto-detect)
      --initrd PATH      Initrd path inside ISO  (default: auto-detect)
  -f, --force            Overwrite an existing disk image
  -h, --help             Show this help

Examples:
  create-vm.sh --iso /var/lib/libvirt/images/ubuntu-24.04-live-server-amd64.iso
  create-vm.sh -n web01 -r 8192 -c 4 -d 80 \
      -i /var/lib/libvirt/images/ubuntu-24.04-live-server-amd64.iso
EOF
}

# ---- arg parsing ------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)     NAME="$2";       shift 2 ;;
    -r|--ram)      RAM_MB="$2";     shift 2 ;;
    -c|--vcpus)    VCPUS="$2";      shift 2 ;;
    -d|--disk)     DISK_GB="$2";    shift 2 ;;
    --disk-path)   DISK_PATH="$2";  shift 2 ;;
    --os-variant)  OS_VARIANT="$2"; shift 2 ;;
    --network)     NETWORK="$2";    shift 2 ;;
    --kernel)      KERNEL="$2";     shift 2 ;;
    --initrd)      INITRD="$2";     shift 2 ;;
    -i|--iso)      ISO="$2";        shift 2 ;;
    -f|--force)    FORCE=1;         shift   ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

die()  { echo "ERROR: $*" >&2; exit 1; }
note() { echo ">> $*"; }

# ---- validation -------------------------------------------------------------
[[ -n "$ISO" ]] || { usage; die "--iso is required."; }
[[ -f "$ISO" ]] || die "ISO not found: $ISO"
command -v virt-install >/dev/null 2>&1 || die "virt-install not installed."

for pair in "RAM:$RAM_MB" "vCPUs:$VCPUS" "disk:$DISK_GB"; do
  val="${pair#*:}"; key="${pair%%:*}"
  [[ "$val" =~ ^[0-9]+$ && "$val" -gt 0 ]] \
    || die "$key must be a positive integer (got '$val')."
done

[[ -e /dev/kvm ]] || note "WARNING: /dev/kvm not present — VM will run without KVM acceleration."

# default disk path derived from the VM name
DISK_PATH="${DISK_PATH:-$POOL_DIR/$NAME.qcow2}"

if [[ -e "$DISK_PATH" ]]; then
  if [[ "$FORCE" -eq 1 ]]; then
    note "Removing existing disk image: $DISK_PATH"
    rm -f "$DISK_PATH" || die "Could not remove $DISK_PATH (try sudo)."
  else
    die "Disk image already exists: $DISK_PATH  (use --force to overwrite)"
  fi
fi

# warn about the home-dir traversal trap that makes qemu fail with Permission denied
case "$ISO" in
  "$POOL_DIR"/*) : ;;
  /home/*)
    note "WARNING: ISO is under /home. qemu runs as 'libvirt-qemu' and often can't"
    note "         traverse home dirs (mode 0750). If you get 'Permission denied',"
    note "         move the ISO into $POOL_DIR, or run:"
    note "           chmod o+x \"\$(dirname \"$ISO\")\" && chmod o+r \"$ISO\""
    ;;
esac

# ---- auto-detect kernel / initrd inside the ISO -----------------------------
detect_boot_files() {
  local listing=""
  if command -v bsdtar >/dev/null 2>&1; then
    listing=$(bsdtar tf "$ISO" 2>/dev/null || true)
  elif command -v 7z >/dev/null 2>&1; then
    listing=$(7z l -slt "$ISO" 2>/dev/null | sed -n 's/^Path = //p' || true)
  fi
  [[ -n "$listing" ]] || return 1
  [[ -n "$KERNEL" ]] || KERNEL=$(printf '%s\n' "$listing" \
      | grep -iE '(^|/)casper/vmlinuz' | head -1 | sed 's#^\./##; s#^/##')
  [[ -n "$INITRD" ]] || INITRD=$(printf '%s\n' "$listing" \
      | grep -iE '(^|/)casper/initrd'  | head -1 | sed 's#^\./##; s#^/##')
}

detect_boot_files || note "Could not inspect ISO (install 'bsdtar' or '7z' to auto-detect); using defaults."

# fall back to the standard live-server layout
KERNEL="${KERNEL:-casper/vmlinuz}"
INITRD="${INITRD:-casper/initrd}"

# ---- summary ----------------------------------------------------------------
cat <<EOF
Creating VM:
  name         $NAME
  ram          ${RAM_MB} MB
  vcpus        $VCPUS
  disk         ${DISK_GB} GB  -> $DISK_PATH
  os-variant   $OS_VARIANT
  network      $NETWORK
  iso          $ISO
  kernel       $KERNEL
  initrd       $INITRD
EOF

# ---- run --------------------------------------------------------------------
exec virt-install \
  --name "$NAME" \
  --ram "$RAM_MB" \
  --vcpus "$VCPUS" \
  --disk "path=$DISK_PATH,size=$DISK_GB" \
  --os-variant "$OS_VARIANT" \
  --network "network=$NETWORK" \
  --graphics none \
  --console pty,target_type=serial \
  --location "$ISO,kernel=$KERNEL,initrd=$INITRD" \
  --extra-args "console=ttyS0,115200n8"
