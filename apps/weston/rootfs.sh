#!/bin/sh
# Build /rootfs for the weston image: the programs and the modules in ELF,
# every library that they need, and the data in DATA. Nothing else of the
# Debian packages goes into the image.
set -eu

L=/usr/lib/x86_64-linux-gnu

# Programs and modules. weston loads the backends, the renderer and the
# shell by name, and EGL and GBM load the Mesa libraries by name, so ldd
# does not find them from /usr/bin/weston.
ELF="
/usr/bin/weston
/usr/sbin/seatd
$L/weston/libexec_weston.so.0
$L/weston/kiosk-shell.so
$L/libweston-14/drm-backend.so
$L/libweston-14/headless-backend.so
$L/libweston-14/gl-renderer.so
$L/libEGL_mesa.so.0
$L/gbm/dri_gbm.so
"

# Data: the Mesa drivers (names that all point to one library), the EGL
# vendor file, the Mesa and libdrm tables, the keyboard layouts, the
# libinput device quirks, the C.UTF-8 locale and the linker configuration.
DATA="
$L/dri
/usr/share/glvnd/egl_vendor.d
/usr/share/drirc.d
/usr/share/libdrm
/usr/share/X11/xkb
/usr/share/libinput
/usr/lib/locale/C.utf8
/etc/ld.so.conf
/etc/ld.so.conf.d
"

mkdir -p /rootfs/usr/bin /rootfs/usr/sbin /rootfs/usr/lib /rootfs/usr/lib64 \
    /rootfs/etc /rootfs/run /rootfs/usr/share/licenses
mkdir -m 1777 /rootfs/tmp
for d in bin sbin lib lib64; do ln -s "usr/$d" "/rootfs/$d"; done

# copy <path>: copy a file or a directory to the same path in /rootfs.
# For a link, copy the link and what it points to. The directory part is
# made real first, so that /lib/... lands in /usr/lib/....
copy() {
    p="$(realpath "$(dirname "$1")")/$(basename "$1")"
    while [ -L "$p" ]; do
        cp -P --parents "$p" /rootfs
        target=$(readlink "$p")
        case "$target" in
            /*) p="$target" ;;
            *) p="$(dirname "$p")/$target" ;;
        esac
        p="$(realpath "$(dirname "$p")")/$(basename "$p")"
    done
    [ -e "/rootfs$p" ] || cp -a --parents "$p" /rootfs
}

for f in $ELF $DATA; do copy "$f"; done

# Add the libraries of every ELF file, and theirs, until nothing is new.
while :; do
    before=$(find /rootfs -type f | wc -l)
    find /rootfs/usr -type f \( -name '*.so*' -o -perm -u+x \) | sed 's|^/rootfs||' \
        | while read -r f; do
            ldd "$f" 2>/dev/null | awk '$2 == "=>" && $3 ~ /^\// { print $3 } $1 ~ /^\// { print $1 }'
        done | sort -u | while read -r lib; do copy "$lib"; done
    [ "$(find /rootfs -type f | wc -l)" = "$before" ] && break
done

# The linker cache: without it, ld.so does not search $L.
ldconfig -r /rootfs

# seatd looks up the group of its socket (-g app) by name.
printf 'root:x:0:0:root:/:/nonexistent\napp:x:100:103:app:/:/nonexistent\n' > /rootfs/etc/passwd
printf 'root:x:0:\napp:x:103:\n' > /rootfs/etc/group

# The copyright file of every package that has a file in the image.
find /rootfs/usr /rootfs/etc -type f | sed 's|^/rootfs||' | xargs dpkg-query -S 2>/dev/null \
    | sed 's/: .*//; s/:amd64//' | tr ',' '\n' | tr -d ' ' | sort -u | while read -r pkg; do
        if [ -f "/usr/share/doc/$pkg/copyright" ]; then
            install -D -m 0644 "/usr/share/doc/$pkg/copyright" "/rootfs/usr/share/licenses/$pkg/copyright"
        fi
    done

echo "rootfs: $(find /rootfs -type f | wc -l) files, $(du -sh /rootfs | cut -f1)," \
    "$(find /rootfs/usr/share/licenses -mindepth 1 -maxdepth 1 | wc -l) packages"
