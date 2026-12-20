# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Tesla-QEMU emulates Tesla's infotainment system (QtCar UI and core OS/USB/security stack) using QEMU virtualization. It extracts Tesla firmware from squashFS/ICE images and combines it with X11, Mesa/VirGL or Mesa `llvmpipe`, touch input proxying, and optionally a faithful `5.4.302-PLK` kernel.

## Key Commands

### macOS (Apple Silicon) & Faithful Linux `5.4.302-PLK` Mode

```bash
# 1. Build Linux 5.4.302-PLK (AppArmor D-Bus/af_unix/SO_PEERSEC, MS_NOSYMFOLLOW, lockdown,
#    TPM 2.0, dm-verity/LUKS2, dummy_hcd/configfs, stock .ko ABI: NR_CPUS=4, IA32_EMULATION=n, IPV6=n, XFRM=n)
./build-kernel-5.4.sh

# 2. Build immutable out/rootfs.sqsh + dm-verity + LUKS2 out/data.luks.img + out/initramfs.cpio.gz + can-gw-sim
./build-macos.sh /path/to/2026.26.6.5.ice

# Optional: build unpatched strict-audit image (out/rootfs-strict.sqsh + .verity)
STRICT_AUDIT=1 ./build-macos.sh /path/to/2026.26.6.5.ice

# 3. Boot QEMU with TCG (SNAPSHOT=1 keeps data/TPM clean; auto-enables dm-verity, LUKS2, and swtpm TPM 2.0)
SNAPSHOT=1 ./qemu/start-macos.sh

# Optional modes:
#   CAN_SIM=1 SNAPSHOT=1 ./qemu/start-macos.sh        # Start ETH_CAN UDP -> vehiclelink.ko -> vcan0 telemetry
#   STRICT_AUDIT=1 SNAPSHOT=1 ./qemu/start-macos.sh   # Pure stock iptables, no sshd, unpatched UI binaries

# Inside VM serial console (bash-3.2#):
/root/start.sh

# SSH from host (user-mode SLIRP port forward; disabled under STRICT_AUDIT=1):
ssh -p 2222 root@127.0.0.1

# Inside VM: simulate arbitrary USB gadgets or CAN frames:
/root/usb-gadget.sh status
/usr/local/bin/can-gw-sim --dump vcan0 5

# Inside VM: start QtCar UI (runs as tesla user):
/root/start-qtcar.sh
```

### Linux (KVM + Alpine kernel) Mode

```bash
# Network setup (once per session)
sudo ip tuntap add dev tap0 mode tap
sudo ip link set tap0 up
sudo ip addr add 192.168.90.5/24 dev tap0

# Build QEMU ext4 disk image from firmware
./build.sh firmware/2024.20.9.mcu2

# Start the VM
./qemu/start.sh

# SSH into VM (password: root)
ssh root@192.168.90.100

# Inside VM: start services, X11, and SSH daemon
/root/start.sh

# Inside VM: start QtCar UI (runs as tesla user)
/root/start-qtcar.sh
```

## Architecture

```
macOS / Faithful mode (QEMU TCG, 4GB RAM, 4 CPUs + swtpm TPM 2.0):
└── Linux 5.4.302-PLK (vmlinuz-5.4.302-PLK + out/initramfs.cpio.gz)
    ├── /dev/vda + /dev/vdc -> dm-verity (/dev/mapper/verityroot, squashfs ro, stock Tesla .ko & libs intact)
    ├── /dev/vdb -> LUKS2 (/dev/mapper/data_crypt) -> LVM ivg (var, log, home, gamesusr, gamesvar)
    ├── TPM 2.0 (/dev/tpm0, /dev/tpmrm0 via swtpm)
    └── runit services (syslog, dbus, udev, mounterd/minijail0, QtCarServer, Xorg, gst-register, gvfsd, QtCarMediaServerV2)
        ├── Stock Tesla .ko modules: usbhid, hid-generic, usb-storage, vehiclelink, exfat, snd-usb-*, cdc-acm
        └── Xorg + VirtIO GPU (2D) + Mesa llvmpipe + x11-input-proxy -> QtCar

Linux / KVM mode (QEMU KVM, 2GB RAM, 2 CPUs):
└── Alpine Linux Kernel + initramfs
    └── Root filesystem (out/disk.img, ext4)
        └── Xorg + VirtIO GPU + Mesa/VirGL -> QtCar
```

