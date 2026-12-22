#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Supervisors live in /run/service; stock 38.6 run scripts call `sv start/stop/check`
# (qtcar-carserver, qtcar, ...) and need SVDIR to find them.
export SVDIR=/run/service

STRICT_AUDIT="${STRICT_AUDIT:-0}"
CAN_SIM="${CAN_SIM:-0}"

# With init=/bin/bash, no init system sets up virtual filesystems.
# Mount them with stock /etc/fstab options so sysfs, cgroups, AppArmor, and mount flags match production.
mountpoint -q /sys || mount -t sysfs sysfs /sys 2>/dev/null || true
mountpoint -q /proc || mount -t proc proc /proc 2>/dev/null || true
if [ -r /proc/cmdline ]; then
    grep -qw "tesla_strict=1" /proc/cmdline && STRICT_AUDIT=1
    grep -qw "tesla_can_sim=1" /proc/cmdline && CAN_SIM=1
fi
mountpoint -q /dev || mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /run /mnt /tmp /ss
mountpoint -q /dev/pts || mount -t devpts -o gid=5,mode=620 devpts /dev/pts 2>/dev/null || true
mountpoint -q /dev/shm || mount -t tmpfs -o mode=1777,nosymfollow tmpfs /dev/shm 2>/dev/null || true
mountpoint -q /tmp || mount -t tmpfs -o mode=1777 tmpfs /tmp 2>/dev/null || true
mountpoint -q /ss || mount -t tmpfs -o mode=0700,nosymfollow,nosuid,nodev,noexec,size=16m tmpfs /ss 2>/dev/null || true
mountpoint -q /run || mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /run 2>/dev/null || true
mountpoint -q /mnt || mount -t tmpfs -o mode=0755,nosymfollow,nosuid,nodev,noexec,size=64k,shared tmpfs /mnt 2>/dev/null || true
if [ -d /opt/games/run ]; then
    mountpoint -q /opt/games/run || mount -t tmpfs -o mode=0775,nosymfollow,gid=1111,nosuid,nodev,noexec,size=64m tmpfs /opt/games/run 2>/dev/null || true
fi
if [ -d /opt/games/mnt/webapps ]; then
    mountpoint -q /opt/games/mnt/webapps || mount -t tmpfs -o mode=0755,nosymfollow,nosuid,nodev,noexec tmpfs /opt/games/mnt/webapps 2>/dev/null || true
fi
if [ -d /sys/kernel/config ]; then
    mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config 2>/dev/null || true
fi
if [ -d /sys/kernel/debug ]; then
    mountpoint -q /sys/kernel/debug || mount -t debugfs -o mode=750,gid=500 none /sys/kernel/debug 2>/dev/null || true
fi

mkdir -p /run/service /run/updater /run/chroot /run/cryptsetup /run/info /run/lock /run/lvm/archive /run/lvm/backup /run/lvm/cache

# When booting an immutable squashfs rootfs (ro), overlay /root onto tmpfs so root
# keeps /root/start.sh, /root/usb-gadget.sh, and .ssh/authorized_keys while remaining writable.
ROOT_IS_RO=0
if awk '$2=="/"{print $4}' /proc/mounts | tr ',' '\n' | grep -qx ro; then
    ROOT_IS_RO=1
    if ! awk '$2=="/root"{found=1} END{exit !found}' /proc/mounts; then
        mkdir -p /run/root-upper /run/root-work
        mount -t overlay overlay -o lowerdir=/root,upperdir=/run/root-upper,workdir=/run/root-work /root 2>/dev/null || true
    fi
fi

# Activate or initialize stock LVM volume group "ivg" on /dev/vdb when present
# (mirrors MCU3 /dev/mmcblk0p4 layout: var, log, home, gamesusr, gamesvar).
mount_ext4_with_fallback() {
    local dev="$1"
    local mnt="$2"
    local opts="$3"
    local fallback_opts="$4"
    mountpoint -q "$mnt" && return 0
    mount -t ext4 -o "$opts" "$dev" "$mnt" 2>/dev/null || mount -t ext4 -o "$fallback_opts" "$dev" "$mnt"
}

