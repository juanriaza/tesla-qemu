#!/bin/bash
set -euo pipefail

# Virtual USB gadget helper using dummy_hcd + configfs (compiled into 5.4.302-PLK).
# Allows plugging arbitrary USB devices (YubiKey 1050:0407, Mass Storage, UAC2 Audio,
# or custom VID/PID/iSerial HID) inside QEMU to trigger real udevd/modprobe/mounterd flows.

GADGET_ROOT="/sys/kernel/config/usb_gadget"
GADGET_NAME="tesla_sim"
G="$GADGET_ROOT/$GADGET_NAME"

ensure_configfs() {
    mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
    if [ ! -d "$GADGET_ROOT" ]; then
        echo "ERROR: $GADGET_ROOT not available (CONFIG_USB_CONFIGFS missing?)" >&2
        exit 1
    fi
}

find_udc() {
    local udc
    udc="$(ls /sys/class/udc 2>/dev/null | head -n 1 || true)"
    if [ -z "$udc" ]; then
        echo "ERROR: No UDC found in /sys/class/udc (CONFIG_USB_DUMMY_HCD missing?)" >&2
        exit 1
    fi
    echo "$udc"
}

detach_gadget() {
    if [ ! -d "$G" ]; then
        echo "No active gadget ($GADGET_NAME)."
        return 0
    fi
    if [ -f "$G/UDC" ]; then
        echo "" > "$G/UDC" 2>/dev/null || true
    fi
    rm -f "$G"/configs/c.1/hid.* "$G"/configs/c.1/mass_storage.* "$G"/configs/c.1/uac2.* "$G"/configs/c.1/acm.* 2>/dev/null || true
    rmdir "$G"/configs/c.1/strings/0x409 2>/dev/null || true
    rmdir "$G"/configs/c.1 2>/dev/null || true
    rmdir "$G"/functions/* 2>/dev/null || true
    rmdir "$G"/strings/0x409 2>/dev/null || true
    rmdir "$G" 2>/dev/null || true
    echo "Detached gadget $GADGET_NAME."
}

init_base_gadget() {
    local vid="$1"
    local pid="$2"
    local mfg="$3"
    local prod="$4"
    local serial="$5"

    ensure_configfs
    detach_gadget >/dev/null 2>&1 || true

    mkdir -p "$G"
    echo "$vid" > "$G/idVendor"
    echo "$pid" > "$G/idProduct"
    echo "0x0100" > "$G/bcdDevice"
    echo "0x0200" > "$G/bcdUSB"

    mkdir -p "$G/strings/0x409"
    printf '%s' "$serial" > "$G/strings/0x409/serialnumber"
    printf '%s' "$mfg" > "$G/strings/0x409/manufacturer"
    printf '%s' "$prod" > "$G/strings/0x409/product"

    mkdir -p "$G/configs/c.1/strings/0x409"
    echo "Config 1" > "$G/configs/c.1/strings/0x409/configuration"
    echo "250" > "$G/configs/c.1/MaxPower"
}

add_hid_func() {
    mkdir -p "$G/functions/hid.usb0"
    echo "1" > "$G/functions/hid.usb0/protocol"
    echo "1" > "$G/functions/hid.usb0/subclass"
    echo "8" > "$G/functions/hid.usb0/report_length"
    # Minimal standard 8-byte boot keyboard HID report descriptor
    printf '\x05\x01\x09\x06\xa1\x01\x05\x07\x19\xe0\x29\xe7\x15\x00\x25\x01\x75\x01\x95\x08\x81\x02\x95\x01\x75\x08\x81\x03\x95\x05\x75\x01\x05\x08\x19\x01\x29\x05\x91\x02\x95\x01\x75\x03\x91\x03\x95\x06\x75\x08\x15\x00\x25\x65\x05\x07\x19\x00\x29\x65\x81\x00\xc0' \
        > "$G/functions/hid.usb0/report_desc"
    ln -s "$G/functions/hid.usb0" "$G/configs/c.1/"
}

bind_gadget() {
    local udc
    udc="$(find_udc)"
    echo "$udc" > "$G/UDC"
    echo "Attached gadget $GADGET_NAME to $udc"
}

usage() {
    cat <<EOF
Usage: $0 <command> [args...]
Commands:
  yubikey [serial]                          Emulate YubiKey 1050:0407 (HID) with custom iSerial
  msc <img_path> [vid] [pid] [serial]       Emulate USB Mass Storage backed by <img_path>
  audio [vid] [pid] [serial]                Emulate USB Audio Class 2 (UAC2) device
  raw <vid> <pid> [serial] [mfg] [prod]     Emulate arbitrary HID device with custom VID/PID/serial
  detach                                    Unplug the active virtual USB gadget
  status                                    Show UDC and active gadget status
EOF
}

CMD="${1:-}"
case "$CMD" in
    yubikey)
        SERIAL="${2:-12345678}"
        init_base_gadget "0x1050" "0x0407" "Yubico" "YubiKey OTP+FIDO+CCID" "$SERIAL"
        add_hid_func
        bind_gadget
        ;;
    msc)
        IMG="${2:-}"
        [ -n "$IMG" ] && [ -e "$IMG" ] || { echo "ERROR: image file required: $0 msc <img_path>" >&2; exit 1; }
        VID="${3:-0x0781}"
        PID="${4:-0x5567}"
        SERIAL="${5:-TESLAUSB0001}"
        init_base_gadget "$VID" "$PID" "SanDisk" "Cruzer Blade" "$SERIAL"
        mkdir -p "$G/functions/mass_storage.usb0"
        echo "1" > "$G/functions/mass_storage.usb0/stall"
        echo "1" > "$G/functions/mass_storage.usb0/lun.0/removable"
        echo "0" > "$G/functions/mass_storage.usb0/lun.0/ro"
        echo "$IMG" > "$G/functions/mass_storage.usb0/lun.0/file"
        ln -s "$G/functions/mass_storage.usb0" "$G/configs/c.1/"
        bind_gadget
        ;;
    audio)
        VID="${2:-0x0d8c}"
        PID="${3:-0x0014}"
        SERIAL="${4:-TESLAAUDIO01}"
        init_base_gadget "$VID" "$PID" "TeslaSim" "USB Audio Mic" "$SERIAL"
        mkdir -p "$G/functions/uac2.usb0"
        ln -s "$G/functions/uac2.usb0" "$G/configs/c.1/"
        bind_gadget
        ;;
    raw)
        VID="${2:-}"
        PID="${3:-}"
        [ -n "$VID" ] && [ -n "$PID" ] || { usage; exit 1; }
        SERIAL="${4:-SIM0001}"
        MFG="${5:-SimVendor}"
        PROD="${6:-SimProduct}"
        init_base_gadget "$VID" "$PID" "$MFG" "$PROD" "$SERIAL"
        add_hid_func
        bind_gadget
        ;;
    detach)
        ensure_configfs
        detach_gadget
        ;;
    status)
        echo "UDCs: $(ls /sys/class/udc 2>/dev/null | tr '\n' ' ')"
        if [ -d "$G" ]; then
            echo "Active gadget: $GADGET_NAME (UDC=$(cat "$G/UDC" 2>/dev/null || true))"
            echo "  VID:PID=$(cat "$G/idVendor" 2>/dev/null):$(cat "$G/idProduct" 2>/dev/null) serial=$(cat "$G/strings/0x409/serialnumber" 2>/dev/null)"
        else
            echo "Active gadget: none"
        fi
        ;;
    *)
        usage
        exit 1
        ;;
esac
