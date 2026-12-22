#!/bin/bash
# Arranca en QEMU la raíz 2026.38.6 AMD (out/rootfs-strict.sqsh) con el kernel
# reconstruido 5.4.302-INFOZ (cache/kernel-5.4.302-INFOZ/vmlinuz-5.4.302-INFOZ).
#
# Uso:
#   SNAPSHOT=1 ./qemu/start-386.sh            # efímero (por defecto), datos en snapshot
#   SNAPSHOT=0 ./qemu/start-386.sh            # escribe en out/data.luks.img
#   DATA_IMG=/tmp/copia.luks.img LUKS=1 SNAPSHOT=0 ./qemu/start-386.sh
#
# Tras arrancar (bash-3.2#): /root/start.sh  y luego ssh -p 2222 root@127.0.0.1
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

export DISK_IMG="${DISK_IMG:-$REPO_DIR/out/rootfs-strict.sqsh}"
export KERNEL="${KERNEL:-$REPO_DIR/cache/kernel-5.4.302-INFOZ/vmlinuz-5.4.302-INFOZ}"
export SNAPSHOT="${SNAPSHOT:-1}"
export LUKS="${LUKS:-auto}"
export TPM="${TPM:-0}"
export STRICT_AUDIT="${STRICT_AUDIT:-0}"
export CAN_SIM="${CAN_SIM:-1}"

exec "$REPO_DIR/qemu/start-macos.sh" "$@"
