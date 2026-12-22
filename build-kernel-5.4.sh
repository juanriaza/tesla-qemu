#!/bin/bash
set -euo pipefail

# Build a faithful x86_64 Linux 5.4.302-PLK kernel matching Tesla 2026.26.6.5.ice
# (vermagic: "5.4.302-PLK SMP preempt mod_unload ", AppArmor/seccomp/cgroups/PSI,
#  plus built-in QEMU virtio/DRM/USB/input drivers so no Alpine kernel/initramfs/modloop is needed).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

KERNEL_VER="${KERNEL_VER:-5.4.302}"
KERNEL_LOCALVERSION="${KERNEL_LOCALVERSION:--PLK}"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v5.x/linux-${KERNEL_VER}.tar.xz"
TARBALL="cache/linux-${KERNEL_VER}.tar.xz"
OUT_DIR="cache/kernel-${KERNEL_VER}${KERNEL_LOCALVERSION}"
IMAGE_NAME="tesla-qemu-kernel-builder:latest"

mkdir -p cache "$OUT_DIR"

if [ ! -f "$TARBALL" ]; then
    echo ">>> Downloading Linux ${KERNEL_VER} from kernel.org..."
    curl -fL -o "${TARBALL}.tmp" "$KERNEL_URL"
    mv "${TARBALL}.tmp" "$TARBALL"
fi

echo ">>> Building Docker kernel-builder image (native arch for fast cross-compile)..."
docker build -t "$IMAGE_NAME" -f docker/Dockerfile.kernel-builder .

echo ">>> Compiling Linux ${KERNEL_VER}${KERNEL_LOCALVERSION} (x86_64)..."
docker run --rm \
    -v "$SCRIPT_DIR/cache:/cache" \
    -v "$SCRIPT_DIR/patches:/patches:ro" \
    -e "KERNEL_VER=${KERNEL_VER}" \
    -e "KERNEL_LOCALVERSION=${KERNEL_LOCALVERSION}" \
    "$IMAGE_NAME" \
    bash -euo pipefail -c '
unset LOCALVERSION
BUILD_DIR="/tmp/kbuild"
SRC_DIR="${BUILD_DIR}/linux-${KERNEL_VER}"
OUT_DIR="/cache/kernel-${KERNEL_VER}${KERNEL_LOCALVERSION}"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$OUT_DIR"

echo "--- Extracting linux-${KERNEL_VER}.tar.xz ---"
tar -xf "/cache/linux-${KERNEL_VER}.tar.xz" -C "$BUILD_DIR"
cd "$SRC_DIR"

HOST_ARCH="$(uname -m)"
if [ "$HOST_ARCH" = "x86_64" ]; then
    MAKE_ARGS=(ARCH=x86_64)
else
    MAKE_ARGS=(ARCH=x86_64 CROSS_COMPILE=x86_64-linux-gnu-)
fi

echo "--- Applying MS_NOSYMFOLLOW backport (matching Tesla 5.4.302-PLK / Linux 5.10) ---"
python3 - <<'"'"'PY'"'"'
def patch_once(path, old, new):
    with open(path, "r") as f:
        data = f.read()
    if new in data:
        return
    if old not in data:
        raise SystemExit(f"MS_NOSYMFOLLOW patch failed: target not found in {path}")
    data = data.replace(old, new, 1)
    with open(path, "w") as f:
        f.write(data)