seed_lv_if_empty() {
    local lv="$1"
    local src="$2"
    [ -d "$src" ] || return 0
    mkdir -p /run/ivg-seed
    if mount -t ext4 "$lv" /run/ivg-seed 2>/dev/null; then
        if [ ! -f /run/ivg-seed/.qemu_seeded ]; then
            cp -a "$src"/. /run/ivg-seed/ 2>/dev/null || true
            touch /run/ivg-seed/.qemu_seeded
        fi
        umount /run/ivg-seed 2>/dev/null || true
    fi
}

LVM_PV_DEV=""
if [ -b /dev/mapper/data_crypt ]; then
    LVM_PV_DEV="/dev/mapper/data_crypt"
elif [ -b /dev/vdb ]; then
    LVM_PV_DEV="/dev/vdb"
fi

if [ -n "$LVM_PV_DEV" ] && command -v lvm >/dev/null 2>&1; then
    vgscan --mknodes >/dev/null 2>&1 || true
    vgchange -ay ivg >/dev/null 2>&1 || true

    if [ ! -e /dev/ivg/var ]; then
        echo "lvm: initializing stock volume group ivg on $LVM_PV_DEV..."
        pvcreate -ff --zero y --yes "$LVM_PV_DEV" >/dev/null
        vgcreate -ff --zero y --yes ivg "$LVM_PV_DEV" >/dev/null
        lvcreate -y -W y -Z y -L 256M -n var ivg >/dev/null
        lvcreate -y -W y -Z y -L 256M -n log ivg >/dev/null
        lvcreate -y -W y -Z y -L 512M -n home ivg >/dev/null
        lvcreate -y -W y -Z y -L 512M -n gamesusr ivg >/dev/null
        lvcreate -y -W y -Z y -L 256M -n gamesvar ivg >/dev/null
        for lv in var log gamesvar; do
            mkfs.ext4 -q -F "/dev/ivg/$lv"
        done
        for lv in home gamesusr; do
            mkfs.ext4 -q -F -O project,quota "/dev/ivg/$lv" 2>/dev/null || mkfs.ext4 -q -F "/dev/ivg/$lv"
        done
        vgchange -ay ivg >/dev/null 2>&1 || true
        seed_lv_if_empty /dev/ivg/var /var
        seed_lv_if_empty /dev/ivg/home /home
        seed_lv_if_empty /dev/ivg/gamesusr /opt/games/usr
        seed_lv_if_empty /dev/ivg/gamesvar /opt/games/var
    fi

    if [ -e /dev/ivg/var ]; then
        mount_ext4_with_fallback /dev/ivg/var /var "nosymfollow,noexec,nosuid,nodev" "noexec,nosuid,nodev"
        # 38.6 rootfs ships /var/etc -> ../run as a fallback; stock /etc/runit/1 runs
        # mkvar_dir_helper /var/etc to create a real directory on the /var volume.
        # With /var mounted nosymfollow, following the leftover symlink gives ELOOP.
        if [ -L /var/etc ]; then rm -f /var/etc; fi
        mkdir -p /var/etc
        # 38.6 sshd host keys are /etc/ssh/ssh_host_* -> /var/etc/ssh/*; restore lab keys.
        if [ -d /etc/ssh/qemu-host-keys ]; then
            mkdir -p /var/etc/ssh
            cp -a /etc/ssh/qemu-host-keys/. /var/etc/ssh/
            chmod 600 /var/etc/ssh/ssh_host_*_key 2>/dev/null || true
        fi
        mkdir -p /var/log /var/run /var/lock /var/empty /var/etc /var/cache /var/lib
        mount_ext4_with_fallback /dev/ivg/log /var/log "nosymfollow,noexec,nosuid,nodev" "noexec,nosuid,nodev"
        mount_ext4_with_fallback /dev/ivg/home /home "nosymfollow,noexec,nosuid,nodev,usrquota,grpquota,prjquota" "nosymfollow,noexec,nosuid,nodev"
        [ -d /opt/games/usr ] && mount_ext4_with_fallback /dev/ivg/gamesusr /opt/games/usr "nosymfollow,noexec,nosuid,nodev,usrquota,grpquota,prjquota" "nosymfollow,noexec,nosuid,nodev"
        [ -d /opt/games/var ] && mount_ext4_with_fallback /dev/ivg/gamesvar /opt/games/var "nosymfollow,noexec,nosuid,nodev" "noexec,nosuid,nodev"
        echo "lvm: mounted ivg/{var,log,home,gamesusr,gamesvar} with stock fstab flags"
    fi
