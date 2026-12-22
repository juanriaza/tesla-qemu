#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

log() { echo -e "\033[32m[build-macos] $1\033[0m"; }
err() { echo -e "\033[31m[build-macos] $1\033[0m" >&2; exit 1; }

if [ $# -ne 1 ]; then
    err "Usage: $0 <path-to-firmware.ice-or-squashfs>"
fi

INPUT_FILE="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1")"
[ -f "$INPUT_FILE" ] || err "Input file '$1' does not exist"

DISK_SIZE="${DISK_SIZE:-7G}"
DATA_SIZE="${DATA_SIZE:-2G}"
BUILD_LEGACY_EXT4="${BUILD_LEGACY_EXT4:-0}"
BUILD_VERITY="${BUILD_VERITY:-1}"
BUILD_LUKS="${BUILD_LUKS:-1}"
STRICT_AUDIT="${STRICT_AUDIT:-0}"
LUKS_KEY="${LUKS_KEY:-tesla-qemu-lab-luks-key}"
RESET_DATA="${RESET_DATA:-0}"
ALPINE_VERSION="3.19.1"
ALPINE_ISO_URL="https://dl-cdn.alpinelinux.org/alpine/v3.19/releases/x86_64/alpine-standard-${ALPINE_VERSION}-x86_64.iso"
BUILDER_IMAGE="tesla-qemu-macos-builder:22.04"

mkdir -p out cache cache/ssh cache/alpine-iso

if [ ! -f "./cache/ssh/ssh_host_ecdsa_key" ]; then
    log "Generating SSH host keys"
    ssh-keygen -t ecdsa -f ./cache/ssh/ssh_host_ecdsa_key -N ""
    ssh-keygen -t ed25519 -f ./cache/ssh/ssh_host_ed25519 -N ""
fi

if [ ! -f "./cache/kernel-5.4.302-PLK/vmlinuz-5.4.302-PLK" ] && [ ! -f "./cache/alpine-iso/boot/vmlinuz-lts" ]; then
    if [ ! -f "./cache/alpine-standard.iso" ]; then
        log "Downloading Alpine Linux ${ALPINE_VERSION} x86_64 ISO"
        curl -fL -o ./cache/alpine-standard.iso "$ALPINE_ISO_URL"
    fi
fi

if ! docker image inspect "$BUILDER_IMAGE" >/dev/null 2>&1 || \
   ! docker run --rm --platform linux/amd64 "$BUILDER_IMAGE" sh -c 'command -v veritysetup >/dev/null && command -v cryptsetup >/dev/null && command -v busybox >/dev/null' >/dev/null 2>&1; then
    log "Building amd64 builder image ($BUILDER_IMAGE)"
    docker build --platform linux/amd64 -t "$BUILDER_IMAGE" -f ./docker/Dockerfile.macos-builder ./docker
fi