### Key Directories & Scripts

- `build-kernel-5.4.sh` + `patches/apparmor-5.4-dbus-af_unix.patch` + `docker/Dockerfile.kernel-builder` - Cross-compiles `cache/kernel-5.4.302-PLK/vmlinuz-5.4.302-PLK`
- `build-macos.sh` + `docker/Dockerfile.macos-builder` - Builds immutable `out/rootfs.sqsh` (or `rootfs-strict.sqsh`), `.verity`/`.roothash`, LUKS2 `out/data.luks.img`, `out/initramfs.cpio.gz`, and static helpers (`touch-proxy`, `x11-input-proxy`, `can-gw-sim`)
- `qemu/start-macos.sh` - Boots macOS TCG QEMU with auto `dm-verity`, `LUKS2`, `swtpm` TPM 2.0, `STRICT_AUDIT=1`, `CAN_SIM=1`, `SNAPSHOT=1`, `qemu-xhci`, and SSH on `127.0.0.1:2222`
- `build.sh` + `qemu/start.sh` - Original Linux KVM + ext4 build and launcher
- `out/` - Build outputs (`rootfs.sqsh`, `rootfs-strict.sqsh`, `*.verity`, `*.roothash`, `data.luks.img`, `data.img`, `initramfs.cpio.gz`, `luks-lab.key`, compiled helpers)
- `cache/` - Cached kernel build (`kernel-5.4.302-PLK/`), SSH host keys, Ubuntu/Alpine caches
- `tools/` - Native C helpers (`touch-proxy.c`, `x11-input-proxy.c`, `vblank-fix.c`, `can-gw-sim.c`)
- `rootfs/` - Scripts and configs copied into VM images during build
  - `rootfs/root/start.sh` - VM init: mounts (`nosymfollow`, LVM `ivg` over LUKS2 or raw `/dev/vdb`, cgroups, debugfs, AppArmor, sysctl, `/sbin/firewall`), stock Tesla `.ko` modules (`usbhid`, `hid-generic`, `usb-storage`, `vehiclelink`), `runit` supervisors, `x11-input-proxy`, `Xorg`, `can-gw-sim`, `sshd` (skipped under `STRICT_AUDIT=1`)
  - `rootfs/root/start-qtcar.sh` - Launches `/home/tesla/start.sh` via `bash` (compatible with `/home` mounted `noexec`)
  - `rootfs/root/usb-gadget.sh` - `dummy_hcd` + `configfs` virtual USB device simulator
  - `rootfs/home/tesla/start.sh` - QtCar launcher with VirGL / `llvmpipe` auto-detection (`/run/qemu-gl-mode`)

## QtCar Environment

- `DISPLAY=:0`
- `LD_LIBRARY_PATH=/usr/tesla/UI/lib:/usr/lib:/lib`
- `LIBGL_DRIVERS_PATH=/usr/lib/dri`
- Auto-selects `MESA_LOADER_DRIVER_OVERRIDE=virtio_gpu_dri` on VirGL or `LIBGL_ALWAYS_SOFTWARE=1` + `GALLIUM_DRIVER=llvmpipe` on 2D `virtio-gpu-pci` (override with `TESLA_GL_MODE=virgl|llvmpipe`).
- Touch input uses `x11-input-proxy` (exposing `/dev/input/touch`) plus binary patches in `libQtCarUIFramework.so` and `libdrm.so.2` (omitted in `STRICT_AUDIT=1`).

## Known Limitations

- No Tesla factory silicon/keys: Intel ME/HECI (`/dev/mei0`), OEM hardware fuses (`/sys/firmware/oem/eom`), hardware attestation keys, physical GPU (`i915`/AMD), `apviz`, or real vehicle ECUs/cameras (virtual TPM 2.0 via `swtpm`, lab `dm-verity`/LUKS2 keys, and ETH_CAN `can-gw-sim -> vehiclelink.ko -> vcan0` are provided).