patch_once(
    "include/uapi/linux/mount.h",
    "#define MS_DIRSYNC\t128\t/* Directory modifications are synchronous */\n",
    "#define MS_DIRSYNC\t128\t/* Directory modifications are synchronous */\n#define MS_NOSYMFOLLOW\t256\t/* Do not follow symlinks */\n",
)
patch_once(
    "include/uapi/linux/mount.h",
    "#define MOUNT_ATTR_NODIRATIME\t0x00000080 /* Do not update directory access times */\n",
    "#define MOUNT_ATTR_NODIRATIME\t0x00000080 /* Do not update directory access times */\n#define MOUNT_ATTR_NOSYMFOLLOW\t0x00200000 /* Do not follow symlinks */\n",
)
patch_once(
    "include/linux/mount.h",
    "#define MNT_READONLY\t0x40\t/* does the user want this to be r/o? */\n",
    "#define MNT_READONLY\t0x40\t/* does the user want this to be r/o? */\n#define MNT_NOSYMFOLLOW\t0x80\t/* disallow following symlinks */\n",
)
patch_once(
    "include/linux/mount.h",
    "#define MNT_USER_SETTABLE_MASK  (MNT_NOSUID | MNT_NODEV | MNT_NOEXEC \\\n"
    "\t\t\t\t | MNT_NOATIME | MNT_NODIRATIME | MNT_RELATIME \\\n"
    "\t\t\t\t | MNT_READONLY)\n",
    "#define MNT_USER_SETTABLE_MASK  (MNT_NOSUID | MNT_NODEV | MNT_NOEXEC \\\n"
    "\t\t\t\t | MNT_NOATIME | MNT_NODIRATIME | MNT_RELATIME \\\n"
    "\t\t\t\t | MNT_READONLY | MNT_NOSYMFOLLOW)\n",
)
patch_once(
    "include/linux/mount.h",
    "#define MNT_UMOUNT\t\t0x8000000\n",
    "#define MNT_UMOUNT\t\t0x8000000\n#define MNT_LOCK_NOSYMFOLLOW\t0x10000000\n",
)
patch_once(
    "include/linux/statfs.h",
    "#define ST_RELATIME\t0x1000\t/* update atime relative to mtime/ctime */\n",
    "#define ST_RELATIME\t0x1000\t/* update atime relative to mtime/ctime */\n#define ST_NOSYMFOLLOW\t0x2000\t/* do not follow symlinks */\n",
)
patch_once(
    "fs/statfs.c",
    "\tif (mnt_flags & MNT_RELATIME)\n\t\tflags |= ST_RELATIME;\n",
    "\tif (mnt_flags & MNT_RELATIME)\n\t\tflags |= ST_RELATIME;\n\tif (mnt_flags & MNT_NOSYMFOLLOW)\n\t\tflags |= ST_NOSYMFOLLOW;\n",
)
patch_once(
    "fs/proc_namespace.c",
    "\t\t{ MNT_RELATIME, \",relatime\" },\n",
    "\t\t{ MNT_RELATIME, \",relatime\" },\n\t\t{ MNT_NOSYMFOLLOW, \",nosymfollow\" },\n",
)
patch_once(
    "fs/namespace.c",
    "\t\tif (flags & MNT_NOEXEC)\n\t\t\tflags |= MNT_LOCK_NOEXEC;\n",
    "\t\tif (flags & MNT_NOEXEC)\n\t\t\tflags |= MNT_LOCK_NOEXEC;\n\n\t\tif (flags & MNT_NOSYMFOLLOW)\n\t\t\tflags |= MNT_LOCK_NOSYMFOLLOW;\n",
)
patch_once(
    "fs/namespace.c",
    "\tif ((fl & MNT_LOCK_NOEXEC) &&\n\t    !(mnt_flags & MNT_NOEXEC))\n\t\treturn false;\n",
    "\tif ((fl & MNT_LOCK_NOEXEC) &&\n\t    !(mnt_flags & MNT_NOEXEC))\n\t\treturn false;\n\n\tif ((fl & MNT_LOCK_NOSYMFOLLOW) &&\n\t    !(mnt_flags & MNT_NOSYMFOLLOW))\n\t\treturn false;\n",
)
patch_once(
    "fs/namespace.c",
    "\tif (flags & MS_NOEXEC)\n\t\tmnt_flags |= MNT_NOEXEC;\n",
    "\tif (flags & MS_NOEXEC)\n\t\tmnt_flags |= MNT_NOEXEC;\n\tif (flags & MS_NOSYMFOLLOW)\n\t\tmnt_flags |= MNT_NOSYMFOLLOW;\n",
)
patch_once(
    "fs/namespace.c",
    "\t\t\t   MOUNT_ATTR__ATIME |\n\t\t\t   MOUNT_ATTR_NODIRATIME))\n",
    "\t\t\t   MOUNT_ATTR__ATIME |\n\t\t\t   MOUNT_ATTR_NODIRATIME |\n\t\t\t   MOUNT_ATTR_NOSYMFOLLOW))\n",
)
patch_once(
    "fs/namespace.c",
    "\tif (attr_flags & MOUNT_ATTR_NODIRATIME)\n\t\tmnt_flags |= MNT_NODIRATIME;\n",
    "\tif (attr_flags & MOUNT_ATTR_NODIRATIME)\n\t\tmnt_flags |= MNT_NODIRATIME;\n\tif (attr_flags & MOUNT_ATTR_NOSYMFOLLOW)\n\t\tmnt_flags |= MNT_NOSYMFOLLOW;\n",
)
patch_once(
    "fs/namei.c",
    "\tif (unlikely(nd->total_link_count++ >= MAXSYMLINKS)) {\n\t\tpath_to_nameidata(link, nd);\n\t\treturn -ELOOP;\n\t}\n",
    "\tif (unlikely(link->mnt->mnt_flags & MNT_NOSYMFOLLOW)) {\n\t\tpath_to_nameidata(link, nd);\n\t\treturn -ELOOP;\n\t}\n\tif (unlikely(nd->total_link_count++ >= MAXSYMLINKS)) {\n\t\tpath_to_nameidata(link, nd);\n\t\treturn -ELOOP;\n\t}\n",
)
print("  MS_NOSYMFOLLOW backport applied cleanly.")
PY