fi

# Mount /var sub-tmpfs AFTER /dev/ivg/var is mounted on /var
mkdir -p /var/run /var/lock /var/empty
if [ ! -L /var/run ]; then
    mountpoint -q /var/run || mount -t tmpfs -o mode=0755,nosymfollow,nosuid,nodev tmpfs /var/run 2>/dev/null || true
fi
mkdir -p /var/run/service-shell /var/run/uptime /var/lib/alsa /mnt/media
mountpoint -q /var/run/service-shell || mount -t tmpfs -o mode=0750,nosymfollow,nosuid,nodev tmpfs /var/run/service-shell 2>/dev/null || true
mountpoint -q /var/lock || mount -t tmpfs -o mode=0755,nosymfollow,nosuid,nodev,noexec tmpfs /var/lock 2>/dev/null || true
mountpoint -q /var/empty || mount -t tmpfs -o mode=0700,nosymfollow,noexec,nosuid,nodev,size=1M tmpfs /var/empty 2>/dev/null || true
mkdir -p /var/lock/norootlocks
chmod 777 /var/lock/norootlocks 2>/dev/null || true

# Record VirGL vs llvmpipe mode as root before kernel.dmesg_restrict=1 hides dmesg from user tesla.
if grep -q "virgl" /sys/class/drm/card0/device/uevent 2>/dev/null && dmesg 2>/dev/null | grep -qi "virgl 3d acceleration enabled"; then
    echo "virgl" > /run/qemu-gl-mode
else
    echo "llvmpipe" > /run/qemu-gl-mode
fi
chmod 0644 /run/qemu-gl-mode

# Hostname + Network + virtual CAN (vcan0; paired with stock Tesla vehiclelink.ko on 192.168.90.255:1234)
[ -f /etc/hostname ] && hostname -F /etc/hostname 2>/dev/null || true
ip link set lo up
ip addr add 192.168.90.100/24 brd 192.168.90.255 dev eth0 2>/dev/null || true
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null || true
ip route replace default via 10.0.2.2 dev eth0 2>/dev/null || true
ip link set eth0 up

ip link show vcan0 >/dev/null 2>&1 || ip link add dev vcan0 type vcan 2>/dev/null || true
ip link set up vcan0 2>/dev/null || true

if [ -f /usr/local/bin/qtcar-start.sh ] && [ -d /home/tesla ]; then
    if ! cmp -s /usr/local/bin/qtcar-start.sh /home/tesla/start.sh 2>/dev/null; then
        cp /usr/local/bin/qtcar-start.sh /home/tesla/start.sh 2>/dev/null || true
        chmod 0755 /home/tesla/start.sh 2>/dev/null || true
    fi
fi
chown -R tesla:tesla /home/tesla 2>/dev/null || true

# Apply stock sysctl hardening (fs.protected_symlinks=1, dmesg_restrict=1, kptr_restrict=1, etc.)
if [ -f /etc/sysctl.conf ] && command -v sysctl >/dev/null 2>&1; then
    sysctl -q -p /etc/sysctl.conf 2>/dev/null || true
fi

