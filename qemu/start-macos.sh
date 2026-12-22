#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

RAM="${RAM:-4g}"
SMP="${SMP:-4}"
STRICT_AUDIT="${STRICT_AUDIT:-0}"
VERITY="${VERITY:-auto}"
LUKS="${LUKS:-auto}"
TPM="${TPM:-auto}"
CAN_SIM="${CAN_SIM:-0}"

if [ -z "${DISK_IMG:-}" ]; then
    if [ "$STRICT_AUDIT" = "1" ] && [ -f "$REPO_DIR/out/rootfs-strict.sqsh" ]; then
        DISK_IMG="$REPO_DIR/out/rootfs-strict.sqsh"
    elif [ -f "$REPO_DIR/out/rootfs.sqsh" ]; then
        DISK_IMG="$REPO_DIR/out/rootfs.sqsh"
    else
        DISK_IMG="$REPO_DIR/out/disk.img"
    fi
fi

DEFAULT_KERNEL_54="$REPO_DIR/cache/kernel-5.4.302-PLK/vmlinuz-5.4.302-PLK"
USING_KERNEL_54=0
if [ -z "${KERNEL:-}" ] && [ -f "$DEFAULT_KERNEL_54" ]; then
    KERNEL="$DEFAULT_KERNEL_54"
    USING_KERNEL_54=1
    INITRD="${INITRD:-}"
else
    KERNEL="${KERNEL:-$REPO_DIR/cache/alpine-iso/boot/vmlinuz-lts}"
    if [ "$KERNEL" = "$DEFAULT_KERNEL_54" ]; then
        USING_KERNEL_54=1
    fi
    if [ "${INITRD+set}" != "set" ]; then
        if [ "$KERNEL" = "$REPO_DIR/cache/alpine-iso/boot/vmlinuz-lts" ]; then
            INITRD="$REPO_DIR/cache/alpine-iso/boot/initramfs-lts"
        else
            INITRD=""
        fi
    fi
fi

# Detect dm-verity and LUKS2 assets for 5.4.302-PLK
CUSTOM_INITRAMFS="$REPO_DIR/out/initramfs.cpio.gz"
VERITY_IMG="${VERITY_IMG:-${DISK_IMG%.sqsh}.verity}"
VERITY_HASH_FILE="${VERITY_HASH_FILE:-${DISK_IMG%.sqsh}.roothash}"
USE_VERITY=0
USE_LUKS=0

if [ "$USING_KERNEL_54" = "1" ] && [ -f "$CUSTOM_INITRAMFS" ]; then
    if [ "$VERITY" = "1" ] || { [ "$VERITY" = "auto" ] && [ -f "$VERITY_IMG" ] && [ -f "$VERITY_HASH_FILE" ]; }; then
        if [ ! -f "$VERITY_IMG" ] || [ ! -f "$VERITY_HASH_FILE" ]; then
            echo "dm-verity files not found: $VERITY_IMG / $VERITY_HASH_FILE" >&2
            exit 1
        fi
        USE_VERITY=1
    fi
    if [ "$LUKS" = "1" ] || { [ "$LUKS" = "auto" ] && [ -z "${DATA_IMG:-}" ] && [ -f "$REPO_DIR/out/data.luks.img" ]; }; then
        if [ -z "${DATA_IMG:-}" ]; then
            DATA_IMG="$REPO_DIR/out/data.luks.img"
        fi
        if [ ! -f "$DATA_IMG" ]; then
            echo "LUKS2 data disk not found: $DATA_IMG" >&2
            exit 1
        fi
        USE_LUKS=1
    fi
fi

if [ -z "${DATA_IMG:-}" ] && [ -f "$REPO_DIR/out/data.img" ]; then
    DATA_IMG="$REPO_DIR/out/data.img"
fi

RESOLUTION="${RESOLUTION:-1920x1200}"
WIDTH="${RESOLUTION%x*}"
HEIGHT="${RESOLUTION#*x}"
SSH_PORT="${SSH_PORT:-2222}"
DISPLAY_BACKEND="${DISPLAY_BACKEND:-cocoa}"
CPU_MODEL="${CPU_MODEL:-Haswell}"
SERIAL_MODE="${SERIAL_MODE:-stdio}"

if [ ! -f "$DISK_IMG" ]; then
    echo "Rootfs/disk image not found: $DISK_IMG" >&2
    echo "Run ./build-macos.sh <firmware.ice> first." >&2
    exit 1
fi

if [ ! -f "$KERNEL" ]; then
    echo "Kernel image not found: $KERNEL" >&2
    echo "Run ./build-kernel-5.4.sh or ./build-macos.sh first." >&2
    exit 1
fi

DISK_FORMAT="raw"
ROOT_RO="0"
case "$DISK_IMG" in
    *.qcow2) DISK_FORMAT="qcow2" ;;
    *.sqsh|*.squashfs|*.ice) DISK_FORMAT="raw"; ROOT_RO="1" ;;
