#!/bin/sh
# Verify offline installation and clean removal of precompiled nvdriver packages side-by-side
# with the worker's existing NVIDIA userspace & kernel module stack.
# Usage (root, disposable Debian 13): sh nvdriver-test.sh VERSION OUT_DIR
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
VER="$1"
OUT="$2"
MODS="$OUT/nvdriver-$VER.modules.tsv"
FWT="$OUT/nvdriver-$VER.firmware.tsv"
[ -s "$MODS" ] || die "$MODS missing: run nvdriver-modules.sh first"
[ -s "$FWT" ] || die "$FWT missing: run nvdriver-modules.sh first"

bootstrap
nvidia_sources
$APT update >/dev/null
echo "== simulated worker"
rig_base

FROM="$(image_nvidia_version)"
echo "== image base driver: NVIDIA $FROM (with dkms), then image-style cleanup"
rig_nvidia "$FROM"

KFIRST=$(head -1 "$MODS" | cut -f1)
MFILE=$(head -1 "$MODS" | cut -f2)
FWFILE=$(head -1 "$FWT" | cut -f1)

echo "== offline install of nvdriver $VER alongside NVIDIA $FROM"
dpkg --force-confdef --force-confold -i "$OUT/$FWFILE" "$OUT/$MFILE" >/dev/null
audit=$(dpkg --audit)
[ -z "$audit" ] || die "incomplete dpkg install: $audit"

got=$(dpkg-query -W -f='${Version}' essaim-nvdriver-modules)
[ "$got" = "$VER" ] || die "essaim-nvdriver-modules at $got instead of $VER"
[ -f "/lib/modules/$KFIRST/updates/essaim/nvidia_rs.ko.xz" ] || die "nvidia_rs.ko.xz missing for $KFIRST"
[ -x "/usr/lib/essaim/nvdriver/bind_dev_nodes.sh" ] || die "bind_dev_nodes.sh missing"
[ -f "/usr/lib/firmware/nvidia/gb202/gsp/fmc-580.bin" ] || die "gb202 fmc-580.bin missing"
[ -f "/usr/lib/firmware/nvdriver/580.178.04/gsp_ga10x.bin" ] || die "580.178.04 gsp_ga10x.bin missing"

# Stock NVIDIA userspace & kernel module must remain intact for zero-download rollback.
dpkg-query -W -f='${Status}' libcuda1 | grep -q 'ok installed' || die "libcuda1 lost"

echo "== offline removal back to official NVIDIA module"
dpkg --purge essaim-nvdriver-modules essaim-nvdriver-firmware >/dev/null
if dpkg-query -W -f='${Status}' essaim-nvdriver-modules 2>/dev/null | grep -q 'ok installed'; then
    die "essaim-nvdriver-modules still installed after purge"
fi
[ ! -e "/lib/modules/$KFIRST/updates/essaim/nvidia_rs.ko.xz" ] || die "nvidia_rs.ko.xz left behind"
echo "== nvdriver $VER: offline install & removal succeeded"