# Mount securityfs and load ALL stock compiled AppArmor profiles from /etc/apparmor.compiled/
# (udevd, lvm, format-usb, and ice-updater have no AppArmor profile in stock 2026.26.6.5.ice either).
if [ -d /sys/kernel/security ]; then
    mountpoint -q /sys/kernel/security || mount -t securityfs securityfs /sys/kernel/security 2>/dev/null || true
    if [ -x /sbin/apparmor_parser ] || [ -x /usr/sbin/apparmor_parser ] || command -v apparmor_parser >/dev/null 2>&1; then
        apparmor_parser --replace --binary /etc/apparmor.compiled/ 2>/dev/null || {
            for aa_prof in /etc/apparmor.compiled/*; do
                [ -f "$aa_prof" ] && apparmor_parser --replace --binary "$aa_prof" 2>/dev/null || true
            done
        }
    fi
fi

# Populate minimal /var/etc platform files & fused state markers matching /etc/runit/1
mkdir -p /var/etc
[ -f /var/etc/chassistype ] || echo "Model3" > /var/etc/chassistype
[ -f /var/etc/usbtype ] || echo "0" > /var/etc/usbtype
[ -f /var/etc/hubtype ] || echo "0" > /var/etc/hubtype
[ -f /var/etc/isebuck ] || echo "0" > /var/etc/isebuck
[ -f /var/etc/dashw ] || echo "3" > /var/etc/dashw
if [ -x /usr/bin/is-fused ] && /usr/bin/is-fused >/dev/null 2>&1; then
    touch /var/run/is-fused /var/run/is-factory-gated
    chmod 0400 /var/run/is-fused /var/run/is-factory-gated
    if /usr/bin/is-fused --no-fuse-sentinel >/dev/null 2>&1; then
        touch /var/run/is-fused-no-sentinel /var/run/is-factory-gated-no-sentinel
        chmod 0400 /var/run/is-fused-no-sentinel /var/run/is-factory-gated-no-sentinel
    fi
fi

# Mount cgroups matching /etc/runit/1 so unmodified /etc/sv/*/run work natively.
mkdir -p /sys/fs/cgroup
mountpoint -q /sys/fs/cgroup || mount -t tmpfs -o mode=0755,nosymfollow,noexec,nosuid,nodev cgroup_root /sys/fs/cgroup 2>/dev/null || true
for cg in cpuset memory net_cls freezer cpu; do
    mkdir -p "/sys/fs/cgroup/$cg"
    if ! mountpoint -q "/sys/fs/cgroup/$cg"; then
        if [ "$cg" = "cpu" ]; then
            mount -t cgroup -o cpu,cpuacct,rw,noexec,nosuid,nodev cgroup "/sys/fs/cgroup/$cg" 2>/dev/null || true
        else
            mount -t cgroup -o "$cg,rw,noexec,nosuid,nodev" cgroup "/sys/fs/cgroup/$cg" 2>/dev/null || true
        fi
    fi
done

create_shared_dir() {
    local owner="$1"
    local mode="$2"
    local path="$3"

    mkdir -p "$path"
    chown -hR "$owner" "$path" 2>/dev/null || chown -hR tesla:tesla "$path"
    chmod "$mode" "$path"
}

start_service_supervisor() {
    local name="$1"
    local service="/etc/sv/$name"
    local runsv_bin=""

    [ -x "$service/run" ] || return 0
    if [ -x /sbin/runsv ]; then
        runsv_bin=/sbin/runsv
    elif [ -x /usr/bin/runsv ]; then
        runsv_bin=/usr/bin/runsv
    else
        echo "runit: runsv not found, not supervising $name"
        return 0
    fi

    mkdir -p "/run/service/$name" "/run/service/$name/log"

    if pgrep -f "runsv $service" >/dev/null 2>&1; then
        return 0
    fi

    echo "runit: starting supervisor for $name"
    "$runsv_bin" "$service" </dev/null >/dev/null 2>&1 &
}

# QtCar's stock /etc/sv/qtcar/run normally creates these before the UI starts.
# In QEMU we launch QtCar directly, so prepare the app/runtime directories here.
create_shared_dir "tesla:tesla" "0770" "/opt/games/run/tidk"
create_shared_dir "tesla:tesla-apps" "0770" "/opt/games/run/tesla-apps"
create_shared_dir "tesla:input-to-virtual" "0770" "/opt/games/run/i2v"
create_shared_dir "tesla:gamepad-to-virtual" "0770" "/opt/games/run/g2v"
create_shared_dir "tesla:tesla" "0770" "/var/lib/feature"
create_shared_dir "tesla:video" "0770" "/var/run/video"
create_shared_dir "tesla:tesla" "0700" "/var/run/notetaker"
create_shared_dir "tesla:perf_monitor" "2770" "/var/run/perf"
create_shared_dir "tesla:chromium-webapp-adapter" "0750" "/opt/games/var/tesla-chromium-webapp-adapter"
rm -rf /run/chromium /run/chromium-app
mkdir -p /run/chromium /run/chromium-app
chown tesla:tesla /run/chromium /run/chromium-app
chmod 0755 /run/chromium /run/chromium-app
touch /var/run/test_id
chown tesla:tesla /var/run/test_id
chmod 0644 /var/run/test_id

# Load stock Tesla modular USB/CAN drivers from /lib/modules/<uname -r>/
# 26.6.5 (-PLK): usbhid.ko, hid-generic.ko, usb-storage.ko, vehiclelink.ko as modules.
# 38.6 AMD (-INFOZ): usbhid/usb-storage are built into the kernel; hid-generic.ko and
# vehiclelink.ko are stock modules in the rootfs (modprobe is a no-op for built-ins).
KREL="$(uname -r)"
if [ "$KREL" = "5.4.302-PLK" ] || [ "$KREL" = "5.4.302-INFOZ" ]; then
    modprobe usbhid 2>/dev/null || true
    modprobe hid-generic 2>/dev/null || true
    modprobe usb-storage 2>/dev/null || true
    modprobe vehiclelink 2>/dev/null || true
elif [ "$KREL" = "6.6.14-0-lts" ] && [ -f /boot/modloop-lts ]; then
    mkdir -p /.modloop
    mount -o loop /boot/modloop-lts /.modloop 2>/dev/null || true
    ln -sf /.modloop/modules/6.6.14-0-lts /lib/modules/6.6.14-0-lts
    for mod in virtio_gpu ehci_pci ehci_hcd usbhid hid_generic evdev uinput; do
        modprobe "$mod" 2>/dev/null || true
    done
fi

# Start stock runit supervisors for the 127.0.0.1:4032 & USB mounting flows
# plus the external app supervisors QtCar expects (escalator, Chromium, etc.).
mkdir -p /var/run/dbus
chown root:root /var/run/dbus
rm -f /var/run/dbus/system_bus_socket
start_service_supervisor syslog
start_service_supervisor dbus
start_service_supervisor udev
start_service_supervisor qtcar-startup
start_service_supervisor qtcar-carserver
start_service_supervisor escalator
start_service_supervisor dbus-session-tesla
start_service_supervisor dbus-session-mediaserver
start_service_supervisor gvfs-session-mediaserver
start_service_supervisor gst-register
start_service_supervisor chromium
start_service_supervisor chromium-app
start_service_supervisor chromium-adapter

# USB, media, and camera stock supervisors (services with a 'down' file stay idle until triggered)
start_service_supervisor usbupdate-server
start_service_supervisor lightshow-parser
start_service_supervisor lightshow-player
start_service_supervisor gamepad-to-virtual
start_service_supervisor inductivechargerd
start_service_supervisor usb-mic-control
start_service_supervisor dashcam
sleep 1
start_service_supervisor mounterd
# Stock runsvdir starts every service without a 'down' file; in 26.6.5 this one was
# launched manually for tests. Supervise it here (it evaluates /var/etc/isebuck as root).
start_service_supervisor media-webapp-server

# Apply full stock /sbin/firewall (all /etc/firewall.d/*.nat and *.iptables).
# In normal mode keep QEMU SLIRP SSH (port 22) open; in STRICT_AUDIT=1 leave stock iptables untouched.
if [ -x /sbin/firewall ] && command -v iptables >/dev/null 2>&1; then
    if /sbin/firewall 2>/tmp/firewall.err; then
        if [ "$STRICT_AUDIT" = "1" ]; then
            echo "firewall: STRICT_AUDIT=1 loaded pure stock /sbin/firewall (no SSH exception)"
        else
            iptables -I INPUT 1 -i lo -j ACCEPT
            iptables -I INPUT 2 -i eth0 -p tcp --dport 22 -j ACCEPT
            iptables -I INPUT 3 -i eth0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
            echo "firewall: loaded stock /sbin/firewall + QEMU SSH exception"
        fi
    else
        echo "firewall: stock /sbin/firewall failed (see /tmp/firewall.err), applying USB/media subset"
        for fw in mounterd.iptables qtcar-mediaserver.iptables lightshow-parser.iptables dashcam.iptables; do
            if [ -f "/etc/firewall.d/$fw" ]; then
                {
                    echo "*filter"
                    echo ":INTERNET - [0:0]"
                    sh "/etc/firewall.d/$fw"
                    echo "COMMIT"
                } | iptables-restore --noflush 2>/dev/null || true
            fi
        done
    fi
fi

# Keep QEMU SLIRP SSH reachable in normal mode even when stock /sbin/firewall fails
# (38.6 needs a missing DSCP extension in this rebuilt kernel) and the USB/media subset
# leaves the INPUT policy at DROP. STRICT_AUDIT=1 keeps the stock firewall untouched.
if [ "$STRICT_AUDIT" != "1" ] && command -v iptables >/dev/null 2>&1; then
    iptables -C INPUT -i lo -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i lo -j ACCEPT
    iptables -C INPUT -i eth0 -p tcp --dport 22 -j ACCEPT 2>/dev/null || iptables -I INPUT 2 -i eth0 -p tcp --dport 22 -j ACCEPT
    iptables -C INPUT -i eth0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || iptables -I INPUT 3 -i eth0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
fi

# Trigger udev coldplug for USB/input devices so stock 80-drivers.rules runs on boot
udevadm trigger --type=subsystems --action=add 2>/dev/null || true
udevadm trigger --type=devices --action=add 2>/dev/null || true
udevadm settle --timeout=5 2>/dev/null || true

# Create /dev/input/ device nodes from sysfs if devtmpfs missed any, keeping stock
# root:input (0660) permissions (tesla is in groups 'input' and 'video').
mkdir -p /dev/input
for dev in /sys/class/input/event*/dev; do
    [ -f "$dev" ] || continue
    name=$(basename "$(dirname "$dev")")
    if [ ! -e "/dev/input/$name" ]; then
        IFS=: read -r major minor < "$dev"
        mknod "/dev/input/$name" c "$major" "$minor" 2>/dev/null || true
        chown root:input "/dev/input/$name" 2>/dev/null || true
        chmod 0660 "/dev/input/$name" 2>/dev/null || true
    fi
done

if [ ! -e /dev/uinput ] && [ -f /sys/class/misc/uinput/dev ]; then
    IFS=: read -r major minor < /sys/class/misc/uinput/dev
    mknod /dev/uinput c "$major" "$minor" 2>/dev/null || true
    chown root:input /dev/uinput 2>/dev/null || true
    chmod 0660 /dev/uinput 2>/dev/null || true
fi

# Match stock 50-udev-default.rules permissions on DRM char devices without touching /dev/dri/by-path.
for dri_node in /dev/dri/card*; do
    [ -c "$dri_node" ] || continue
    chown root:video "$dri_node" 2>/dev/null || true
    chmod 0660 "$dri_node" 2>/dev/null || true
done
for dri_node in /dev/dri/renderD*; do
    [ -c "$dri_node" ] || continue
    chown root:video "$dri_node" 2>/dev/null || true
    chmod 0666 "$dri_node" 2>/dev/null || true
done

# Ensure DRI path symlink exists (already baked into rootfs.sqsh; skip if read-only)
if [ ! -e /usr/lib/x86_64-linux-gnu/dri ] && [ "$ROOT_IS_RO" = "0" ]; then
    mkdir -p /usr/lib/x86_64-linux-gnu
    ln -sf /usr/lib/dri /usr/lib/x86_64-linux-gnu/dri
fi

# Update Xorg input config in /run (works identically on ro squashfs and rw ext4).
TABLET_DEV=""
KBD_DEV=""
for name_file in /sys/class/input/event*/device/name; do
    [ -f "$name_file" ] || continue
    evname=$(cat "$name_file" 2>/dev/null)
    evdev="/dev/input/$(basename "$(dirname "$(dirname "$name_file")")")"
    case "$evname" in
        *QEMU*Tablet*) TABLET_DEV="$evdev" ;;
        *keyboard*|*Translated*) KBD_DEV="$evdev" ;;
    esac