esac
if [ "${ROOTFS_RO:-}" = "1" ]; then
    ROOT_RO="1"
elif [ "${ROOTFS_RO:-}" = "0" ]; then
    ROOT_RO="0"
fi

ROOT_MODE="rw"
DRIVE0_EXTRA=""
if [ "$ROOT_RO" = "1" ]; then
    ROOT_MODE="ro"
    DRIVE0_EXTRA=",readonly=on"
fi

EXTRA_CMDLINE=""
if [ "$STRICT_AUDIT" = "1" ]; then
    EXTRA_CMDLINE+=" tesla_strict=1"
fi
if [ "$CAN_SIM" = "1" ]; then
    EXTRA_CMDLINE+=" tesla_can_sim=1"
fi

DATA_OPTS=()
HAS_DATA_DISK=0
if [ -n "${DATA_IMG:-}" ] && [ "${NO_DATA_DISK:-0}" != "1" ]; then
    if [ ! -f "$DATA_IMG" ]; then
        echo "LVM data disk not found: $DATA_IMG" >&2
        exit 1
    fi
    DATA_FORMAT="raw"
    case "$DATA_IMG" in
        *.qcow2) DATA_FORMAT="qcow2" ;;
    esac
    DATA_OPTS=(
        -drive "id=data0,format=${DATA_FORMAT},file=${DATA_IMG},if=none"
        -device virtio-blk-pci,drive=data0
    )
    HAS_DATA_DISK=1
fi

VERITY_OPTS=()
VERITY_CMDLINE=""
if [ "$USE_VERITY" = "1" ]; then
    VERITY_HASH="$(tr -d ' \t\r\n' < "$VERITY_HASH_FILE")"
    if [ "$HAS_DATA_DISK" = "1" ]; then
        VERITY_DEV="/dev/vdc"
    else
        VERITY_DEV="/dev/vdb"
    fi
    VERITY_OPTS=(
        -drive "id=verity0,format=raw,file=${VERITY_IMG},if=none,readonly=on"
        -device virtio-blk-pci,drive=verity0
    )
    VERITY_CMDLINE=" verity_dev=${VERITY_DEV} verity_hash=${VERITY_HASH}"
fi

LUKS_CMDLINE=""
if [ "$USE_LUKS" = "1" ] && [ "$HAS_DATA_DISK" = "1" ]; then
    LUKS_CMDLINE=" luks_dev=/dev/vdb"
fi

INITRD_OPTS=()
if [ "$USE_VERITY" = "1" ] || [ "$USE_LUKS" = "1" ]; then
    INITRD_OPTS=(-initrd "$CUSTOM_INITRAMFS")
    KERNEL_APPEND="console=ttyS0 root=/dev/vda ${ROOT_MODE} rdinit=/init real_init=/bin/bash${VERITY_CMDLINE}${LUKS_CMDLINE} video=$RESOLUTION psi=1 apparmor=1 security=apparmor${EXTRA_CMDLINE}"
elif [ -n "$INITRD" ]; then
    INITRD_OPTS=(-initrd "$INITRD")
    KERNEL_APPEND="console=ttyS0 root=/dev/vda rootflags=${ROOT_MODE} init=/bin/bash modules=loop,squashfs,ext4,virtio,virtio_gpu,virtio_blk,virtio_pci,virtio_net,drm,drm_kms_helper,usbhid,mousedev,uinput,uhci_hcd,hid_generic,virtio_input,hid_multitouch,i2c_hid,input_e video=$RESOLUTION psi=1 apparmor=1 security=apparmor${EXTRA_CMDLINE}"
else
    KERNEL_APPEND="console=ttyS0 root=/dev/vda ${ROOT_MODE} init=/bin/bash video=$RESOLUTION psi=1 apparmor=1 security=apparmor${EXTRA_CMDLINE}"
fi

SNAPSHOT_OPTS=()
if [ "${SNAPSHOT:-0}" = "1" ]; then
    SNAPSHOT_OPTS=(-snapshot)
fi

USB_DISK_OPTS=()
if [ -n "${USB_DISK:-}" ]; then
    if [ ! -f "$USB_DISK" ]; then
        echo "USB disk image not found: $USB_DISK" >&2
        exit 1
    fi
    USB_DISK_OPTS=(
        -drive "id=usbdisk0,format=raw,file=${USB_DISK},if=none"
        -device "usb-storage,bus=xhci.0,drive=usbdisk0,removable=on"
    )
fi

# Virtual TPM 2.0 via swtpm (when installed and TPM != 0)
TPM_OPTS=()
SWTPM_PID=""
SWTPM_TMPDIR=""
cleanup() {
    if [ -n "$SWTPM_PID" ]; then
        kill "$SWTPM_PID" 2>/dev/null || true
        wait "$SWTPM_PID" 2>/dev/null || true
    fi
    if [ -n "$SWTPM_TMPDIR" ]; then
        rm -rf "$SWTPM_TMPDIR"
    fi
}