if [ -f /patches/apparmor-5.4-dbus-af_unix.patch ]; then
    echo "--- Applying Ubuntu Focal 5.4 AppArmor D-Bus / af_unix / SO_PEERSEC patchset ---"
    patch -p1 < /patches/apparmor-5.4-dbus-af_unix.patch
fi

echo "--- Generating x86_64_defconfig + Tesla 5.4.302-PLK & QEMU fragment ---"
make "${MAKE_ARGS[@]}" x86_64_defconfig

# Apply Tesla 5.4.302-PLK alignment & built-in QEMU drivers
./scripts/config \
    --set-str CONFIG_LOCALVERSION "${KERNEL_LOCALVERSION}" \
    --disable CONFIG_LOCALVERSION_AUTO \
    --disable CONFIG_DRM_I915 \
    --enable CONFIG_SMP \
    --set-val CONFIG_NR_CPUS 4 \
    --disable CONFIG_IA32_EMULATION \
    --enable CONFIG_PREEMPT \
    --disable CONFIG_PREEMPT_VOLUNTARY \
    --disable CONFIG_PREEMPT_NONE \
    --enable CONFIG_MODULES \
    --enable CONFIG_MODULE_UNLOAD \
    --disable CONFIG_MODVERSIONS \
    --disable CONFIG_JUMP_LABEL \
    --enable CONFIG_DYNAMIC_DEBUG \
    --enable CONFIG_OF \
    --enable CONFIG_PINCTRL \
    --enable CONFIG_RETPOLINE \
    --enable CONFIG_FTRACE \
    --enable CONFIG_FUNCTION_TRACER \
    --enable CONFIG_DEBUG_LIST \
    --enable CONFIG_HZ_1000 \
    --enable CONFIG_NO_HZ \
    --enable CONFIG_HIGH_RES_TIMERS \
    --enable CONFIG_PSI \
    --enable CONFIG_IKCONFIG \
    --enable CONFIG_IKCONFIG_PROC \
    --enable CONFIG_SYSVIPC \
    --enable CONFIG_POSIX_MQUEUE \
    --enable CONFIG_AUDIT \
    --enable CONFIG_BPF_SYSCALL \
    \
    --enable CONFIG_CGROUPS \
    --enable CONFIG_CGROUP_SCHED \
    --enable CONFIG_CGROUP_FREEZER \
    --enable CONFIG_CGROUP_CPUACCT \
    --enable CONFIG_CGROUP_PIDS \
    --enable CONFIG_CGROUP_DEVICE \
    --enable CONFIG_MEMCG \
    --enable CONFIG_MEMCG_SWAP \
    --enable CONFIG_MEMCG_SWAP_ENABLED \
    --enable CONFIG_CGROUP_NET_CLASSID \
    --enable CONFIG_CGROUP_NET_PRIO \
    --enable CONFIG_CGROUP_BPF \
    --enable CONFIG_NAMESPACES \
    --enable CONFIG_UTS_NS \
    --enable CONFIG_IPC_NS \
    --enable CONFIG_USER_NS \
    --enable CONFIG_PID_NS \
    --enable CONFIG_NET_NS \
    \
    --enable CONFIG_SECURITY \
    --enable CONFIG_SECURITYFS \
    --enable CONFIG_SECURITY_NETWORK \
    --enable CONFIG_NETWORK_SECMARK \
    --enable CONFIG_SECURITY_APPARMOR \
    --enable CONFIG_SECURITY_APPARMOR_HASH \
    --enable CONFIG_SECURITY_APPARMOR_HASH_DEFAULT \
    --enable CONFIG_SECURITY_LOCKDOWN_LSM \
    --enable CONFIG_LOCK_DOWN_KERNEL_FORCE_NONE \
    --enable CONFIG_SECURITY_YAMA \
    --enable CONFIG_SECCOMP \
    --enable CONFIG_SECCOMP_FILTER \
    --enable CONFIG_SLAB_FREELIST_RANDOM \
    --enable CONFIG_SLAB_FREELIST_HARDENED \
    --enable CONFIG_HARDENED_USERCOPY \
    --disable CONFIG_HARDENED_USERCOPY_FALLBACK \
    --disable CONFIG_SECURITY_LOADPIN \
    --set-str CONFIG_LSM "lockdown,yama,apparmor" \
    --enable CONFIG_TCG_TPM \
    --enable CONFIG_TCG_TIS_CORE \
    --enable CONFIG_TCG_TIS \
    --enable CONFIG_TCG_CRB \
    \
    --enable CONFIG_BLK_DEV_INITRD \
    --enable CONFIG_RD_GZIP \
    --enable CONFIG_CRYPTO_XTS \
    --enable CONFIG_CRYPTO_AES \
    --enable CONFIG_CRYPTO_SHA256 \
    --enable CONFIG_CRYPTO_ESSIV \
    --enable CONFIG_CRYPTO_USER_API_SKCIPHER \
    --enable CONFIG_CRYPTO_USER_API_HASH \
    \
    --enable CONFIG_DEVTMPFS \
    --enable CONFIG_DEVTMPFS_MOUNT \
    --enable CONFIG_TMPFS \
    --enable CONFIG_TMPFS_POSIX_ACL \
    --enable CONFIG_TMPFS_XATTR \
    --enable CONFIG_EXT4_FS \
    --enable CONFIG_EXT4_FS_POSIX_ACL \
    --enable CONFIG_EXT4_FS_SECURITY \
    --enable CONFIG_QUOTA \
    --enable CONFIG_QFMT_V2 \
    --enable CONFIG_SQUASHFS \
    --enable CONFIG_SQUASHFS_XATTR \
    --enable CONFIG_SQUASHFS_ZLIB \
    --enable CONFIG_SQUASHFS_LZ4 \
    --enable CONFIG_SQUASHFS_LZO \
    --enable CONFIG_SQUASHFS_XZ \
    --enable CONFIG_SQUASHFS_DECOMP_MULTI \
    --enable CONFIG_SQUASHFS_4K_DEVBLK_SIZE \
    --enable CONFIG_OVERLAY_FS \
    --enable CONFIG_VFAT_FS \
    --enable CONFIG_MSDOS_FS \
    --enable CONFIG_NLS_UTF8 \
    --enable CONFIG_NLS_CODEPAGE_437 \
    --enable CONFIG_NLS_ISO8859_1 \
    --enable CONFIG_CONFIGFS_FS \
    --enable CONFIG_BLK_DEV_LOOP \
    --enable CONFIG_ZRAM \
    --enable CONFIG_MD \
    --enable CONFIG_BLK_DEV_DM \
    --enable CONFIG_DM_CRYPT \
    --enable CONFIG_DM_VERITY \
    --enable CONFIG_DM_VERITY_FEC \
    --enable CONFIG_DM_SNAPSHOT \
    --enable CONFIG_DM_THIN_PROVISIONING \
    --enable CONFIG_DM_MIRROR \
    --enable CONFIG_FUSE_FS \
    --enable CONFIG_BINFMT_MISC \
    \
    --enable CONFIG_NET \
    --disable CONFIG_NET_CLS_ACT \
    --enable CONFIG_UNIX \
    --enable CONFIG_PACKET \
    --enable CONFIG_INET \
    --disable CONFIG_IPV6 \
    --disable CONFIG_XFRM \
    --disable CONFIG_XFRM_USER \
    --disable CONFIG_XFRM_ALGO \
    --enable CONFIG_VLAN_8021Q \
    --enable CONFIG_CAN \
    --enable CONFIG_CAN_RAW \
    --enable CONFIG_CAN_BCM \
    --enable CONFIG_CAN_GW \
    --enable CONFIG_CAN_DEV \
    --enable CONFIG_CAN_VCAN \
    --enable CONFIG_NETFILTER \
    --enable CONFIG_NETFILTER_ADVANCED \
    --enable CONFIG_NF_CONNTRACK \
    --enable CONFIG_NF_CT_NETLINK \
    --enable CONFIG_NF_NAT \
    --enable CONFIG_NF_LOG_IPV4 \
    --enable CONFIG_IP_NF_IPTABLES \
    --enable CONFIG_IP_NF_FILTER \
    --enable CONFIG_IP_NF_TARGET_REJECT \
    --enable CONFIG_IP_NF_NAT \
    --enable CONFIG_IP_NF_TARGET_MASQUERADE \
    --enable CONFIG_IP_NF_MANGLE \
    --enable CONFIG_IP_NF_TARGET_LOG \
    --enable CONFIG_NETFILTER_XT_TARGET_LOG \
    --enable CONFIG_NETFILTER_XT_TARGET_NFLOG \
    --enable CONFIG_NETFILTER_XT_TARGET_TEE \
    --enable CONFIG_NETFILTER_XT_MATCH_ADDRTYPE \
    --enable CONFIG_NETFILTER_XT_MATCH_CGROUP \
    --enable CONFIG_NETFILTER_XT_MATCH_COMMENT \
    --enable CONFIG_NETFILTER_XT_MATCH_CONNTRACK \
    --enable CONFIG_NETFILTER_XT_MATCH_IPRANGE \
    --enable CONFIG_NETFILTER_XT_MATCH_LIMIT \
    --enable CONFIG_NETFILTER_XT_MATCH_MULTIPORT \
    --enable CONFIG_NETFILTER_XT_MATCH_OWNER \
    --enable CONFIG_NETFILTER_XT_MATCH_STATE \
    --enable CONFIG_NETFILTER_XT_MATCH_STRING \
    --enable CONFIG_NETFILTER_XT_MATCH_U32 \
    \
    --enable CONFIG_HYPERVISOR_GUEST \
    --enable CONFIG_PARAVIRT \
    --enable CONFIG_VIRTIO \
    --enable CONFIG_VIRTIO_PCI \
    --enable CONFIG_VIRTIO_PCI_LEGACY \
    --enable CONFIG_VIRTIO_BLK \
    --enable CONFIG_VIRTIO_NET \
    --enable CONFIG_VIRTIO_INPUT \
    --enable CONFIG_VIRTIO_CONSOLE \
    --enable CONFIG_HW_RANDOM_VIRTIO \
    \
    --enable CONFIG_DRM \
    --enable CONFIG_DRM_KMS_HELPER \
    --enable CONFIG_DRM_FBDEV_EMULATION \
    --enable CONFIG_DRM_VIRTIO_GPU \
    --enable CONFIG_FB \
    --enable CONFIG_FRAMEBUFFER_CONSOLE \
    --enable CONFIG_LOGO \
    \
    --enable CONFIG_SCSI \
    --disable CONFIG_SCSI_PROC_FS \
    --enable CONFIG_BLK_DEV_SD \
    --enable CONFIG_USB \
    --enable CONFIG_USB_SUPPORT \
    --enable CONFIG_USB_PCI \
    --enable CONFIG_USB_EHCI_HCD \
    --enable CONFIG_USB_EHCI_PCI \
    --enable CONFIG_USB_UHCI_HCD \
    --enable CONFIG_USB_OHCI_HCD \
    --enable CONFIG_USB_OHCI_HCD_PCI \
    --enable CONFIG_USB_XHCI_HCD \
    --enable CONFIG_USB_XHCI_PCI \
    --module CONFIG_USB_STORAGE \
    --module CONFIG_USB_ACM \
    --enable CONFIG_HID \
    --enable CONFIG_UHID \
    --module CONFIG_USB_HID \
    --module CONFIG_HID_GENERIC \
    --module CONFIG_HID_SONY \
    --module CONFIG_HID_LOGITECH \
    --module CONFIG_HID_MICROSOFT \
    --enable CONFIG_HID_MULTITOUCH \
    --enable CONFIG_NEW_LEDS \
    --enable CONFIG_LEDS_CLASS \
    --enable CONFIG_INPUT_FF_MEMLESS \
    \
    --enable CONFIG_USB_GADGET \
    --enable CONFIG_USB_DUMMY_HCD \
    --enable CONFIG_USB_LIBCOMPOSITE \
    --enable CONFIG_USB_CONFIGFS \
    --enable CONFIG_USB_CONFIGFS_SERIAL \
    --enable CONFIG_USB_CONFIGFS_ACM \
    --enable CONFIG_USB_CONFIGFS_NCM \
    --enable CONFIG_USB_CONFIGFS_ECM \
    --enable CONFIG_USB_CONFIGFS_RNDIS \
    --enable CONFIG_USB_CONFIGFS_MASS_STORAGE \
    --enable CONFIG_USB_CONFIGFS_F_HID \
    --enable CONFIG_USB_CONFIGFS_F_UAC1 \
    --enable CONFIG_USB_CONFIGFS_F_UAC2 \
    --enable CONFIG_USB_CONFIGFS_F_MIDI \
    \
    --enable CONFIG_INPUT \
    --enable CONFIG_INPUT_EVDEV \
    --enable CONFIG_INPUT_MOUSEDEV \
    --enable CONFIG_INPUT_JOYDEV \
    --enable CONFIG_INPUT_MISC \
    --enable CONFIG_INPUT_UINPUT \
    \
    --enable CONFIG_SERIAL_8250 \
    --enable CONFIG_SERIAL_8250_CONSOLE \
    --enable CONFIG_VT \
    --enable CONFIG_VT_CONSOLE \
    --enable CONFIG_UNIX98_PTYS \
    --enable CONFIG_DEVPTS_MULTIPLE_INSTANCES \
    \
    --enable CONFIG_MEDIA_SUPPORT \
    --enable CONFIG_MEDIA_CAMERA_SUPPORT \
    --enable CONFIG_MEDIA_USB_SUPPORT \
    --enable CONFIG_MEDIA_CONTROLLER \
    --enable CONFIG_SOUND \
    --enable CONFIG_SND \
    --enable CONFIG_SND_PCM \
    --enable CONFIG_SND_RAWMIDI \
    --enable CONFIG_SND_HWDEP \
    --enable CONFIG_SND_DUMMY \
    --enable CONFIG_SND_HDA_INTEL \
    --enable CONFIG_SND_HDA_GENERIC \
    --enable CONFIG_SND_USB \
    --module CONFIG_SND_USB_AUDIO \
    --module CONFIG_SND_USB_CAIAQ \
    --module CONFIG_SND_USB_USX2Y \
    --module CONFIG_SND_USB_6FIRE \
    --module CONFIG_SND_USB_HIFACE \
    --module CONFIG_SND_USB_LINE6 \
    --module CONFIG_SND_USB_UA101