done

XORG_INPUT_TARGET="/etc/X11/xorg.conf.d/20-input.conf"
if [ -f /etc/X11/xorg.conf.d/20-input.conf.tmpl ]; then
    cp /etc/X11/xorg.conf.d/20-input.conf.tmpl /run/xorg-20-input.conf
    XORG_INPUT_TARGET="/run/xorg-20-input.conf"
fi
if [ -n "$TABLET_DEV" ]; then
    sed -i "s|/dev/input/event1|$TABLET_DEV|" "$XORG_INPUT_TARGET"
    echo "Xorg input: tablet=$TABLET_DEV"
fi
if [ -n "$KBD_DEV" ]; then
    sed -i "s|/dev/input/event0|$KBD_DEV|" "$XORG_INPUT_TARGET"
    echo "Xorg input: keyboard=$KBD_DEV"
fi
if [ "$XORG_INPUT_TARGET" = "/run/xorg-20-input.conf" ]; then
    mountpoint -q /etc/X11/xorg.conf.d/20-input.conf || mount --bind /run/xorg-20-input.conf /etc/X11/xorg.conf.d/20-input.conf 2>/dev/null || true
fi

# Start x11-input-proxy: translates usb-tablet events into both X11 clicks
# and a uinput multitouch device for QtCar's TouchDriver.
/usr/local/bin/x11-input-proxy &

