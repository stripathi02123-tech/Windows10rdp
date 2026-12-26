#!/usr/bin/env bash
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
ISO_PATH="${ISO_PATH:-/iso/os.iso}"
NOVNC_WEB="${NOVNC_WEB:-/usr/share/novnc}"
DISK_PATH="${DATA_DIR}/disk.qcow2"
DISK_SIZE="${VM_DISK_SIZE:-100G}"
KVM_MODE="${KVM_MODE:-auto}"
FORCE_INSTALL="${FORCE_INSTALL:-0}"
ENABLE_RDP="${ENABLE_RDP:-0}"

log() {
  printf '%s\n' "$*"
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

[[ "$KVM_MODE" =~ ^(auto|yes|no)$ ]] || die "KVM_MODE must be auto, yes, or no."
[[ "$FORCE_INSTALL" =~ ^(0|1)$ ]] || die "FORCE_INSTALL must be 0 or 1."
[[ "$ENABLE_RDP" =~ ^(0|1)$ ]] || die "ENABLE_RDP must be 0 or 1."
[[ "$DISK_SIZE" =~ ^[1-9][0-9]*[KMGT]?$ ]] || die "VM_DISK_SIZE must be a positive size such as 100G."

for command_name in qemu-system-x86_64 qemu-img websockify numfmt; do
  command -v "$command_name" >/dev/null 2>&1 || die "Required command not found: $command_name"
done

[ -f "${NOVNC_WEB}/vnc.html" ] || die "noVNC web files not found at ${NOVNC_WEB}."
mkdir -p "$DATA_DIR"

# Probe KVM by starting a tiny, paused QEMU instance. A device node alone is
# not sufficient: permissions, nested virtualization, and kernel support matter.
kvm_probe() {
  [ -c /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ] || return 1

  local probe_dir pid
  probe_dir=$(mktemp -d) || return 1

  if qemu-system-x86_64 \
      -enable-kvm \
      -machine accel=kvm \
      -cpu host \
      -m 256M \
      -display none \
      -S \
      -daemonize \
      -pidfile "${probe_dir}/qemu.pid" \
      >/dev/null 2>&1; then
    if [ -s "${probe_dir}/qemu.pid" ]; then
      pid=$(cat "${probe_dir}/qemu.pid")
      kill "$pid" 2>/dev/null || true
      rm -rf "$probe_dir"
      return 0
    fi
  fi

  rm -rf "$probe_dir"
  return 1
}

ACCEL="tcg"
CPU_ARG="qemu64"
if [ "$KVM_MODE" != "no" ]; then
  if kvm_probe; then
    ACCEL="kvm"
    CPU_ARG="host"
    log "KVM acceleration is available."
  elif [ "$KVM_MODE" = "yes" ]; then
    die "KVM was requested with KVM_MODE=yes, but /dev/kvm is not usable by QEMU."
  else
    log "KVM is unavailable; using slower TCG emulation."
  fi
else
  log "KVM is disabled by KVM_MODE=no; using TCG emulation."
fi

DEFAULT_MEMORY="2G"
DEFAULT_CPUS=1
if [ "$ACCEL" = "kvm" ]; then
  DEFAULT_MEMORY="4G"
  DEFAULT_CPUS=2
fi

HOST_CPUS=$(nproc)
[ "$HOST_CPUS" -ge 1 ] || HOST_CPUS=1
if [ "$DEFAULT_CPUS" -gt "$HOST_CPUS" ]; then
  DEFAULT_CPUS=$HOST_CPUS
fi

MEMORY="${VM_MEMORY:-$DEFAULT_MEMORY}"
CPUS="${VM_CPUS:-$DEFAULT_CPUS}"
[[ "$MEMORY" =~ ^[1-9][0-9]*[KMGT]?$ ]] || die "VM_MEMORY must be a positive size such as 4G or 12288M."
[[ "$CPUS" =~ ^[1-9][0-9]*$ ]] || die "VM_CPUS must be a positive integer."

if ! MEMORY_BYTES=$(numfmt --from=iec "$MEMORY" 2>/dev/null); then
  die "Could not parse VM_MEMORY=$MEMORY."
fi
[[ "$MEMORY_BYTES" =~ ^[0-9]+$ ]] || die "Could not parse VM_MEMORY=$MEMORY."

host_memory_bytes() {
  local value key rest

  # Prefer the container/cgroup limit when one is available.
  if [ -r /sys/fs/cgroup/memory.max ]; then
    value=$(cat /sys/fs/cgroup/memory.max)
    if [[ "$value" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$value"
      return 0
    fi
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    value=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
    if [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -lt 9223372036854771712 ]; then
      printf '%s\n' "$value"
      return 0
    fi
  fi

  while read -r key value rest; do
    if [ "$key" = "MemTotal:" ]; then
      [[ "$value" =~ ^[0-9]+$ ]] || return 1
      printf '%s\n' "$((value * 1024))"
      return 0
    fi
  done < /proc/meminfo
  return 1
}

if ! HOST_MEMORY_BYTES=$(host_memory_bytes); then
  die "Could not determine host/container memory size."
fi
if [ "$MEMORY_BYTES" -ge "$HOST_MEMORY_BYTES" ]; then
  die "VM_MEMORY=$MEMORY is not smaller than the available host/container memory. Choose a smaller VM_MEMORY value."
fi
if [ "$MEMORY_BYTES" -gt $((HOST_MEMORY_BYTES / 2)) ]; then
  log "Warning: the VM uses more than half of the available host/container memory."
fi
if [ "$CPUS" -gt "$HOST_CPUS" ]; then
  log "Warning: VM_CPUS=$CPUS exceeds the $HOST_CPUS host CPUs visible to this container."
fi

DISK_EXISTED=0
[ -e "$DISK_PATH" ] && DISK_EXISTED=1
BOOT_FROM_ISO=0
if [ "$FORCE_INSTALL" = "1" ] || [ "$DISK_EXISTED" -eq 0 ]; then
  BOOT_FROM_ISO=1
fi

# Validate an existing disk without ever deleting user data.
if [ "$DISK_EXISTED" -eq 1 ]; then
  qemu-img info "$DISK_PATH" >/dev/null 2>&1 || die "Existing disk is not a valid qcow2 image: $DISK_PATH"
fi

prepare_iso() {
  local tmp

  if [ -n "${ISO_SHA256:-}" ] && [[ ! "$ISO_SHA256" =~ ^[[:xdigit:]]{64}$ ]]; then
    die "ISO_SHA256 must be a 64-character SHA-256 hash."
  fi
  ISO_SHA256="${ISO_SHA256:-}"
  ISO_SHA256="${ISO_SHA256,,}"

  # A user-supplied ISO is trusted unless a checksum was explicitly provided.
  if [ -s "$ISO_PATH" ] && [ -z "$ISO_SHA256" ]; then
    return 0
  fi

  if [ -s "$ISO_PATH" ] && [ -n "$ISO_SHA256" ]; then
    if printf '%s  %s\n' "$ISO_SHA256" "$ISO_PATH" | sha256sum -c --status; then
      return 0
    fi
  fi

  [ -n "${ISO_URL:-}" ] || die "Windows ISO not found or invalid at $ISO_PATH. Mount your licensed ISO, or set ISO_URL and ISO_SHA256."
  [ -n "$ISO_SHA256" ] || die "ISO_SHA256 is required when ISO_URL is used."
  command -v wget >/dev/null 2>&1 || die "wget is required for ISO_URL downloads."
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required for ISO verification."

  mkdir -p "$(dirname "$ISO_PATH")"
  tmp=$(mktemp "${ISO_PATH}.download.XXXXXX") || die "Could not create a temporary ISO download file."
  log "Downloading Windows ISO (the download will be verified before use)..."
  if ! wget -q --show-progress --timeout=60 --tries=3 -O "$tmp" "$ISO_URL"; then
    rm -f "$tmp"
    die "ISO download failed; the partial download was discarded."
  fi
  if ! printf '%s  %s\n' "$ISO_SHA256" "$tmp" | sha256sum -c --status; then
    rm -f "$tmp"
    die "ISO checksum mismatch; the download was discarded."
  fi
  mv -f "$tmp" "$ISO_PATH"
  log "ISO checksum verified."
}

if [ "$BOOT_FROM_ISO" -eq 1 ]; then
  prepare_iso
  BOOT_ORDER="d,c"
  log "Booting the Windows installer from the ISO."
else
  BOOT_ORDER="c"
  log "Booting the existing Windows disk. Set FORCE_INSTALL=1 to boot the ISO again."
fi

if [ "$DISK_EXISTED" -eq 0 ]; then
  log "Creating a $DISK_SIZE virtual disk at $DISK_PATH."
  qemu-img create -f qcow2 "$DISK_PATH" "$DISK_SIZE" >/dev/null
fi

NETDEV="user,id=net0"
if [ "$ENABLE_RDP" = "1" ]; then
  NETDEV="${NETDEV},hostfwd=tcp::3389-:3389"
fi

QEMU_ARGS=(
  -machine "q35,accel=${ACCEL}"
  -cpu "$CPU_ARG"
  -m "$MEMORY"
  -smp "$CPUS"
  -vga std
  -usb
  -device usb-tablet
  -boot "order=${BOOT_ORDER},menu=on"
  -drive "file=${DISK_PATH},format=qcow2"
  -netdev "$NETDEV"
  -device e1000,netdev=net0
  -vnc 127.0.0.1:0
  -name Windows10_VM
)
if [ "$ACCEL" = "kvm" ]; then
  QEMU_ARGS=(-enable-kvm "${QEMU_ARGS[@]}")
fi
if [ "$BOOT_FROM_ISO" -eq 1 ]; then
  QEMU_ARGS+=(-drive "file=${ISO_PATH},media=cdrom,readonly=on,format=raw")
fi

QEMU_PID=""
WEBSOCKIFY_PID=""

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if [ -n "$WEBSOCKIFY_PID" ]; then
    kill "$WEBSOCKIFY_PID" 2>/dev/null || true
  fi
  if [ -n "$QEMU_PID" ]; then
    kill "$QEMU_PID" 2>/dev/null || true
  fi
  if [ -n "$WEBSOCKIFY_PID" ]; then
    wait "$WEBSOCKIFY_PID" 2>/dev/null || true
  fi
  if [ -n "$QEMU_PID" ]; then
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

port_open() {
  local port=$1
  (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null
}

wait_for_port() {
  local pid=$1 port=$2 i
  for ((i = 0; i < 30; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      return 1
    fi
    if port_open "$port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

log "Starting Windows 10 VM with $CPUS CPU core(s), $MEMORY RAM, and $ACCEL acceleration."
qemu-system-x86_64 "${QEMU_ARGS[@]}" &
QEMU_PID=$!

if ! wait_for_port "$QEMU_PID" 5900; then
  die "QEMU exited or did not open VNC port 5900. Check the QEMU output above."
fi

websockify --web "$NOVNC_WEB" 0.0.0.0:6080 127.0.0.1:5900 &
WEBSOCKIFY_PID=$!
if ! wait_for_port "$WEBSOCKIFY_PID" 6080; then
  die "websockify exited or did not open port 6080."
fi

log "============================================================"
log "noVNC: http://localhost:6080/vnc.html"
if [ "$ENABLE_RDP" = "1" ]; then
  log "RDP forwarding is enabled on container port 3389. Enable RDP in Windows and publish it only to a trusted interface."
else
  log "RDP forwarding is disabled. Set ENABLE_RDP=1 and enable RDP in Windows if needed."
fi
log "============================================================"

# If either required process exits, stop the container instead of leaving a
# healthy-looking container with a dead VM or dead web console.
set +e
wait -n "$QEMU_PID" "$WEBSOCKIFY_PID"
STATUS=$?
set -e
log "A required process exited (status $STATUS); stopping the container." >&2
exit "$STATUS"
