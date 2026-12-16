#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mapfile -t SUPPORTED_VERSIONS < <(grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' "${SCRIPT_DIR}/VERSION")
DEFAULT_VERSION="${SUPPORTED_VERSIONS[0]:-}"
VERSION="${CMPUNLOCKER_DRIVER_VERSION:-${DEFAULT_VERSION}}"
PATCH_DIR="${SCRIPT_DIR}/patches"
BUILD_ROOT="${CMPUNLOCKER_BUILD_DIR:-${SCRIPT_DIR}/.build}"
SRC_NAME="open-gpu-kernel-modules-${VERSION}"
SRC_DIR="${BUILD_ROOT}/${SRC_NAME}"
TARBALL="${BUILD_ROOT}/${SRC_NAME}.tar.gz"
TARBALL_URL="https://github.com/NVIDIA/open-gpu-kernel-modules/archive/refs/tags/${VERSION}.tar.gz"
KVER="${CMPUNLOCKER_KVER:-$(uname -r)}"
KRUNNING="$(uname -r)"
BUILD_ONLY="${CMPUNLOCKER_BUILD_ONLY:-0}"
KOUT="/lib/modules/${KVER}/build"
if [[ -d "/lib/modules/${KVER}/source" ]]; then
    KSRC="/lib/modules/${KVER}/source"
else
    KSRC="${KOUT}"
fi
INSTALL_MOD_DIR="/lib/modules/${KVER}/updates/cmpunlocker"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
else
    RED=""; GREEN=""; YELLOW=""; CYAN=""; NC=""
fi

info() { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()   { echo -e "${GREEN}[ OK ]${NC}  $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()  { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

version_supported() {
    local v="$1"
    local s
    for s in "${SUPPORTED_VERSIONS[@]}"; do
        [[ "${v}" == "${s}" ]] && return 0
    done
    return 1
}

if [[ "${BUILD_ONLY}" == "0" ]]; then
    [[ "${EUID}" -eq 0 ]] || die "Run as root: sudo ${SCRIPT_DIR}/build.sh"
fi
[[ -n "${VERSION}" ]] || die "No driver version set (driver/VERSION empty and CMPUNLOCKER_DRIVER_VERSION unset)"
version_supported "${VERSION}" || die "Unsupported driver version '${VERSION}' (supported: ${SUPPORTED_VERSIONS[*]})"
[[ -d "${PATCH_DIR}" ]] || die "Missing patches directory: ${PATCH_DIR}"
[[ -d "${KOUT}" ]] || die "Kernel headers not found at ${KOUT}. Install linux-headers-${KVER} (or kernel-devel)."
[[ -d "${KSRC}" ]] || die "Kernel sources not found at ${KSRC}. Install linux-headers-${KVER} (or kernel-devel)."
command -v python3 &>/dev/null || die "python3 is required to apply the card memory profile"
python3 -c "import yaml" 2>/dev/null || die "python3 PyYAML is required to read common/constants.yaml (apt install python3-yaml)"
command -v sha256sum &>/dev/null || die "sha256sum is required"
info "Building against open-gpu-kernel-modules ${VERSION}"

PATCH_ORDER=(
    sec2-postbl-plm-ss-cfg.patch
    booter-verify.patch
    late-pma.patch
    bar0-pramin-clamp.patch
    ce-scrub-workarounds.patch
    persistent-sw-state.patch
    pcie-gen2.patch
    pcie-gen2-probe-retrain.patch
    name-string.patch
    bar1-resize-unlock.patch
    cmp-sku-mask.patch
)
ECC_PATCHES=(
    ecc-enable.patch
    ecc-fbpa-static.patch
    ecc-reporting.patch
)
MCLK_PATCHES=(
    mclk-clock-tuning-pre-gsp.patch
    mclk-clock-tuning-post-gsp.patch
)
P2P_PATCHES=(
    p2p-caps-override.patch
    p2p-bar1.patch
    p2p-skip-mailbox-preinit.patch
    p2p-readcap-override.patch
)
MCLK_NDIV="${CMPUNLOCKER_MCLK_NDIV:-}"
ENABLE_P2P="${CMPUNLOCKER_ENABLE_P2P:-}"
ENABLE_ECC="${CMPUNLOCKER_ENABLE_ECC:-}"
if [[ -n "${ENABLE_ECC}" ]]; then
    PATCH_ORDER+=("${ECC_PATCHES[@]}")
fi
if [[ -n "${MCLK_NDIV}" ]]; then
    if ! [[ "${MCLK_NDIV}" =~ ^[0-9]+$ ]] || (( MCLK_NDIV < 30 || MCLK_NDIV > 80 )); then
        die "CMPUNLOCKER_MCLK_NDIV must be an integer from 30 through 80"
    fi
    PATCH_ORDER+=("${MCLK_PATCHES[@]}")
fi
if [[ -n "${ENABLE_P2P}" ]]; then
    PATCH_ORDER+=("${P2P_PATCHES[@]}")
fi
PATCH_FILES=()
for name in "${PATCH_ORDER[@]}"; do
    p="${PATCH_DIR}/${name}"
    [[ -f "${p}" ]] || die "Missing patch: ${p}"
    PATCH_FILES+=("${p}")
done
PATCH_HASH="$(cat "${PATCH_FILES[@]}" | sha256sum | cut -d' ' -f1)"

PROFILE="${CMPUNLOCKER_CARD_PROFILE:-8gb}"
case "${PROFILE}" in
    8GB) PROFILE="8gb" ;;
    10GB) PROFILE="10gb" ;;
    MIXED) PROFILE="mixed" ;;
