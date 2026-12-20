# Tesla on QEMU

Run Tesla's QtCar infotainment UI from a firmware squashfs image inside QEMU.

## Requirements

- Linux with KVM available
- QEMU
- Docker
- `qemu-img`, `mkfs.ext4`, `mkfs.exfat`, `wget`, `ssh-keygen`, `ssh-add`
- A Tesla firmware squashfs image, for example `firmware/2026.2.3.model3.squashfs`

The build script also uses `sudo` to mount disk images and copy files into the generated root filesystem.

## Network Setup

Create the tap interface used by QEMU:

```bash
./create-tap.sh
```

The defaults are:

- Host tap device: `tap0`
- Host IP: `192.168.90.5/24`
- VM IP: `192.168.90.100`

You can override the host-side settings:

```bash
TAP=tap1 HOST_CIDR=192.168.91.5/24 ./create-tap.sh
```

## Build The Disk Image

```bash
./build.sh firmware/2026.2.3.model3.squashfs
```

This creates `out/disk.img`, copies the Tesla root filesystem into it, adds Xorg/Mesa support, installs the input proxy helpers, applies the current QtCar/DRM patches, and caches Alpine boot files under `cache/alpine-iso`.

The QtCar binary patches are firmware-specific. If a checked byte signature does not match, the build stops instead of silently patching an unknown binary.

## Start The VM

```bash
./qemu/start.sh
```

Useful launch overrides:

```bash
RAM=4g SMP=4 RESOLUTION=1920x1200 TAP=tap0 ./qemu/start.sh
```

Supported environment variables:

- `RAM`, default `2g`
- `SMP`, default `2`
- `DISK_IMG`, default `./out/disk.img`
- `KERNEL`, default `./cache/alpine-iso/boot/vmlinuz-lts`
- `INITRD`, default `./cache/alpine-iso/boot/initramfs-lts`
- `TAP`, default `tap0`
- `RESOLUTION`, default `1920x1200`
- `DISPLAY_BACKEND`, default `gtk,gl=on`

## Start Services In The VM

The VM boots with `init=/bin/bash`. From the QEMU serial console, start networking, device setup, Xorg, the input proxy, and sshd:

```bash
/root/start.sh
```

From another terminal, connect over SSH:

```bash
ssh root@192.168.90.100
```

Then start QtCar as the `tesla` user:

```bash
/root/start-qtcar.sh
```

If everything works, the QtCar UI should appear:

![QtCar UI](./docs/qtcar.jpg)

## macOS (Apple Silicon) & Faithful Linux `5.4.302-PLK` Mode

On macOS (`arm64`), build the aligned `5.4.302-PLK` kernel and verified `dm-verity` + `LUKS2` LVM `ivg` images via Docker (OrbStack / Docker Desktop), then boot with TCG + optional virtual TPM 2.0 (`brew install swtpm`):

```bash
# 1. Build Linux 5.4.302-PLK (AppArmor D-Bus/af_unix/SO_PEERSEC, MS_NOSYMFOLLOW, lockdown,
#    TPM 2.0, dm-verity/LUKS2, dummy_hcd/configfs, full stock .ko ABI alignment)
./build-kernel-5.4.sh

# 2. Build immutable out/rootfs.sqsh + dm-verity tree + LUKS2 out/data.luks.img + out/initramfs.cpio.gz
./build-macos.sh /path/to/2026.26.6.5.ice

# Optional: build unpatched strict-audit image (out/rootfs-strict.sqsh + .verity, zero binary patches)
STRICT_AUDIT=1 ./build-macos.sh /path/to/2026.26.6.5.ice

# 3. Boot QEMU (SNAPSHOT=1 keeps data/TPM clean; auto-enables dm-verity, LUKS2, and swtpm TPM 2.0)
SNAPSHOT=1 ./qemu/start-macos.sh

# Optional modes:
#   CAN_SIM=1 SNAPSHOT=1 ./qemu/start-macos.sh        # Auto-start ETH_CAN -> vehiclelink.ko -> vcan0 telemetry
#   STRICT_AUDIT=1 SNAPSHOT=1 ./qemu/start-macos.sh   # Unpatched binaries + pure stock iptables (no SSH, serial ttyS0 only)
#   VERITY=0 LUKS=0 TPM=0 ./qemu/start-macos.sh       # Direct boot without initramfs/verity/LUKS/TPM
```

Inside the serial console (`bash-3.2#`):

```bash
/root/start.sh
```

Then connect via SSH (`ssh -p 2222 root@127.0.0.1`), simulate arbitrary USB devices with `/root/usb-gadget.sh`, inject/dump CAN traffic via `/usr/local/bin/can-gw-sim`, or launch the UI with `/root/start-qtcar.sh`.

## Notes

- Touch input is handled through `x11-input-proxy`, which maps the QEMU USB tablet into X11 clicks and a uinput multitouch device exposed as `/dev/input/touch`.
- QtCar is still missing many surrounding Tesla services, so car graphics, maps, emergency-call UI, and other service-backed features may be absent or incomplete.
- The current image setup uses permissive device permissions inside the VM for convenience. Treat the VM image as a local development artifact.
