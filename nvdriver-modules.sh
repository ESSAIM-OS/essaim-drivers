#!/bin/sh
# Compile alternative open NVIDIA kernel modules (nvdriver: nvidia_rs.ko) for each kernel in kernels.txt
# into one .deb per kernel, plus a shared firmware/helper .deb and corresponding source archive.
# Usage (root, disposable Debian 13): sh nvdriver-modules.sh VERSION OUT_DIR
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
VER="$1"
OUT="$2"
mkdir -p "$OUT"
KERNELS=$(grep -v -E '^(#|$)' "$HERE/kernels.txt")
COMMIT=$(awk -v v="$VER" '$1 == v { print $2 }' "$HERE/nvdriver.commits" | head -1)
[ -n "$COMMIT" ] || die "commit missing in nvdriver.commits for $VER"

bootstrap
nvidia_sources
$APT update >/dev/null
$APT install git build-essential gcc make python3 zstd tar gzip cpio file bc flex bison libssl-dev libelf-dev pahole >/dev/null

snapshot_headers() {
    pkg="linux-headers-$1"
    info=$(curl -fsS "https://snapshot.debian.org/mr/binary/$pkg/") || die "$pkg unknown on snapshot.debian.org"
    bver=$(echo "$info" | grep -o '"binary_version": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    files=$(curl -fsS "https://snapshot.debian.org/mr/binary/$pkg/$bver/binfiles?fileinfo=1")
    archive=$(echo "$files" | grep -o '"archive_name": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    seen=$(echo "$files" | grep -o '"first_seen": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    [ -n "$archive" ] && [ -n "$seen" ] || die "$pkg: snapshot archive timestamp not found"
    case "$archive" in
        debian-security) suites="trixie-security" ;;
        *) suites="trixie trixie-updates trixie-proposed-updates" ;;
    esac
    cat > /etc/apt/sources.list.d/snapshot.sources <<EOF
Types: deb
URIs: https://snapshot.debian.org/archive/$archive/$seen/
Suites: $suites
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
Check-Valid-Until: no
EOF
    $APT update >/dev/null
    $APT install "$pkg" >/dev/null
}

for k in $KERNELS; do
    echo "== headers $k"
    $APT install "linux-headers-$k" >/dev/null 2>&1 || snapshot_headers "$k"
done

echo "== cloning nvdriver/nvdriver at $COMMIT"
NVSRC=/tmp/nvdriver-src
rm -rf "$NVSRC"
mkdir -p "$NVSRC"
git -C "$NVSRC" init -q
git -C "$NVSRC" remote add origin https://github.com/nvdriver/nvdriver.git
git -C "$NVSRC" fetch --depth 1 origin "$COMMIT" >/dev/null
git -C "$NVSRC" checkout -q FETCH_HEAD
if [ -f "$HERE/patches/nvdriver-$VER.patch" ]; then
    echo "== applying Essaim OS optimization patch patches/nvdriver-$VER.patch"
    git -C "$NVSRC" apply --whitespace=nowarn "$HERE/patches/nvdriver-$VER.patch"
    git -C "$NVSRC" add -A
    git -C "$NVSRC" -c user.name="ESSAIM-OS" -c user.email="noreply@essaimos.com" \
        commit -q -m "nvdriver $VER: Essaim OS low-power mining & R620 GSP-RM edition"
fi
cd "$NVSRC"

SRC_TAR="essaim-nvdriver-source_${VER}.tar.xz"
git archive --format=tar --prefix="nvdriver-${VER}/" HEAD | xz -T0 -6 -c > "$OUT/$SRC_TAR"
echo "$SRC_TAR" > "$OUT/nvdriver-$VER.source"