# Collect host SSH public keys
AUTH_KEYS_FILE="./cache/ssh/authorized_keys"
{
    ssh-add -L 2>/dev/null || true
    for pub in "$HOME"/.ssh/*.pub; do
        [ -f "$pub" ] && cat "$pub"
    done
} | sort -u > "$AUTH_KEYS_FILE"

log "Running Linux amd64 image build inside Docker (DATA_SIZE=$DATA_SIZE, STRICT_AUDIT=$STRICT_AUDIT, BUILD_VERITY=$BUILD_VERITY, BUILD_LUKS=$BUILD_LUKS)"
docker run --rm --privileged --platform linux/amd64 \
    -e DISK_SIZE="$DISK_SIZE" \
    -e DATA_SIZE="$DATA_SIZE" \
    -e BUILD_LEGACY_EXT4="$BUILD_LEGACY_EXT4" \
    -e BUILD_VERITY="$BUILD_VERITY" \
    -e BUILD_LUKS="$BUILD_LUKS" \
    -e STRICT_AUDIT="$STRICT_AUDIT" \
    -e LUKS_KEY="$LUKS_KEY" \
    -e RESET_DATA="$RESET_DATA" \
    -v "$SCRIPT_DIR:/repo" \
    -v "$INPUT_FILE:/input.ice:ro" \
    "$BUILDER_IMAGE" \
    bash -euo pipefail -c '
log() { echo -e "\033[32m[container] $1\033[0m"; }

cleanup() {
    umount /mnt/alpine 2>/dev/null || true
    umount /mnt/disk 2>/dev/null || true
}
trap cleanup EXIT

# 1. Extract Alpine boot files if needed (fallback when 5.4.302-PLK kernel is absent)
if [ ! -f /repo/cache/kernel-5.4.302-PLK/vmlinuz-5.4.302-PLK ] && [ ! -f /repo/cache/alpine-iso/boot/vmlinuz-lts ] && [ -f /repo/cache/alpine-standard.iso ]; then
    log "Extracting Alpine boot files from ISO"
    mkdir -p /mnt/alpine /repo/cache/alpine-iso/boot
    mount -o loop,ro /repo/cache/alpine-standard.iso /mnt/alpine
    cp -a /mnt/alpine/boot/* /repo/cache/alpine-iso/boot/
    umount /mnt/alpine
fi

# 2. Extract Tesla squashfs firmware into native Linux staging dir (/mnt/disk)
log "Extracting firmware squashfs (/input.ice) into staging rootfs"
rm -rf /mnt/disk
mkdir -p /mnt/disk
unsquashfs -f -d /mnt/disk /input.ice

# 4. Copy Xorg modules, DRI drivers, Mesa/GL & input libs
log "Copying Xorg, DRI, and Mesa/GL libraries"
mkdir -p /mnt/disk/usr/lib/xorg /mnt/disk/usr/lib/dri /mnt/disk/usr/lib/x86_64-linux-gnu /mnt/disk/usr/share/glvnd/egl_vendor.d
cp -a /usr/lib/xorg/. /mnt/disk/usr/lib/xorg/
chmod a+x /mnt/disk/usr/lib/xorg/modules/drivers/*.so 2>/dev/null || true
cp -a /usr/lib/x86_64-linux-gnu/dri/. /mnt/disk/usr/lib/dri/
chmod a+x /mnt/disk/usr/lib/dri/*.so 2>/dev/null || true
ln -sf /usr/lib/dri /mnt/disk/usr/lib/x86_64-linux-gnu/dri

# Libraries strictly needed from Ubuntu 22.04 to run Xorg + Mesa llvmpipe + DRM vblank patch
FORCE_MESA_LIBS=(
    libLLVM-15.so.1
    libglapi.so.0
    libvirglrenderer.so.1
    libEGL.so.1
    libEGL_mesa.so.0
    libGLdispatch.so.0
    libGLESv2.so.2
    libGL.so.1
    libGLX.so.0
    libGLX_mesa.so.0
    libepoxy.so.0
    libgbm.so.1
    libdrm.so.2
    libdrm_radeon.so.1
    libdrm_amdgpu.so.1
    libdrm_nouveau.so.2
    libdrm_intel.so.1
    libwayland-server.so.0
    libwayland-client.so.0
    libpciaccess.so.0
    libpixman-1.so.0
    libxcvt.so.0
    libXfont2.so.2
    libxshmfence.so.1
    libinput.so.10
    libevdev.so.2
    libmtdev.so.1
    libwacom.so.9
    libvulkan.so.1
    libz3.so.4
    libxcb-dri3.so.0
    libxcb-present.so.0
    libxcb-sync.so.1
    libxcb-xfixes.so.0
    libxcb-glx.so.0
    libxcb-randr.so.0
    libX11-xcb.so.1
)

# Support libraries copied ONLY if absent in the stock firmware, so we NEVER overwrite
# stock Tesla libraries such as libsystemd.so.0 (0.41.0) or libudev.so.1 (1.6.3).
FALLBACK_SUPPORT_LIBS=(
    libgpg-error.so.0
    libudev.so.1
    libsystemd.so.0
    libxml2.so.2
    libicuuc.so.70
    libicudata.so.70
    libexpat.so.1
    libffi.so.8
    libgcrypt.so.20
    libelf.so.1
    libzstd.so.1
    libsensors.so.5
    libedit.so.2
    libtinfo.so.6
    libbsd.so.0
    libmd.so.0
    libaudit.so.1
    libunwind.so.8
    libselinux.so.1
    liblzma.so.5
)

for lib in "${FORCE_MESA_LIBS[@]}"; do
    if [ -e "/usr/lib/x86_64-linux-gnu/$lib" ]; then
        cp -L "/usr/lib/x86_64-linux-gnu/$lib" "/mnt/disk/usr/lib/$lib"
    fi
done

for lib in "${FALLBACK_SUPPORT_LIBS[@]}"; do
    if [ -e "/mnt/disk/usr/lib/$lib" ] || [ -e "/mnt/disk/lib/$lib" ]; then
        echo "  Keeping stock firmware lib: $lib"
    elif [ -e "/usr/lib/x86_64-linux-gnu/$lib" ]; then
        cp -L "/usr/lib/x86_64-linux-gnu/$lib" "/mnt/disk/usr/lib/$lib"
    fi
done

# Copy the real Xorg ELF binary directly to /usr/bin/Xorg (not the Ubuntu shell wrapper,
# which the stock /usr/bin/Xorg AppArmor profile blocks from execing /usr/lib/xorg/Xorg).
rm -f /mnt/disk/usr/bin/Xorg /mnt/disk/usr/bin/X
if [ -x /usr/lib/xorg/Xorg ]; then
    cp -L /usr/lib/xorg/Xorg /mnt/disk/usr/bin/Xorg
else
    cp -L /usr/bin/Xorg /mnt/disk/usr/bin/Xorg
fi
ln -sf Xorg /mnt/disk/usr/bin/X
chmod 0755 /mnt/disk/usr/bin/Xorg

cat <<EOJSON > /mnt/disk/usr/share/glvnd/egl_vendor.d/50_mesa.json
{
    "file_format_version" : "1.0.0",
    "ICD": {
        "library_path": "libEGL_mesa.so.0"
    }
}
EOJSON

if [ -d /usr/share/libwacom ]; then
    mkdir -p /mnt/disk/usr/share/libwacom
    cp -a /usr/share/libwacom/. /mnt/disk/usr/share/libwacom/
fi

# 5. Compile x86_64 helpers
log "Compiling touch-proxy, x11-input-proxy, and vblank-fix.so"
mkdir -p /mnt/disk/usr/local/bin /mnt/disk/usr/local/lib
gcc -O2 -static -o /repo/out/touch-proxy /repo/tools/touch-proxy.c
cp /repo/out/touch-proxy /mnt/disk/usr/local/bin/touch-proxy
chmod 0755 /mnt/disk/usr/local/bin/touch-proxy

gcc -O2 -o /repo/out/x11-input-proxy /repo/tools/x11-input-proxy.c -lX11 -lXtst
cp /repo/out/x11-input-proxy /mnt/disk/usr/local/bin/x11-input-proxy
chmod 0755 /mnt/disk/usr/local/bin/x11-input-proxy

gcc -O2 -shared -fPIC -o /repo/out/vblank-fix.so /repo/tools/vblank-fix.c -lc
cp /repo/out/vblank-fix.so /mnt/disk/usr/local/lib/vblank-fix.so

if [ -f /repo/tools/can-gw-sim.c ]; then
    gcc -O2 -static -o /repo/out/can-gw-sim /repo/tools/can-gw-sim.c
    cp /repo/out/can-gw-sim /mnt/disk/usr/local/bin/can-gw-sim
    chmod 0755 /mnt/disk/usr/local/bin/can-gw-sim
fi

# 6-7. Patch libQtCarUIFramework.so & libdrm.so.2 (skipped when STRICT_AUDIT=1 to keep stock binaries untouched)
if [ "$STRICT_AUDIT" = "1" ]; then
    log "STRICT_AUDIT=1: skipping binary patches on libQtCarUIFramework.so and libdrm.so.2"
else
log "Patching libQtCarUIFramework.so for QEMU touch input"
python3 - /mnt/disk/usr/tesla/UI/lib/libQtCarUIFramework.so <<'"'"'PY'"'"'
import sys

path = sys.argv[1]

PROFILES = {
    "2026.26.6.5": [
        (
            0x576ec9,
            bytes.fromhex("0f85b20a0000"),
            bytes.fromhex("909090909090"),
            "NOP touch-skip jump in DisplayDevice ctor (VMA 0x577ec9)",
        ),
        (
            0x576ef8,
            bytes.fromhex("488b2dc16e3f00488b05c2983f00807d2900488b18"),
            bytes.fromhex("4c89e7e830daeeff4893488b2db76e3f00807d2900"),
            "call TouchDevice::getInstance(this) before loadTouchDriver (VMA 0x577ef8)",
        ),
        (
            0x871120,
            bytes.fromhex("534889fbe817"),
            bytes.fromhex("b801000000c3"),
            "ManagedQtCarTouchDriver::isPowered() -> return true (VMA 0x872120)",
        ),
        (
            0x870ee0,
            bytes.fromhex("534889fbe847"),
            bytes.fromhex("b801000000c3"),
            "ManagedQtCarTouchDriver::isDisplayOn() -> return true (VMA 0x871ee0)",
        ),
    ],
    "2026.2.3": [
        (0x89cef9, bytes.fromhex("0f85f2090000"), bytes.fromhex("909090909090"), "NOP touch-skip jump"),
        (0x89cf28, None, bytes.fromhex("4c89e7e8b074c4ff4893488b3d87db7400"), "call getInstance"),
        (0xaee050, None, bytes.fromhex("b801000000c3"), "isPowered -> true"),
        (0xaede20, None, bytes.fromhex("b801000000c3"), "isDisplayOn -> true"),
    ],
}

with open(path, "r+b") as f:
    matched = None
    for name, patches in PROFILES.items():
        off, exp, pat, _ = patches[0]
        f.seek(off)
        cur = f.read(len(pat))
        if cur == exp or cur == pat:
            matched = (name, patches)
            break
    if not matched:
        raise SystemExit(f"{path}: unknown firmware layout, refusing to patch blindly")

    name, patches = matched
    print(f"  Matched firmware profile: {name}")
    for offset, expected, patch, desc in patches:
        f.seek(offset)
        orig = f.read(len(patch))
        if orig == patch:
            print(f"  {offset:#x}: already patched ({desc})")
            continue
        if expected is not None and orig != expected:
            raise SystemExit(f"{path}: unexpected bytes at {offset:#x}: {orig.hex()} != {expected.hex()} ({desc})")
        f.seek(offset)
        f.write(patch)
        print(f"  {offset:#x}: {orig.hex()} -> {patch.hex()} ({desc})")
PY

# 7. Patch libdrm.so.2: drmWaitVBlank -> xor eax,eax; ret
log "Patching libdrm.so.2 (drmWaitVBlank -> return 0)"
python3 - /mnt/disk/usr/lib/libdrm.so.2 <<'"'"'PY'"'"'
import subprocess, sys

path = sys.argv[1]
out = subprocess.check_output(["nm", "-D", path], text=True)
vma = None
for line in out.splitlines():
    parts = line.split()
    if len(parts) >= 3 and parts[2] == "drmWaitVBlank":
        vma = int(parts[0], 16)
        break
if vma is None:
    raise SystemExit("drmWaitVBlank symbol not found in libdrm.so.2")

with open(path, "r+b") as f:
    f.seek(vma)
    head = f.read(8)
    if head[:4] == bytes.fromhex("f30f1efa"):
        patch_off = vma + 4
    else:
        patch_off = vma
    patch = bytes.fromhex("31c0c3")
    f.seek(patch_off)
    orig = f.read(len(patch))
    if orig != patch:
        f.seek(patch_off)
        f.write(patch)
        print(f"  {patch_off:#x}: {orig.hex()} -> {patch.hex()} (drmWaitVBlank -> return 0)")
    else:
        print(f"  {patch_off:#x}: already patched")
PY
fi

# 8. Copy rootfs scripts and Xorg config
log "Copying rootfs scripts and Xorg configs"
cp -a /repo/rootfs/root/. /mnt/disk/root/
mkdir -p /mnt/disk/home/tesla
cp -a /repo/rootfs/home/tesla/. /mnt/disk/home/tesla/
rm -f /mnt/disk/etc/X11/xorg.conf.d/10-monitor.conf /mnt/disk/etc/X11/xorg.conf.d/20-input.conf
mkdir -p /mnt/disk/etc/X11/xorg.conf.d
cp /repo/rootfs/etc/X11/xorg.conf.d/10-modesetting.conf /mnt/disk/etc/X11/xorg.conf.d/
cp /repo/rootfs/etc/X11/xorg.conf.d/20-input.conf /mnt/disk/etc/X11/xorg.conf.d/20-input.conf
cp /repo/rootfs/etc/X11/xorg.conf.d/20-input.conf /mnt/disk/etc/X11/xorg.conf.d/20-input.conf.tmpl

chmod +x /mnt/disk/root/start.sh /mnt/disk/root/start-qtcar.sh /mnt/disk/root/usb-gadget.sh /mnt/disk/home/tesla/start.sh
# Keep a read-only copy of the QtCar launcher in /usr/local/bin so existing data.img
# volumes can stay synchronized with rootfs/home/tesla/start.sh on boot.
cp /mnt/disk/home/tesla/start.sh /mnt/disk/usr/local/bin/qtcar-start.sh
chmod 0755 /mnt/disk/usr/local/bin/qtcar-start.sh

cat <<'"'"'EOW'"'"' > /mnt/disk/usr/local/bin/wake-display.sh
#!/bin/bash
PIDFILE="/tmp/wake-display.pid"
if [ -f "$PIDFILE" ]; then
    OLD_PID="$(cat "$PIDFILE" 2>/dev/null || true)"
    if [ -n "$OLD_PID" ] && [ "$OLD_PID" != "$$" ]; then
        kill "$OLD_PID" 2>/dev/null || true
    fi
fi
echo "$$" > "$PIDFILE"

wake_once() {
    if command -v dbus-send >/dev/null 2>&1; then
        dbus-send --system --type=method_call --print-reply \
            --dest=com.tesla.CenterDisplay /LocalDataValue \
            com.tesla.LocalDataValue.DataSetValueRequest \
            string:VAPI_driverPresent variant:string:true >/dev/null 2>&1 || return 1
        dbus-send --system --type=method_call --print-reply \
            --dest=com.tesla.CenterDisplay /LocalDataValue \
            com.tesla.LocalDataValue.DataSetValueRequest \
            string:CD_displayState variant:int32:2 >/dev/null 2>&1 || true
        return 0
    fi
    curl -sf "http://127.0.0.1:4070/_data_set_value_request_?name=VAPI_driverPresent&value=true" >/dev/null 2>&1
}

for _i in $(seq 1 90); do
    if wake_once; then
        # Re-apply after DisplayStateManager finishes its startup gateway-timeout check
        for _delay in 4 8 10; do
            sleep "$_delay"
            wake_once || true
        done
        exit 0
    fi
    sleep 1
done
EOW
chmod +x /mnt/disk/usr/local/bin/wake-display.sh

# 9. SSH keys, tesla shell, sshd config, /boot
log "Configuring SSH, tesla user, and /boot"
mkdir -p /mnt/disk/var/etc/ssh /mnt/disk/root/.ssh /mnt/disk/home/tesla/.ssh /mnt/disk/etc/ssh /mnt/disk/boot
cp /repo/cache/ssh/ssh_host_ecdsa_key /mnt/disk/var/etc/ssh/
cp /repo/cache/ssh/ssh_host_ed25519 /mnt/disk/var/etc/ssh/
chmod 600 /mnt/disk/var/etc/ssh/ssh_host_*
# 38.6: /var/etc -> ../run in the rootfs, so the copies above land under /run (hidden by
# tmpfs at boot) and /etc/ssh/ssh_host_* are symlinks to /var/etc/ssh/*. Keep lab keys in
# /etc/ssh/qemu-host-keys so /root/start.sh can restore them into the real /var/etc/ssh.
mkdir -p /mnt/disk/etc/ssh/qemu-host-keys
cp /repo/cache/ssh/ssh_host_ecdsa_key /mnt/disk/etc/ssh/qemu-host-keys/ssh_host_ecdsa_key
cp /repo/cache/ssh/ssh_host_ed25519 /mnt/disk/etc/ssh/qemu-host-keys/ssh_host_ed25519_key
chmod 600 /mnt/disk/etc/ssh/qemu-host-keys/ssh_host_*
if [ -s /repo/cache/ssh/authorized_keys ]; then
    cp /repo/cache/ssh/authorized_keys /mnt/disk/root/.ssh/authorized_keys
    cp /repo/cache/ssh/authorized_keys /mnt/disk/home/tesla/.ssh/authorized_keys
    chmod 700 /mnt/disk/root/.ssh /mnt/disk/home/tesla/.ssh
    chmod 600 /mnt/disk/root/.ssh/authorized_keys /mnt/disk/home/tesla/.ssh/authorized_keys
fi

sed -i -E "s@tesla:(.*):/bin/false@tesla:\1:/bin/bash@" /mnt/disk/etc/passwd
cat <<EOSSH > /mnt/disk/etc/ssh/sshd_config_qemu
PermitRootLogin yes
PubkeyAuthentication yes
PasswordAuthentication yes
HostKey /etc/ssh/qemu-host-keys/ssh_host_ecdsa_key
HostKey /etc/ssh/qemu-host-keys/ssh_host_ed25519_key
EOSSH

if [ -d /repo/cache/alpine-iso/boot ]; then
    cp -a /repo/cache/alpine-iso/boot/. /mnt/disk/boot/
fi

# 9b. Align modules.builtin & modules.dep for core subsystems compiled built-in (=y) in our
# 5.4.302-PLK kernel so modprobe/udevd loads stock Tesla .ko drivers (usbhid.ko,
# hid-generic.ko, hid-*.ko, snd-usb-*.ko, cdc-acm.ko, extra/exfat.ko) cleanly without
# colliding with built-in core subsystems.
if [ -f /mnt/disk/lib/modules/5.4.302-PLK/modules.dep ]; then
    log "Updating modules.dep/modules.builtin for kernel built-in core subsystems (preserving all stock .ko binaries)"
    python3 - /mnt/disk/lib/modules/5.4.302-PLK <<'"'"'PY'"'"'
import os, sys

moddir = sys.argv[1]
builtin_rel = {
    "kernel/drivers/ata/ahci.ko",
    "kernel/drivers/ata/ata_piix.ko",
    "kernel/drivers/ata/libahci.ko",
    "kernel/drivers/ata/libata.ko",
    "kernel/drivers/gpu/drm/drm.ko",
    "kernel/drivers/gpu/drm/drm_kms_helper.ko",
    "kernel/drivers/hwmon/hwmon.ko",
    "kernel/drivers/input/ff-memless.ko",
    "kernel/drivers/input/input-leds.ko",
    "kernel/drivers/input/joydev.ko",
    "kernel/drivers/leds/led-class.ko",
    "kernel/drivers/scsi/scsi_mod.ko",
    "kernel/drivers/scsi/sd_mod.ko",
    "kernel/drivers/usb/common/usb-common.ko",
    "kernel/drivers/usb/core/usbcore.ko",
    "kernel/drivers/usb/host/ehci-hcd.ko",
    "kernel/drivers/usb/host/ehci-pci.ko",
    "kernel/drivers/usb/host/ohci-hcd.ko",
    "kernel/drivers/usb/host/ohci-pci.ko",
    "kernel/drivers/usb/host/uhci-hcd.ko",
    "kernel/drivers/usb/host/xhci-hcd.ko",
    "kernel/drivers/usb/host/xhci-pci.ko",
    "kernel/drivers/video/backlight/backlight.ko",
    "kernel/drivers/video/fbdev/core/fb.ko",
    "kernel/net/rfkill/rfkill.ko",
    "kernel/net/wireless/cfg80211.ko",
    "kernel/sound/core/snd-hwdep.ko",
    "kernel/sound/core/snd-pcm.ko",
    "kernel/sound/core/snd-rawmidi.ko",
    "kernel/sound/core/snd-timer.ko",
    "kernel/sound/core/snd.ko",
    "kernel/sound/hda/snd-hda-core.ko",
    "kernel/sound/soundcore.ko",
}

bi_path = os.path.join(moddir, "modules.builtin")
existing_bi = set()
if os.path.exists(bi_path):
    with open(bi_path) as f:
        existing_bi = {line.strip() for line in f if line.strip()}
with open(bi_path, "w") as f:
    for item in sorted(existing_bi | builtin_rel):
        f.write(item + "\n")

dep_path = os.path.join(moddir, "modules.dep")
new_lines = []
with open(dep_path) as f:
    for line in f:
        if ":" not in line:
            continue
        mod, deps = line.split(":", 1)
        mod = mod.strip()
        if mod in builtin_rel:
            continue
        kept = [d for d in deps.split() if d not in builtin_rel]
        suffix = (" " + " ".join(kept)) if kept else ""
        new_lines.append(f"{mod}:{suffix}\n")
with open(dep_path, "w") as f:
    f.writelines(new_lines)

builtin_names = set()
for rel in builtin_rel:
    base = os.path.basename(rel)
    if base.endswith(".ko"):
        base = base[:-3]
    builtin_names.add(base)
    builtin_names.add(base.replace("-", "_"))
    builtin_names.add(base.replace("_", "-"))

alias_path = os.path.join(moddir, "modules.alias")
if os.path.exists(alias_path):
    kept_aliases = []
    with open(alias_path) as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 3 and parts[0] == "alias" and parts[-1] in builtin_names:
                continue
            kept_aliases.append(line)
    with open(alias_path, "w") as f:
        f.writelines(kept_aliases)

# Remove stale binary kmod indices so libkmod/udevd reads our updated text indices
for binfile in ("modules.dep.bin", "modules.alias.bin", "modules.builtin.bin", "modules.builtin.alias.bin"):
    p = os.path.join(moddir, binfile)
    if os.path.exists(p):
        os.unlink(p)
PY
fi

# 10. Quick shared library sanity check for Xorg, swrast_dri, and x11-input-proxy
log "Checking shared library dependencies inside rootfs"
for bin in /usr/bin/Xorg /usr/lib/dri/swrast_dri.so /usr/lib/dri/kms_swrast_dri.so /usr/lib/libEGL_mesa.so.0 /usr/local/bin/x11-input-proxy; do
    missing=$(chroot /mnt/disk /bin/bash -c "LD_LIBRARY_PATH=/usr/lib:/lib ldd $bin 2>&1" | grep "not found" || true)
    if [ -n "$missing" ]; then
        echo "WARNING: missing libs for $bin:"
        echo "$missing"
    else
        echo "  OK: $bin"
    fi
done

SQSH_BASENAME="rootfs"
if [ "$STRICT_AUDIT" = "1" ]; then
    SQSH_BASENAME="rootfs-strict"
fi

log "Building immutable squashfs rootfs (/repo/out/${SQSH_BASENAME}.sqsh, LZ4)"
rm -f "/tmp/${SQSH_BASENAME}.sqsh" "/repo/out/${SQSH_BASENAME}.sqsh"
mksquashfs /mnt/disk "/tmp/${SQSH_BASENAME}.sqsh" -comp lz4 -b 131072 -noappend -no-progress
cp "/tmp/${SQSH_BASENAME}.sqsh" "/repo/out/${SQSH_BASENAME}.sqsh"

if [ "$BUILD_VERITY" = "1" ]; then
    log "Generating dm-verity hash tree (/repo/out/${SQSH_BASENAME}.verity + .roothash)"
    rm -f "/tmp/${SQSH_BASENAME}.verity" "/repo/out/${SQSH_BASENAME}.verity" "/repo/out/${SQSH_BASENAME}.roothash"
    veritysetup format "/tmp/${SQSH_BASENAME}.sqsh" "/tmp/${SQSH_BASENAME}.verity" \
        --data-block-size=4096 --hash-block-size=4096 \
        | tee "/tmp/${SQSH_BASENAME}.verity.info" \
        | awk "/Root hash:/ {print \$3}" > "/repo/out/${SQSH_BASENAME}.roothash"
    cp "/tmp/${SQSH_BASENAME}.verity" "/repo/out/${SQSH_BASENAME}.verity"
    rm -f "/tmp/${SQSH_BASENAME}.verity" "/tmp/${SQSH_BASENAME}.verity.info"
    echo "  dm-verity root hash: $(cat "/repo/out/${SQSH_BASENAME}.roothash")"
fi
rm -f "/tmp/${SQSH_BASENAME}.sqsh"

if [ ! -f /repo/out/data.img ] || [ "$RESET_DATA" = "1" ]; then
    log "Creating blank ${DATA_SIZE} LVM ivg data disk (/repo/out/data.img; auto-formatted on first boot)"
    rm -f /repo/out/data.img
    truncate -s "$DATA_SIZE" /repo/out/data.img
else
    log "Keeping existing /repo/out/data.img (pass RESET_DATA=1 to recreate clean)"
fi

if [ "$BUILD_LUKS" = "1" ]; then
    if [ ! -f /repo/out/luks-lab.key ] || [ "$RESET_DATA" = "1" ]; then
        printf "%s" "$LUKS_KEY" > /repo/out/luks-lab.key
        chmod 0600 /repo/out/luks-lab.key
    fi
    if [ ! -f /repo/out/data.luks.img ] || [ "$RESET_DATA" = "1" ]; then
        log "Creating ${DATA_SIZE} LUKS2-encrypted LVM data disk (/repo/out/data.luks.img)"
        rm -f /tmp/data.luks.img /repo/out/data.luks.img
        truncate -s "$DATA_SIZE" /tmp/data.luks.img
        cryptsetup luksFormat --type luks2 --batch-mode \
            --cipher aes-xts-plain64 --key-size 512 \
            --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
            /tmp/data.luks.img /repo/out/luks-lab.key
        cp /tmp/data.luks.img /repo/out/data.luks.img
        rm -f /tmp/data.luks.img
    else
        log "Keeping existing /repo/out/data.luks.img (pass RESET_DATA=1 to recreate clean)"
    fi
fi

if [ "$BUILD_VERITY" = "1" ] || [ "$BUILD_LUKS" = "1" ]; then
    log "Building dm-verity + LUKS2 initramfs (/repo/out/initramfs.cpio.gz)"
    INITRD_DIR="/tmp/initramfs-root"
    rm -rf "$INITRD_DIR"
    mkdir -p "$INITRD_DIR"/{bin,sbin,etc,proc,sys,dev,run,newroot,lib,lib64,usr/lib,usr/lib/x86_64-linux-gnu}
    cp /bin/busybox "$INITRD_DIR/bin/busybox"
    chmod 0755 "$INITRD_DIR/bin/busybox"
    for cmd in sh ash mount umount mkdir sleep switch_root cat grep sed awk cut tr ls ln mknod chmod; do
        ln -sf busybox "$INITRD_DIR/bin/$cmd"
    done
    copy_with_libs() {
        local bin="$1"
        local dst="$2"
        cp -L "$bin" "$INITRD_DIR$dst"
        chmod 0755 "$INITRD_DIR$dst"
        ldd "$bin" | awk "/=>/ {print \$3} /^\t\/lib/ {print \$1}" | while read -r lib; do
            [ -e "$lib" ] || continue
            mkdir -p "$INITRD_DIR$(dirname "$lib")"
            [ -e "$INITRD_DIR$lib" ] || cp -L "$lib" "$INITRD_DIR$lib"
        done
    }
    copy_with_libs /sbin/veritysetup /sbin/veritysetup
    copy_with_libs /sbin/cryptsetup /sbin/cryptsetup
    [ -f /repo/out/luks-lab.key ] && cp /repo/out/luks-lab.key "$INITRD_DIR/etc/luks-lab.key" && chmod 0400 "$INITRD_DIR/etc/luks-lab.key"

    cat <<'"'"'EOINIT'"'"' > "$INITRD_DIR/init"
#!/bin/sh
export PATH=/sbin:/bin
export DM_DISABLE_UDEV=1
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mkdir -p /dev/mapper /run /run/cryptsetup /newroot
mount -t tmpfs tmpfs /run

ROOT_DEV="/dev/vda"
VERITY_DEV=""
VERITY_HASH=""
LUKS_DEV=""
REAL_INIT="/bin/bash"

for arg in $(cat /proc/cmdline); do
    case "$arg" in
        root=*)        ROOT_DEV="${arg#root=}" ;;
        verity_dev=*)  VERITY_DEV="${arg#verity_dev=}" ;;
        verity_hash=*) VERITY_HASH="${arg#verity_hash=}" ;;
        luks_dev=*)    LUKS_DEV="${arg#luks_dev=}" ;;
        real_init=*)   REAL_INIT="${arg#real_init=}" ;;
    esac
done

wait_dev() {
    local d="$1"
    local i=0
    while [ ! -b "$d" ] && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    [ -b "$d" ]
}

wait_dev "$ROOT_DEV" || echo "initramfs: WARNING $ROOT_DEV not found"
MOUNT_DEV="$ROOT_DEV"

if [ -n "$VERITY_HASH" ] && [ -n "$VERITY_DEV" ]; then
    if wait_dev "$VERITY_DEV"; then
        if veritysetup open "$ROOT_DEV" verityroot "$VERITY_DEV" "$VERITY_HASH"; then
            MOUNT_DEV="/dev/mapper/verityroot"
            echo "initramfs: dm-verity verified root on $MOUNT_DEV"
        else
            echo "initramfs: ERROR dm-verity open failed!"
            exec /bin/sh
        fi
    else
        echo "initramfs: ERROR verity device $VERITY_DEV missing!"
        exec /bin/sh
    fi
fi

if [ -n "$LUKS_DEV" ] && [ -f /etc/luks-lab.key ]; then
    if wait_dev "$LUKS_DEV"; then
        if cryptsetup open --type luks2 --key-file /etc/luks-lab.key "$LUKS_DEV" data_crypt; then
            echo "initramfs: LUKS2 unlocked $LUKS_DEV -> /dev/mapper/data_crypt"
        else
            echo "initramfs: WARNING LUKS2 unlock failed on $LUKS_DEV"
        fi
    fi
fi

mount -t squashfs -o ro "$MOUNT_DEV" /newroot || mount -o ro "$MOUNT_DEV" /newroot || {
    echo "initramfs: ERROR mounting root $MOUNT_DEV"
    exec /bin/sh
}

mkdir -p /newroot/dev /newroot/proc /newroot/sys /newroot/run
mount --move /dev /newroot/dev 2>/dev/null || umount /dev 2>/dev/null || true
umount /run 2>/dev/null || true
umount /sys 2>/dev/null || true
umount /proc 2>/dev/null || true

exec switch_root /newroot "$REAL_INIT"
EOINIT
    chmod 0755 "$INITRD_DIR/init"
    (cd "$INITRD_DIR" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null | gzip -9 > /repo/out/initramfs.cpio.gz)
    rm -rf "$INITRD_DIR"
    ls -lh /repo/out/initramfs.cpio.gz
fi

if [ "$BUILD_LEGACY_EXT4" = "1" ]; then
    log "Building legacy ${DISK_SIZE} ext4 disk image (/repo/out/disk.img)"
    rm -f /tmp/disk.img /repo/out/disk.img
    truncate -s "$DISK_SIZE" /tmp/disk.img
    mkfs.ext4 -q -F -d /mnt/disk /tmp/disk.img
    e2fsck -fn /tmp/disk.img
    cp --sparse=never /tmp/disk.img /repo/out/disk.img
    e2fsck -fn /repo/out/disk.img
fi
log "Build complete!"
'

if [ "$STRICT_AUDIT" = "1" ]; then
    OUT_ROOTFS_NAME="rootfs-strict.sqsh"
else
    OUT_ROOTFS_NAME="rootfs.sqsh"
fi
if [ "$BUILD_LUKS" = "1" ]; then
    OUT_DATA_NAME="data.luks.img (LUKS2 + LVM ivg)"
else
    OUT_DATA_NAME="data.img (LVM ivg)"
fi
log "DONE! Immutable rootfs ready at $SCRIPT_DIR/out/${OUT_ROOTFS_NAME} (+ ${OUT_DATA_NAME})"
