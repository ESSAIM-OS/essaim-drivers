#!/bin/sh
# Resolve AMD OpenCL (ROCm) packages and Debian dependencies, and verify offline install, switch from and back to the
# previous listed version, and removal on a simulated worker.
# Usage (root, disposable Debian 13): sh rocm-test.sh VERSION OUT_DIR
# Outputs OUT_DIR/rocm-VERSION.packages.tsv and the Essaim companion package (see build_rocm_extra in lib.sh)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
VER="$1"
OUT="$2"
mkdir -p "$OUT"
FROM=$(grep -v -E '^(#|$)' "$HERE/rocm.txt" | awk -v v="$VER" '$1 == v { print prev } { prev = $1 }')

bootstrap
nvidia_sources
$APT update >/dev/null
echo "== simulated worker"
rig_base

# Resolve and download version $1 into /tmp/pack-$1, listed in /tmp/pack-$1.tsv (with the companion package).
resolve() {
    dir="/tmp/pack-$1"
    mkdir -p "$dir"
    amd_sources "$1"
    $APT update >/dev/null
    extra=$(build_rocm_extra "$1" /tmp)
    # Pass the companion package in the same apt resolution so its runtime deps (libelf1t64) are recorded.
    # shellcheck disable=SC2046
    print_uris "$extra" $(rocm_set "$1") | grep -v "^file:" > "$dir.uris"
    n=$(wc -l < "$dir.uris")
    [ "$n" -gt 3 ] || die "ROCm $1 package list unexpectedly short ($n)"
    if rocm_new "$1"; then
        grep -q "://stable.repo.amd.com/.*/amdrocm-base$(rocm_branch "$1")_$1-" "$dir.uris" || die "no AMD $1 package found in list"
        ! grep -q "/amdrocm-llvm" "$dir.uris" || die "AMD compiler package unexpectedly pulled"
    else
        grep -q "/rocm/apt/$1/" "$dir.uris" || die "no AMD $1 package found in list"
        grep -q "/rocm/apt/$1/.*/rocminfo_" "$dir.uris" || die "rocminfo did not come from AMD repo"
    fi
    ! grep -q -E "/(libc6-dev|libelf-dev|libtinfo-dev|libstdc\+\+-[0-9]+-dev)_" "$dir.uris" || die "development packages unexpectedly pulled"
    fetch_list "$dir.uris" "$dir" > "$dir.tsv"
    cp "$extra" "$dir/"
    echo "== $n packages for ROCm $1"
}

# AMD packages of a version purged when leaving it: same list as "remove" in publish.py.
remove_names() {
    vendor_names "/tmp/pack-$1.tsv" "$(rocm_host "$1")"
    if rocm_new "$1"; then echo rocm-core; fi
}

installed_core() { dpkg-query -W -f='${Status} ${Version}' rocm-core 2>/dev/null | sed -n 's/.* ok installed //p'; }

# Install version $1, purging packages of the previous version $2 that $1 no longer has, then check the result.
switch_to() {
    echo "== offline install of ROCm $1${2:+ from $2}"
    gone=""
    if [ -n "${2:-}" ]; then
        remove_names "$1" > /tmp/new-names
        gone=$(remove_names "$2" | grep -v -x -F -f /tmp/new-names || true)
    fi
    # shellcheck disable=SC2086
    offline_install "/tmp/pack-$1" "/tmp/pack-$1.tsv" $gone > /tmp/dpkg.log 2>&1 || { tail -30 /tmp/dpkg.log; die "install of ROCm $1 failed"; }
    case "$(installed_core)" in "$1"[.-]*) ;; *) die "rocm-core at '$(installed_core)' instead of $1" ;; esac
    [ "$(ls /etc/OpenCL/vendors/ | grep -ci amd)" = 1 ] || die "expected one AMD OpenCL ICD file: $(ls /etc/OpenCL/vendors/)"
    ICD=$(ls /etc/OpenCL/vendors/ | grep -i amd)
    LIB=$(cat "/etc/OpenCL/vendors/$ICD")
    case "$LIB" in
        /*) [ -e "$LIB" ] || die "AMD OpenCL library missing: $LIB" ;;
        *) ldconfig -p | grep -q "$LIB" || [ -e "/opt/rocm/lib/$LIB" ] || die "AMD OpenCL library not found: $LIB" ;;
    esac
    # Exact path run by the agent. Without an AMD card it stops on the missing amdgpu driver, once its libraries are loaded.
    [ -x /opt/rocm/bin/rocminfo ] || die "AMD rocminfo binary missing"
    /opt/rocm/bin/rocminfo > /tmp/rocminfo.log 2>&1 || true
    grep -q -i "ROCk module" /tmp/rocminfo.log || { cat /tmp/rocminfo.log; die "rocminfo does not start"; }
    python3 "$HERE/opencl-check.py" || die "AMD OpenCL cannot compile a program"
    for p in $gone; do
        ! dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed' || die "$p left behind"
    done
    ! dpkg-query -W -f='${Status}' libhsa-runtime64-1 2>/dev/null | grep -q 'ok installed' || die "Debian ROCm runtime mixed with AMD"
    echo "== ROCm $1: OK ($ICD -> $LIB)"
}

if [ -n "$FROM" ]; then resolve "$FROM"; fi
resolve "$VER"
cp "/tmp/pack-$VER.tsv" "$OUT/rocm-$VER.packages.tsv"
build_rocm_extra "$VER" "$OUT" >/dev/null

# Worker image always carries the preinstalled NVIDIA stack (plus compiler cleanup): ensure it stays intact.
echo "== base image NVIDIA stack + compiler cleanup"
rig_nvidia "$(image_nvidia_version)"

switch_to "$VER" ""
if [ -n "$FROM" ]; then
    switch_to "$FROM" "$VER"
    switch_to "$VER" "$FROM"
fi
dpkg-query -W -f='${Status}' nvidia-kernel-open-dkms | grep -q 'ok installed' || die "base NVIDIA module was altered"

# Removal test (matches hub cleanup): remove AMD vendor packages while keeping Debian shared deps.
# shellcheck disable=SC2046
offline_install /nonexistent /dev/null $(remove_names "$VER")
[ -z "$(installed_core)" ] || die "rocm-core still installed after removal"
! ls /etc/OpenCL/vendors/ 2>/dev/null | grep -qi amd || die "AMD OpenCL ICD file remained after removal"
[ ! -e /opt/rocm/bin/rocminfo ] || die "rocminfo remained after removal"
echo "== ROCm $VER: removal succeeded"