esac

CONSTANTS="${SCRIPT_DIR}/../common/constants.yaml"
[[ -r "${CONSTANTS}" ]] || die "Missing ${CONSTANTS}"
CONSTANTS_ENV="$(python3 "${SCRIPT_DIR}/../tools/read-constants.py" "${CONSTANTS}" "${PATCH_DIR}" "${SCRIPT_DIR}/build.sh" "${PROFILE}")" || die "common/constants.yaml rejected (see error above)"
eval "${CONSTANTS_ENV}"

# mclk/p2p/ecc stay in the stamp: they are opt-in via env and must invalidate the cached tree.
BUILD_STAMP="${VERSION}:${KVER}:${PROFILE}:mclk=${MCLK_NDIV:-stock}:p2p=${ENABLE_P2P:-off}:ecc=${ENABLE_ECC:-off}:${PATCH_HASH}:$(sha256sum "${SCRIPT_DIR}/build.sh" | cut -d' ' -f1)"

mkdir -p "${BUILD_ROOT}"

if [[ ! -f "${TARBALL}" ]]; then
    info "Downloading open-gpu-kernel-modules ${VERSION}..."
    curl -L --fail -o "${TARBALL}.partial" "${TARBALL_URL}"
    mv "${TARBALL}.partial" "${TARBALL}"
    ok "Downloaded ${TARBALL}"
else
    ok "Using cached tarball ${TARBALL}"
fi

STAMP_FILE="${SRC_DIR}/.cmpunlocker-stamp"
if [[ -d "${SRC_DIR}" ]] && [[ "$(cat "${STAMP_FILE}" 2>/dev/null || true)" == "${BUILD_STAMP}" ]]; then
    SKIP_PREP=1
    ok "Source tree already extracted and patched for this exact build; reusing it"
else
    SKIP_PREP=0
    info "Extracting sources..."
    rm -rf "${SRC_DIR}"
    tar -xzf "${TARBALL}" -C "${BUILD_ROOT}"
    if [[ ! -d "${SRC_DIR}" ]]; then
        extracted="$(find "${BUILD_ROOT}" -maxdepth 1 -type d -name "${SRC_NAME}*" | head -1)"
        [[ -n "${extracted}" ]] || die "Extracted source tree not found"
        mv "${extracted}" "${SRC_DIR}"
    fi
    ok "Sources ready: ${SRC_DIR}"

    info "Applying unlock patches..."
    cd "${SRC_DIR}"
    for i in "${!PATCH_ORDER[@]}"; do
        info "  ${PATCH_ORDER[$i]}"
        patch -p1 < "${PATCH_FILES[$i]}"
    done
    ok "All patches applied"

    if [[ -n "${MCLK_NDIV}" ]]; then
        TU102_C="${SRC_DIR}/src/nvidia/src/kernel/gpu/gsp/arch/turing/kernel_gsp_tu102.c"
        MCLK_GSP_C="${SRC_DIR}/src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c"
        python3 - "${MCLK_NDIV}" "${TU102_C}" "${MCLK_GSP_C}" <<'PY'
import pathlib, re, sys
ndiv = sys.argv[1]
for filename in sys.argv[2:]:
    path = pathlib.Path(filename)
    text = path.read_text()
    changed, count = re.subn(
        r"static const NvU32 newNdiv = XX;",
        f"static const NvU32 newNdiv = {ndiv};",
        text,
    )
    if count != 1:
        raise SystemExit(f"NDIV placeholder count in {path.name}: expected 1, got {count}")
    path.write_text(changed)