# Wait for x11-input-proxy to create its "Tesla Touch Proxy" uinput device (up to 5s),
# then expose it as /dev/input/touch for QtCar's --touch argument.
for _i in 1 2 3 4 5; do
    for _name in /sys/devices/virtual/input/input*/name; do
        [ -f "$_name" ] || continue
        if grep -q "Tesla Touch Proxy" "$_name"; then
            _input_dir=$(dirname "$_name")
            for _ev in "$_input_dir"/event*; do
                [ -d "$_ev" ] || continue
                _evname=$(basename "$_ev")
                if [ ! -e "/dev/input/$_evname" ] && [ -f "$_ev/dev" ]; then
                    IFS=: read -r _maj _min < "$_ev/dev"
                    mknod "/dev/input/$_evname" c "$_maj" "$_min" 2>/dev/null || true
                fi
                chown root:input "/dev/input/$_evname" 2>/dev/null || true
                chmod 0660 "/dev/input/$_evname" 2>/dev/null || true
                ln -sf "/dev/input/$_evname" /dev/input/touch
                echo "touch: /dev/input/touch -> /dev/input/$_evname"
                break 3
            done
        fi
    done
    echo "touch: waiting for x11-input-proxy device... ($_i/5)"
    sleep 1
done
if [ ! -e /dev/input/touch ]; then
    echo "touch: ERROR - x11-input-proxy device not found, /dev/input/touch missing"