TOOLCHAIN=$(sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' rust-toolchain.toml | head -1)
[ -n "$TOOLCHAIN" ] || TOOLCHAIN="stable"
echo "== installing compiler toolchain ($TOOLCHAIN)"
export RUSTUP_HOME=/tmp/tc-up CARGO_HOME=/tmp/tc-cargo
curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "$TOOLCHAIN" --target x86_64-unknown-none >/dev/null
export PATH="/tmp/tc-cargo/bin:$PATH"

echo "== packaging essaim-nvdriver-firmware_${VER}_amd64.deb"
FW_ROOT=$(mktemp -d)
FW_WORK=/tmp/fw-work
mkdir -p "$FW_WORK" "$FW_ROOT/usr/lib/essaim/nvdriver" "$FW_ROOT/usr/lib/firmware/nvidia" "$FW_ROOT/DEBIAN"
cp "$NVSRC/tools/bind_dev_nodes.sh" "$FW_ROOT/usr/lib/essaim/nvdriver/bind_dev_nodes.sh"
chmod 755 "$FW_ROOT/usr/lib/essaim/nvdriver/bind_dev_nodes.sh"

for ver in 580.178.04 620.70.06; do
    base="nvidia-linux-x86_64-${ver}-firmware.tar.zst"
    url="https://github.com/nvdriver/nvdriver-firmware/releases/download/linux-v${ver}/${base}"
    curl -fsSL -o "$FW_WORK/$base" "$url"
    curl -fsSL -o "$FW_WORK/$base.sha256" "${url}.sha256"
    (cd "$FW_WORK" && sha256sum -c "$base.sha256" >/dev/null)
    mkdir -p "$FW_WORK/ext-$ver"
    tar --zstd -xf "$FW_WORK/$base" -C "$FW_WORK/ext-$ver"
    sub=$(find "$FW_WORK/ext-$ver" -maxdepth 2 -name manifest.json -printf '%h\n' | head -1)
    [ -n "$sub" ] || die "manifest.json missing in $base"
    chown -R 0:0 "$FW_WORK/ext-$ver"
    chmod -R go-w "$FW_WORK/ext-$ver"
    python3 "$NVSRC/tools/install_gsp_firmware.py" --destdir "$FW_ROOT" "$sub" >/dev/null
done

rm -f "$FW_ROOT/usr/lib/firmware/nvdriver/.install.lock"

RUN_580="$FW_WORK/NVIDIA-Linux-x86_64-580.178.04-no-compat32.run"
# Official SHA-256 from nvdriver-firmware manifest
RUN_580_SHA="1833c8c5c53481dfab46df442c3de26ec5d4c35084e03d94ad93746d29899750"
curl -fsSL -o "$RUN_580" "https://download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04-no-compat32.run"
printf '%s  %s\n' "$RUN_580_SHA" "$RUN_580" | sha256sum -c - >/dev/null
sh "$RUN_580" --extract-only --target "$FW_WORK/run-580" >/dev/null
RM_OBJ="$FW_WORK/run-580/kernel-open/nvidia/nv-kernel.o_binary"
[ -f "$RM_OBJ" ] || die "nv-kernel.o_binary missing in 580.178.04"

for chip in gb202 ad102 ga102; do
    python3 "$NVSRC/tools/extract_gsp_boot_ucode.py" \
        --rm-object "$RM_OBJ" \
        --chip "$chip" \
        --out-dir "$FW_ROOT/usr/lib/firmware/nvidia" >/dev/null
done

if [ -f "$NVSRC/tools/extract_gv100_firmware.py" ]; then
    (cd "$NVSRC" && python3 tools/extract_gv100_firmware.py --rm-object "$RM_OBJ" --family all >/dev/null) || true
    if [ -d "$NVSRC/target/firmware/nvidia-rs" ]; then
        mkdir -p "$FW_ROOT/usr/lib/firmware"
        cp -r "$NVSRC/target/firmware/nvidia-rs" "$FW_ROOT/usr/lib/firmware/"
    fi
fi

mkdir -p "$FW_ROOT/usr/share/doc/essaim-nvdriver-firmware"
cp "$NVSRC/LICENSE" "$FW_ROOT/usr/share/doc/essaim-nvdriver-firmware/copyright"

cat > "$FW_ROOT/DEBIAN/control" <<EOF
Package: essaim-nvdriver-firmware
Version: $VER
Architecture: amd64
Maintainer: Essaim OS <noreply@essaimos.com>
Section: non-free-firmware/kernel
Priority: optional
Description: GSP-RM, pre-GSP boot firmwares and device helper for nvdriver $VER
 Bundled signed GPU firmwares (580.178.04 / 620.70.06) and device node helper for Essaim OS.
EOF
FW_DEB="essaim-nvdriver-firmware_${VER}_amd64.deb"
dpkg-deb --root-owner-group -Zxz --build "$FW_ROOT" "$OUT/$FW_DEB" >/dev/null
rm -rf "$FW_ROOT" "$FW_WORK"
FW_SIZE=$(stat -c %s "$OUT/$FW_DEB")
FW_SHA=$(sha256sum "$OUT/$FW_DEB" | cut -d' ' -f1)
printf '%s\t%s\t%s\t%s\t%s\n' "$FW_DEB" "$FW_SIZE" "$FW_SHA" "essaim-nvdriver-firmware" "$VER" > "$OUT/nvdriver-$VER.firmware.tsv"
echo "   $FW_DEB ($((FW_SIZE / 1024 / 1024)) MB)"

: > "$OUT/nvdriver-$VER.modules.tsv"
for k in $KERNELS; do
    echo "== nvdriver $VER modules for $k"
    cd "$NVSRC"
    make KERNEL_UNAME="$k" clean >/dev/null 2>&1 || true
    make -j"$(nproc)" KERNEL_UNAME="$k" modules >/dev/null
    [ -f kernel-open/nvidia_rs.ko ] || die "nvidia_rs.ko missing after build ($k)"

    ROOT=$(mktemp -d)
    DEST="$ROOT/lib/modules/$k/updates/essaim"
    mkdir -p "$DEST" "$ROOT/DEBIAN"
    for ko in kernel-open/nvidia_rs.ko kernel-open/nvidia_rs_modeset.ko kernel-open/nvidia_rs_drm.ko kernel-open/nvidia_rs_peermem.ko; do
        [ -f "$ko" ] || continue
        magic=$(modinfo -F vermagic "$ko" | awk '{print $1}')
        [ "$magic" = "$k" ] || die "$(basename "$ko"): vermagic $magic instead of $k"
        xz -C crc32 -T1 -c "$ko" > "$DEST/$(basename "$ko").xz"
    done

    cat > "$ROOT/DEBIAN/control" <<EOF
Package: essaim-nvdriver-modules
Version: $VER
Architecture: amd64
Maintainer: Essaim OS <noreply@essaimos.com>
Section: kernel
Priority: optional
Depends: essaim-nvdriver-firmware (= $VER)
Description: Precompiled alternative open NVIDIA kernel modules $VER for kernel $k
 Built by Essaim OS from nvdriver $VER ($COMMIT) for compiler-free optional switching.
EOF
    cat > "$ROOT/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if [ "\$1" = configure ] && [ -e /lib/modules/$k/modules.builtin ]; then depmod -a $k; fi
EOF
    cat > "$ROOT/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
if [ -e /lib/modules/$k/modules.builtin ]; then depmod -a $k || true; fi
EOF
    chmod 755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/postrm"
    FILE="nvdriver-modules-$VER-$(echo "$k" | tr '+' '_').deb"
    dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$OUT/$FILE" >/dev/null
    rm -rf "$ROOT"
    SIZE=$(stat -c %s "$OUT/$FILE")
    SHA=$(sha256sum "$OUT/$FILE" | cut -d' ' -f1)
    printf '%s\t%s\t%s\t%s\n' "$k" "$FILE" "$SIZE" "$SHA" >> "$OUT/nvdriver-$VER.modules.tsv"
    echo "   $FILE ($((SIZE / 1024 / 1024)) MB)"
done
echo "== nvdriver $VER ready: $OUT"
