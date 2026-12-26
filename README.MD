# Windows 10 in Docker

Run Windows 10 in a QEMU virtual machine inside Docker, with noVNC access in a browser. KVM is used when it is actually available; otherwise the container falls back to slower TCG emulation.

## Features

- Automatic KVM probing with a TCG fallback
- Configurable VM memory, CPU count, and disk size
- Persistent qcow2 disk storage
- noVNC web console at `/vnc.html`
- Optional RDP forwarding (Windows RDP must be enabled in the guest)
- Verified optional ISO downloads; no untrusted ISO is downloaded by default
- Startup fails visibly if QEMU or websockify exits

## Requirements

- Linux host with Docker
- A licensed Windows 10 ISO
- Enough host memory and disk space for the VM
- KVM is optional, but recommended for usable performance

The default VM allocation is **4 GB RAM / 2 CPUs with KVM** and **2 GB RAM / 1 CPU with TCG**. Use a larger allocation only when the host has enough resources.

## Quick start

### 1. Clone and build

```bash
git clone https://github.com/stripathi02123-tech/Windows10rdp.git
cd Windows10rdp
docker build -t windows10-vm .
```

### 2. Provide a Windows ISO

Put a licensed ISO at `./Windows10.iso`, or replace that path with your ISO's location. The ISO is mounted read-only.

### 3. Start the VM

For a local machine or VPS, bind noVNC to localhost:

```bash
docker run -d --name windows10-vm \
  -v "$PWD/Windows10.iso:/iso/os.iso:ro" \
  -v windows_data:/data \
  -p 127.0.0.1:6080:6080 \
  windows10-vm
```

Open **http://127.0.0.1:6080/vnc.html** and follow the Windows installer.

For Codespaces, use its private port forwarding instead:

```bash
docker run -d --name windows10-vm \
  -v "$PWD/Windows10.iso:/iso/os.iso:ro" \
  -v windows_data:/data \
  -p 6080:6080 \
  windows10-vm
```

Then open the forwarded port **6080** in Codespaces and use `/vnc.html`.

If you already use a named ISO volume, mount it at `/iso` and place the ISO at `/iso/os.iso` inside that volume instead of using the bind mount above.

## KVM and larger VMs

Pass `--device /dev/kvm` only on a host where KVM is available. The startup script probes KVM rather than trusting the device node alone. If probing fails, it uses TCG unless `KVM_MODE=yes` is set.

To request a larger VM on a suitable host:

```bash
docker run -d --name windows10-vm \
  --device /dev/kvm \
  -e VM_MEMORY=12G \
  -e VM_CPUS=4 \
  -v "$PWD/Windows10.iso:/iso/os.iso:ro" \
  -v windows_data:/data \
  -p 127.0.0.1:6080:6080 \
  windows10-vm
```

The script rejects a VM allocation that is not smaller than the available host/container memory. It warns when the allocation is large relative to that memory.

To require KVM instead of falling back to TCG, add `-e KVM_MODE=yes`.

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `VM_MEMORY` | `4G` with KVM, `2G` with TCG | QEMU memory size, for example `4G`, `8G`, or `12288M` |
| `VM_CPUS` | `2` with KVM, `1` with TCG | Number of virtual CPUs; defaults are reduced to the visible host CPU count |
| `VM_DISK_SIZE` | `100G` | Size used only when creating a new qcow2 disk |
| `KVM_MODE` | `auto` | `auto` probes and falls back, `yes` requires KVM, `no` forces TCG |
| `FORCE_INSTALL` | `0` | Set to `1` to boot the ISO even when a disk already exists |
| `ENABLE_RDP` | `0` | Set to `1` to add QEMU's host port forward for guest port 3389 |
| `ISO_PATH` | `/iso/os.iso` | ISO file used when booting the installer |
| `ISO_URL` | empty | Optional ISO download URL; no URL is downloaded by default |
| `ISO_SHA256` | empty | Required with `ISO_URL`; also verifies an existing ISO when supplied |

### ISO downloads

For automatic downloads, use a named volume for `/iso` and provide both the URL and its expected SHA-256 hash:

```bash
docker run -d --name windows10-vm \
  -e ISO_URL="$ISO_URL" \
  -e ISO_SHA256="$ISO_SHA256" \
  -v windows_iso:/iso \
  -v windows_data:/data \
  -p 127.0.0.1:6080:6080 \
  windows10-vm
```

The file is downloaded to a temporary path, checked with `sha256sum`, and moved into place only after verification. Failed or mismatched downloads are discarded. A user-supplied ISO is used as-is unless `ISO_SHA256` is provided.

### Installation and reinstallation

On the first run, when no disk exists, the VM boots from the ISO. Later runs boot the existing disk. If you need to reinstall, either:

- start with `-e FORCE_INSTALL=1`, or
- remove the old `windows_data` volume after confirming you no longer need its data.

The ISO is not required for subsequent disk boots, so it can be unmounted after installation.

## RDP (optional)

RDP forwarding is disabled by default. To enable QEMU's forwarding, add:

```bash
-e ENABLE_RDP=1 -p 127.0.0.1:3389:3389
```

You must also enable Remote Desktop in Windows and allow it through the Windows firewall. Some Windows editions, including Home editions, do not provide an RDP server. Use noVNC if RDP is unavailable.

## Security

noVNC/websockify does not provide authentication or TLS in this setup. Do not publish port 6080 to a public interface on an untrusted network.

For a VPS, keep the host binding on localhost and create an SSH tunnel:

```bash
ssh -L 6080:127.0.0.1:6080 user@vps
```

Then open **http://localhost:6080/vnc.html** on your local machine. Apply the same approach to RDP. Codespaces' private forwarded ports are a separate, authenticated access path.

The container's noVNC listener must be reachable through Docker's container network; the localhost binding in the `docker run` command is the host-side security boundary.

## Troubleshooting

```bash
docker logs -f windows10-vm
docker exec windows10-vm netstat -ltnp
```

Expected listeners inside the container are QEMU on `127.0.0.1:5900` and websockify on port `6080`. If QEMU or websockify exits, the container now stops and reports the failure instead of remaining apparently healthy.

To check basic KVM device access on the host:

```bash
ls -l /dev/kvm
docker run --rm --device /dev/kvm --entrypoint /bin/bash windows10-vm -c \
  'test -r /dev/kvm && test -w /dev/kvm && echo "KVM device accessible"'
```

See `LICENSE` for the repository's license terms.
