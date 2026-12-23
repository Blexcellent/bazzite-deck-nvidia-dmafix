#!/usr/bin/bash
#
# Final stage: stock Bazzite Deck NVIDIA with its NVIDIA kernel modules
# replaced by the ones build-modules.sh rebuilt. Nothing else changes.
#
set -euo pipefail

BUILD=/run/nvidia-build
INFO_DIR=/usr/share/bazzite-nvidia-dmafix

log() { echo "==> $*"; }
die() { echo "::error title=Patched NVIDIA image failed::$*" >&2; exit 1; }

# system_files/ of the repo (empty apart from .gitkeep).
(cd /ctx/system_files && find . -type f ! -name .gitkeep -exec cp -av --parents {} / \;)

[[ -f "${BUILD}/build-info.env" ]] || die "builder output is missing"
# shellcheck source=/dev/null
source "${BUILD}/build-info.env"
MODDIR="/usr/lib/modules/${KERNEL}"
[[ -d "${MODDIR}" ]] || die "kernel ${KERNEL} is not in this image"
[[ "$(rpm -q --qf '%{VERSION}' nvidia-driver)" == "${NVIDIA_VERSION}" ]] ||
    die "this image's nvidia-driver is not ${NVIDIA_VERSION}: builder and final stage differ"

echo "::group::Install rebuilt modules"
read -r -a modules <<< "${MODULES}"
for ko in "${modules[@]}"; do
    [[ -f "${ko}" && -f "${BUILD}/rootfs${ko}" ]] || die "missing stock or rebuilt ${ko}"
    install -m "$(stat -c %a "${ko}")" -o root -g root "${BUILD}/rootfs${ko}" "${ko}"
    log "replaced ${ko}"
done
echo "::endgroup::"

echo "::group::depmod"
depmod -a "${KERNEL}"
depmod -n -e -F "${MODDIR}/System.map" "${KERNEL}" 2> /tmp/depmod.log > /dev/null || true
if grep -E 'nvidia.*needs unknown symbol' /tmp/depmod.log; then
    die "rebuilt modules need symbols this kernel does not export"
fi
echo "::endgroup::"

# Bazzite's NVIDIA images force the nvidia modules into the initramfs
# (/usr/lib/dracut/dracut.conf.d/99-nvidia.conf). If the initramfs has them,
# regenerate it, or the unpatched copies would load at boot.
echo "::group::Initramfs"
INITRAMFS="${MODDIR}/initramfs.img"
[[ -f "${INITRAMFS}" ]] || die "${INITRAMFS} is missing"
nv_in_initrd() { lsinitrd "${INITRAMFS}" | grep -oE '[^ ]*/extra/nvidia/nvidia[^/ ]*\.ko(\.xz)?$' | sort; }
mapfile -t BEFORE < <(nv_in_initrd)
if ((${#BEFORE[@]})); then
    log "initramfs contains ${#BEFORE[@]} NVIDIA modules: regenerating it"
    # Same steps and flags as Bazzite's build_files/build-initramfs.sh.
    OS_RELEASE=/usr/lib/os-release
    TMP_OS_RELEASE="$(mktemp --tmpdir os-release-XXXXXXXXXX)"
    cp "${OS_RELEASE}" "${TMP_OS_RELEASE}"
    sed -Ei -e '/^((OSTREE_)?(IMAGE_)?VERSION|PRETTY_NAME|BUILD_ID|BOOTLOADER_NAME|IMAGE_ID)=/d' "${OS_RELEASE}"
    DRACUT_NO_XATTR=1 /usr/bin/dracut --no-hostonly --kver "${KERNEL}" --reproducible -v \
        --add fido2 -f "${INITRAMFS}" > /tmp/dracut.log 2>&1 || { tail -50 /tmp/dracut.log; die "dracut failed"; }
    cp "${TMP_OS_RELEASE}" "${OS_RELEASE}"
    rm "${TMP_OS_RELEASE}"
    chmod 0600 "${INITRAMFS}"
    mapfile -t AFTER < <(nv_in_initrd)
    [[ "${AFTER[*]}" == "${BEFORE[*]}" ]] || die "initramfs NVIDIA modules changed: before '${BEFORE[*]}', after '${AFTER[*]}'"
    # Each must be byte for byte the rebuilt module.
    for path in "${AFTER[@]}"; do
        ko="${MODDIR}/extra/nvidia/${path##*/}"
        cmp -s <(lsinitrd -f "${path}" "${INITRAMFS}") "${ko}" ||
            die "initramfs ${path} is not the rebuilt module"
        log "initramfs ${path} = rebuilt module"
    done
else
    log "initramfs has no NVIDIA modules; left as is"
fi
echo "::endgroup::"

mkdir -p "${INFO_DIR}"
install -m 0644 "${BUILD}/build-info.env" "${INFO_DIR}/build-info.env"
install -m 0644 /ctx/patches/fix-1540-intermap-devmemorytable.patch "${INFO_DIR}/"
cat "${INFO_DIR}/build-info.env"