PY
        ok "HBM2e clock target: NDIV=${MCLK_NDIV} ($((MCLK_NDIV * 27)) MHz)"
    else
        info "HBM2e clock tuning disabled; VBIOS clock is preserved"
    fi
    if [[ -n "${ENABLE_P2P}" ]]; then
        ok "BAR1 P2P patches enabled"
    else
        info "P2P override disabled; firmware-reported peer capabilities are preserved"
    fi
    if [[ -n "${ENABLE_ECC}" ]]; then
        ok "ECC patches enabled (DRAM + SRAM)"
    else
        info "ECC disabled; the cards run without DRAM/SRAM ECC"
    fi

    GSP_C="${SRC_DIR}/src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c"
    [[ -f "${GSP_C}" ]] || die "Missing ${GSP_C} after patching"

    info "Applying memory profile ${PROFILE} (${UNLOCK_LABEL} geometry)..."
    if [[ "${SKIP_GEOMETRY_REWRITE}" -eq 1 ]]; then
        info "mixed profile: runtime device-id geometry (no build-time CFG1/LMR rewrite)"
    else
        python3 - "${GSP_C}" "${CFG1}" "${LMR}" "${FB_BYTES}" "${UNLOCK_LABEL}" <<'PY'
import pathlib, re, sys
path, cfg1, lmr, fb, label = sys.argv[1:6]
text = pathlib.Path(path).read_text()
if (
    "SEC2_POSTBL_TIMING_CMP_170HX_8GB_PCI_DEVICE_ID" in text
    and "SEC2_POSTBL_TIMING_CMP_170HX_10GB_PCI_DEVICE_ID" in text
    and "0x02779000U" in text
    and "0x02669000U" in text
    and "0x0000001000000000ULL" in text
    and "0x0000000A00000000ULL" in text
):
    print(f"runtime device-id geometry (profile metadata={label})")
    raise SystemExit(0)

text2, n1 = re.subn(
    r"(NvU32 cfg1Value = )0x[0-9A-Fa-f]+(U;)",
    rf"\g<1>{cfg1}\g<2>",
    text,
    count=1,
)
text2, n2 = re.subn(
    r"(NvU32 lmrValue\s*=\s*)0x[0-9A-Fa-f]+(U;)",
    rf"\g<1>{lmr}\g<2>",
    text2,
    count=1,
)
text2, n3 = re.subn(
    r"(NvU64 targetFbBytes = )0x[0-9A-Fa-f]+ULL;\s*/\*[^*]*\*/",
    rf"\g<1>{fb}ULL;  /* {label} */",
    text2,
    count=1,
)
if n1 != 1 or n2 != 1 or n3 != 1:
    raise SystemExit(
        f"geometry rewrite failed (cfg1={n1} lmr={n2} fb={n3}); check kernel_gsp.c markers"
    )
pathlib.Path(path).write_text(text2)
print(f"cfg1={cfg1} lmr={lmr} fb={fb} ({label})")
PY
    fi
    ok "Memory profile ${PROFILE}: unlock_geometry=${UNLOCK_LABEL}"

    printf '%s\n' "${BUILD_STAMP}" > "${STAMP_FILE}"
fi

cd "${SRC_DIR}"
if [[ "${BUILD_ONLY}" == "0" ]]; then
    mkdir -p "${INSTALL_MOD_DIR}"
    printf '%s\n' "${VERSION}" > "${INSTALL_MOD_DIR}/driver_version"
    printf '%s\n' "${PROFILE}" > "${INSTALL_MOD_DIR}/card_profile"
    printf '%s\n' "${UNLOCK_LABEL}" > "${INSTALL_MOD_DIR}/unlock_geometry"
    printf '%s\n' "${MCLK_NDIV:-stock}" > "${INSTALL_MOD_DIR}/mclk_ndiv"
    printf '%s\n' "${ENABLE_P2P:+enabled}" > "${INSTALL_MOD_DIR}/p2p"
    printf '%s\n' "${ENABLE_ECC:+enabled}" > "${INSTALL_MOD_DIR}/ecc"
    if [[ -n "${CMPUNLOCKER_GPU_INVENTORY:-}" ]]; then
        printf '%s\n' "${CMPUNLOCKER_GPU_INVENTORY}" > "${INSTALL_MOD_DIR}/gpu_inventory"
        ok "Wrote gpu_inventory ($(echo "${CMPUNLOCKER_GPU_INVENTORY}" | grep -c . || true) GPU(s))"
    else
        : > "${INSTALL_MOD_DIR}/gpu_inventory"
    fi
fi

info "Building modules for kernel ${KVER}..."
find . -name "*.sh" -exec chmod +x {} + 2>/dev/null || true
if [[ "${SKIP_PREP}" -eq 0 ]]; then
    rm -rf src/nvidia/_out src/nvidia-modeset/_out kernel-open/conftest 2>/dev/null || true
else
    info "Reusing prior build output — incremental rebuild"
