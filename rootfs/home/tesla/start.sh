#!/bin/bash

export DISPLAY=:0
export LD_LIBRARY_PATH=/usr/tesla/UI/lib:/usr/lib:/lib
export EGL_PLATFORM=x11
export LIBGL_DRIVERS_PATH=/usr/lib/dri

# Detect whether VirtIO GPU has 3D (virgl) support; on macOS QEMU (virtio-gpu-pci 2D),
# fall back to Mesa llvmpipe software rendering so EGL/GLES2 works cleanly.
# Prefer /run/qemu-gl-mode written by root in /root/start.sh so kernel.dmesg_restrict=1
# never breaks VirGL auto-detection for the unprivileged tesla user.
GL_MODE="${TESLA_GL_MODE:-auto}"
if [ "$GL_MODE" = "auto" ]; then
    if [ -r /run/qemu-gl-mode ]; then
        GL_MODE="$(cat /run/qemu-gl-mode 2>/dev/null || echo llvmpipe)"
    elif grep -q "virgl" /sys/class/drm/card0/device/uevent 2>/dev/null && dmesg 2>/dev/null | grep -qi "virgl 3d acceleration enabled"; then
        GL_MODE="virgl"
    else
        GL_MODE="llvmpipe"
    fi
fi
if [ "$GL_MODE" = "virgl" ]; then
    export MESA_LOADER_DRIVER_OVERRIDE=virtio_gpu_dri
else
    export LIBGL_ALWAYS_SOFTWARE=1
    export GALLIUM_DRIVER=llvmpipe
    export LP_NUM_THREADS=4
    unset MESA_LOADER_DRIVER_OVERRIDE
fi

# Create directories QtCar expects
mkdir -p /opt/games/run/i2v

# Start the UI in a restart loop.
# CarConfigChangeProcessRestarter kills QtCar on DV changes expecting a
# process supervisor to restart it. We emulate that here.
cd /usr/tesla/UI/bin || exit
while true; do
    echo "[start.sh] Starting QtCar (LIBGL_ALWAYS_SOFTWARE=${LIBGL_ALWAYS_SOFTWARE:-0}, GALLIUM_DRIVER=${GALLIUM_DRIVER:-auto})..."
    [ -x /usr/local/bin/wake-display.sh ] && /usr/local/bin/wake-display.sh &
    ./QtCar --touch evdev:/dev/input/touch,rt:1 "$@"
    EXIT_CODE=$?
    # Exit code 137 = killed by signal (SIGKILL), 143 = SIGTERM
    if [ $EXIT_CODE -eq 137 ] || [ $EXIT_CODE -eq 143 ]; then
        echo "[start.sh] QtCar was killed (exit $EXIT_CODE), restarting in 2s..."
        sleep 2
    else
        echo "[start.sh] QtCar exited with code $EXIT_CODE, not restarting."
        break
    fi
done