USE_TPM=0
if [ "$TPM" = "1" ] || { [ "$TPM" = "auto" ] && command -v swtpm >/dev/null 2>&1; }; then
    if ! command -v swtpm >/dev/null 2>&1; then
        echo "TPM=1 requested but swtpm is not installed (brew install swtpm)" >&2
        exit 1
    fi
    USE_TPM=1
fi

if [ "$USE_TPM" = "1" ]; then
    trap cleanup EXIT INT TERM
    SWTPM_TMPDIR="$(mktemp -d /tmp/tesla-swtpm.XXXXXX)"
    if [ "${SNAPSHOT:-0}" = "1" ]; then
        TPM_STATE_DIR="$SWTPM_TMPDIR/state"
    else
        TPM_STATE_DIR="${TPM_STATE_DIR:-$REPO_DIR/out/tpm}"
    fi
    mkdir -p "$TPM_STATE_DIR"
    TPM_SOCK="$SWTPM_TMPDIR/swtpm.sock"
    swtpm socket --tpm2 \
        --tpmstate "dir=${TPM_STATE_DIR}" \
        --ctrl "type=unixio,path=${TPM_SOCK}" \
        --log level=0 &
    SWTPM_PID=$!
    for _i in $(seq 1 50); do
        [ -S "$TPM_SOCK" ] && break
        sleep 0.1
    done
    if [ ! -S "$TPM_SOCK" ]; then
        echo "Failed to start swtpm socket at $TPM_SOCK" >&2
        exit 1
    fi
    TPM_OPTS=(
        -chardev "socket,id=chrtpm,path=${TPM_SOCK}"
        -tpmdev "emulator,id=tpm0,chardev=chrtpm"
        -device "tpm-tis,tpmdev=tpm0"
    )
fi

SERIAL_OPTS=(-serial "$SERIAL_MODE")
if [ -n "${SERIAL_SOCK:-}" ]; then
    SERIAL_LOG="${SERIAL_LOG:-/tmp/tesla-serial.log}"
    SERIAL_OPTS=(-chardev "socket,id=ser0,path=${SERIAL_SOCK},server=on,wait=off,logfile=${SERIAL_LOG}" -serial "chardev:ser0")
fi

MONITOR_OPTS=()
if [ -n "${MONITOR_SOCK:-}" ]; then
    MONITOR_OPTS=(-monitor "unix:${MONITOR_SOCK},server=on,wait=off")
fi

DISPLAY_OPTS=(-display "$DISPLAY_BACKEND")
if [ -n "${VNC_DISPLAY:-}" ]; then
    DISPLAY_OPTS+=(-vnc "$VNC_DISPLAY")
fi

NETDEV_OPT="user,id=network0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
if [ "$STRICT_AUDIT" = "1" ]; then
    NETDEV_OPT="user,id=network0"
fi
if [ -n "${GUESTFWD:-}" ]; then
    NETDEV_OPT="${NETDEV_OPT},guestfwd=${GUESTFWD}"
fi

QEMU_CMD=(
    qemu-system-x86_64
    -machine pc
    -accel tcg,thread=multi
    -cpu "$CPU_MODEL"
    -m "$RAM"
    -smp "$SMP"
    ${SNAPSHOT_OPTS[@]+"${SNAPSHOT_OPTS[@]}"}
    -drive "id=hd0,format=${DISK_FORMAT},file=${DISK_IMG},if=none${DRIVE0_EXTRA}"
    -device virtio-blk-pci,drive=hd0
    ${DATA_OPTS[@]+"${DATA_OPTS[@]}"}
    ${VERITY_OPTS[@]+"${VERITY_OPTS[@]}"}
    -kernel "$KERNEL"
    ${INITRD_OPTS[@]+"${INITRD_OPTS[@]}"}
    -vga none
    -device virtio-gpu-pci,edid=on,xres="$WIDTH",yres="$HEIGHT"
    "${DISPLAY_OPTS[@]}"
    -append "$KERNEL_APPEND"
    -usb
    -device usb-ehci,id=ehci
    -device qemu-xhci,id=xhci
    -device usb-tablet
    ${USB_DISK_OPTS[@]+"${USB_DISK_OPTS[@]}"}
    ${TPM_OPTS[@]+"${TPM_OPTS[@]}"}
    "${SERIAL_OPTS[@]}"
    ${MONITOR_OPTS[@]+"${MONITOR_OPTS[@]}"}
    -device virtio-net-pci,netdev=network0
    -netdev "$NETDEV_OPT"
)

if [ -n "$SWTPM_PID" ]; then
    "${QEMU_CMD[@]}"
else
    exec "${QEMU_CMD[@]}"
fi