fi

rm -f /tmp/.X0-lock /tmp/.X11-unix/X0
if [ -f /etc/sv/x/run ] && { [ -x /sbin/runsv ] || [ -x /usr/bin/runsv ]; }; then
    # Supervise QEMU Xorg under /etc/sv/x without modifying the read-only rootfs so
    # stock services that call `sv start x` (e.g., qtcar-mediaserver) succeed natively.
    cat <<'EOX' > /run/qemu-sv-x-run
#!/bin/bash
rm -f /tmp/.X0-lock /tmp/.X11-unix/X0
exec /usr/bin/Xorg
EOX
    chmod 0755 /run/qemu-sv-x-run
    mountpoint -q /etc/sv/x/run || mount --bind /run/qemu-sv-x-run /etc/sv/x/run 2>/dev/null || true
    start_service_supervisor x
else
    /usr/bin/Xorg &
fi
export DISPLAY=:0

# Wait for X to start before asking it to change modes.
for _i in 1 2 3 4 5 6 7 8 9 10; do
    if xrandr >/tmp/xrandr.log 2>&1; then
        break
    fi
    echo "Xorg: waiting for DISPLAY=$DISPLAY... ($_i/10)"
    sleep 1
done

if ! xrandr -s 1920x1200; then
    echo "Xorg: failed to set 1920x1200"
    cat /tmp/xrandr.log 2>/dev/null
fi

# Start qtcar-mediaserver once Xorg is ready so `sv start x` succeeds immediately.
start_service_supervisor qtcar-mediaserver

if [ "$CAN_SIM" = "1" ] && [ -x /usr/local/bin/can-gw-sim ]; then
    /usr/local/bin/can-gw-sim --daemon >/dev/null 2>&1 &
    echo "can-gw-sim: started periodic ETH_CAN telemetry -> 192.168.90.255:1234 (vehiclelink -> vcan0)"
fi

if [ "$STRICT_AUDIT" = "1" ]; then
    echo "strict-audit: sshd disabled (use serial console ttyS0)"
else
    /usr/sbin/sshd -f /etc/ssh/sshd_config_qemu &
fi