if [ "${KERNEL_LOCALVERSION}" = "-INFOZ" ]; then
    # Tesla 2026.38.6 (AMD) rootfs ships no usbhid/usb-storage/cdc-acm/snd-usb-audio .ko:
    # they are built into its 5.4.302-INFOZ kernel (see lib/modules/5.4.302-INFOZ/modules.builtin).
    # hid-generic is also built in here: the stock 38.6 hid-generic.ko (GCC 14.3) is rejected
    # by this 5.4.302 kernel with "Skipping invalid relocation target ... type 1" (R_X86_64_64).
    # Building usbhid + hid-generic in gives working HID input (YubiKey 1050:0407) without it.
    echo "--- Applying 2026.38.6 AMD built-in USB/HID/audio alignment ---"
    ./scripts/config \
        --enable CONFIG_USB_HID \
        --enable CONFIG_HID_GENERIC \
        --enable CONFIG_USB_STORAGE \
        --enable CONFIG_USB_ACM \
        --enable CONFIG_SND_USB_AUDIO
fi

make "${MAKE_ARGS[@]}" olddefconfig

echo "--- Verifying key config symbols ---"
grep -E "^(CONFIG_LOCALVERSION|CONFIG_PREEMPT=|CONFIG_MODVERSIONS|CONFIG_RETPOLINE|CONFIG_SECURITY_APPARMOR=|CONFIG_DRM_VIRTIO_GPU=|CONFIG_VIRTIO_BLK=|CONFIG_VIRTIO_NET=|CONFIG_INPUT_UINPUT=|CONFIG_USB_EHCI_PCI=|CONFIG_EXT4_FS=)" .config || true

NPROC="$(nproc)"
echo "--- Building bzImage with ${NPROC} parallel jobs ---"
make "${MAKE_ARGS[@]}" -j"${NPROC}" bzImage

cp -v arch/x86/boot/bzImage "${OUT_DIR}/vmlinuz-${KERNEL_VER}${KERNEL_LOCALVERSION}"
cp -v .config "${OUT_DIR}/config-${KERNEL_VER}${KERNEL_LOCALVERSION}"
cp -v System.map "${OUT_DIR}/System.map-${KERNEL_VER}${KERNEL_LOCALVERSION}"
echo "${KERNEL_VER}${KERNEL_LOCALVERSION}" > "${OUT_DIR}/release"
'

file "${OUT_DIR}/vmlinuz-${KERNEL_VER}${KERNEL_LOCALVERSION}"
echo ">>> Done! Kernel written to ${OUT_DIR}/vmlinuz-${KERNEL_VER}${KERNEL_LOCALVERSION}"