fi

JOBS="$(nproc)"
CC_CMD="gcc"
if command -v ccache &>/dev/null; then
    CC_CMD="ccache gcc"
    info "ccache detected — compiler output will be cached for faster rebuilds"
fi
make -j"${JOBS}" modules SYSSRC="${KSRC}" SYSOUT="${KOUT}" CC="${CC_CMD}"
ok "Modules built"
if [[ "${BUILD_ONLY}" == "1" ]]; then
    ok "Build-only requested (CMPUNLOCKER_BUILD_ONLY=1) — skipping install, depmod, initramfs"
    exit 0
fi
if command -v ccache &>/dev/null; then
    ccache -s 2>/dev/null | sed 's/^/  /' || true
fi
info "Installing modules to ${INSTALL_MOD_DIR}..."
mkdir -p "${INSTALL_MOD_DIR}"

mapfile -t KO_FILES < <(find "${SRC_DIR}" -type f \( \
    -name 'nvidia.ko' -o -name 'nvidia-modeset.ko' -o -name 'nvidia-uvm.ko' \
    -o -name 'nvidia-drm.ko' -o -name 'nvidia-peermem.ko' \) \
    ! -path '*/conftest/*' | sort -u)
[[ ${#KO_FILES[@]} -gt 0 ]] || die "No built nvidia*.ko found"

for ko in "${KO_FILES[@]}"; do
    base="$(basename "${ko}")"
    install -m 0644 "${ko}" "${INSTALL_MOD_DIR}/${base}"
    ok "Installed ${base}"
done

depmod -a "${KVER}"
sync
ok "depmod complete"
rebuild_initramfs() {
    if command -v update-initramfs &>/dev/null; then
        info "Rebuilding initramfs (update-initramfs)..."
        update-initramfs -u -k "${KVER}"
        ok "initramfs rebuilt"
        return 0
    fi
    if command -v dracut &>/dev/null; then
        info "Rebuilding initramfs (dracut)..."
        dracut --force --kver "${KVER}"
        ok "initramfs rebuilt"
        return 0
    fi
    if command -v mkinitcpio &>/dev/null; then
        info "Rebuilding initramfs (mkinitcpio)..."
        mkinitcpio -P
        ok "initramfs rebuilt"
        return 0
    fi
    warn "No initramfs tool found — rebuild manually before rebooting"
    return 1
}

rebuild_initramfs || true

if [[ "${KVER}" != "${KRUNNING}" ]]; then
    echo ""
    ok "Built and installed for kernel ${KVER} (running: ${KRUNNING})"
    info "The patched modules take effect when ${KVER} boots"
    echo ""
    exit 0
fi

resolved="$(modprobe -n -v nvidia 2>/dev/null | awk '/insmod/ {print $2; exit}' || true)"
if [[ -n "${resolved}" ]]; then
    info "modprobe will load: ${resolved}"
    if [[ "${resolved}" != *"/updates/cmpunlocker/"* ]]; then
        warn "Resolved nvidia.ko is not under updates/cmpunlocker/"
    fi
fi
info "Attempting to unload NVIDIA modules..."
systemctl stop nvidia-persistenced 2>/dev/null || true
systemctl stop nvidia-fabricmanager 2>/dev/null || true
reload_ok=0
if grep -q '^nvidia' /proc/modules; then
    for mod in nvidia_drm nvidia_uvm nvidia_modeset nvidia; do
        modprobe -r "${mod}" 2>/dev/null || true
    done
    sleep 1
fi

if ! grep -q '^nvidia ' /proc/modules; then
    if modprobe nvidia && modprobe nvidia-modeset; then
        modprobe nvidia-uvm 2>/dev/null || true
        modprobe nvidia-drm 2>/dev/null || true
        reload_ok=1
        ok "Patched NVIDIA modules loaded"
        running_src="$(cat /sys/module/nvidia/srcversion 2>/dev/null || true)"
        patched_src="$(modinfo -F srcversion "${INSTALL_MOD_DIR}/nvidia.ko" 2>/dev/null || true)"
        if [[ -n "${running_src}" && -n "${patched_src}" && "${running_src}" != "${patched_src}" ]]; then
            warn "Loaded nvidia srcversion (${running_src}) != patched (${patched_src})"
            reload_ok=0
        fi
    else
        warn "modprobe failed"
    fi
else
    warn "Could not unload nvidia modules"
fi
echo ""
if [[ "${reload_ok}" -eq 1 ]]; then
    ok "Build and install finished. Verify with: nvidia-smi"
    info "If memory shows stock size, do cold reboot."
else
    warn "Modules installed but running driver is still stock."
    info "Perform cold reboot: shutdown -h now"
fi
echo ""
