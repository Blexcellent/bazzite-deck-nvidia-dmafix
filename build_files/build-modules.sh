#!/usr/bin/bash
#
# Builder stage. Rebuilds the NVIDIA open kernel modules the base image ships:
#   - for exactly its kernel (headers checked against the shipped kernel),
#   - at exactly its kmod-nvidia / nvidia-driver version,
#   - from NVIDIA's official open-gpu-kernel-modules release tag,
#   - plus the same downstream patches stock Bazzite builds with (fetched from
#     their original sources, matched to the shipped kmod-nvidia), so the
#     result is stock except for the one fix,
#   - plus patches/fix-1540-intermap-devmemorytable.patch.
#
# Output (nothing else from this stage reaches the image):
#   /out/rootfs/usr/lib/modules/<kver>/extra/nvidia/*.ko.xz
#   /out/build-info.env
#
set -euo pipefail

CTX=/ctx
OUT=/out
WORK=/var/tmp/nvidia-build
FIX_FILE=fix-1540-intermap-devmemorytable.patch
FIX_PATH="${CTX}/patches/${FIX_FILE}"

log() { echo "==> $*"; }
die() { echo "::error title=Patched NVIDIA build failed::$*" >&2; exit 1; }
group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

rm -rf "${WORK}" "${OUT}"
mkdir -p "${WORK}" "${OUT}/rootfs"

# ---------------------------------------------------------------------------
group "Inspect base image"
mapfile -t KDIRS < <(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n')
((${#KDIRS[@]} == 1)) || die "expected one kernel in /usr/lib/modules, found: ${KDIRS[*]:-none}"
KVER="${KDIRS[0]}"
MODDIR="/usr/lib/modules/${KVER}"
KPKG="$(rpm -qf "${MODDIR}/vmlinuz")" || die "no package owns ${MODDIR}/vmlinuz"
KREL="$(rpm -q --qf '%{RELEASE}' "${KPKG}")"
case "${KREL}" in
    ogc*) KFLAVOR=ogc ;;
    *) KFLAVOR=main ;;
esac
log "Kernel ${KVER} (${KPKG}), ublue patch flavor: ${KFLAVOR}"

rpm -q kmod-nvidia nvidia-driver
DRV="$(rpm -q --qf '%{VERSION}' kmod-nvidia)"
KMOD_REL="$(rpm -q --qf '%{RELEASE}' kmod-nvidia)"
NEG_REL="${KMOD_REL%%.*}"                       # "2" from "2.fc45"
KMOD_BUILDTIME="$(rpm -q --qf '%{BUILDTIME}' kmod-nvidia)"
USER_VER="$(rpm -q --qf '%{VERSION}' nvidia-driver)"
MOD_VER="$(modinfo -k "${KVER}" -F version nvidia)"
[[ "${USER_VER}" == "${DRV}" ]] || die "nvidia-driver (userspace) is ${USER_VER} but kmod-nvidia is ${DRV}"
[[ "${MOD_VER}" == "${DRV}" ]] || die "shipped nvidia.ko says ${MOD_VER} but kmod-nvidia is ${DRV}"
[[ "$(modinfo -k "${KVER}" -F license nvidia)" == "Dual MIT/GPL" ]] || die "the shipped nvidia module is not the open one"
log "Driver ${DRV}: kmod-nvidia ${DRV}-${KMOD_REL} (built $(date -u -d "@${KMOD_BUILDTIME}" +%FT%TZ)), userspace ${USER_VER}"

mapfile -t STOCK_KOS < <(rpm -ql kmod-nvidia | sed 's#^/lib/modules/#/usr/lib/modules/#' |
    grep -E "^${MODDIR}/.+\.ko\.xz$" | sort)
((${#STOCK_KOS[@]} > 0)) || die "kmod-nvidia ships no .ko.xz modules for ${KVER}"
printf '    %s\n' "${STOCK_KOS[@]}"
endgroup

# ---------------------------------------------------------------------------
group "Build tools (builder stage only)"
dnf5 -y install --setopt=install_weak_deps=False \
    gcc gcc-c++ make binutils elfutils-libelf-devel patch git-core xz curl
KSRC="/usr/src/kernels/${KVER}"
if [[ ! -f "${KSRC}/Makefile" ]]; then
    log "kernel-devel is not in the base image; installing kernel-devel-${KVER}"
    dnf5 -y install --setopt=install_weak_deps=False "kernel-devel-${KVER}" ||
        die "kernel-devel-${KVER} is not available"
fi
# Headers must be the shipped kernel's: same config, same exported-symbol CRCs.
cmp -s "${MODDIR}/config" "${KSRC}/.config" || die "kernel-devel .config differs from the shipped kernel"
SYMVERS="$(compgen -G "${MODDIR}/symvers*" | head -1)" || die "${MODDIR}/symvers* is missing"
case "${SYMVERS}" in
    *.gz) zcat "${SYMVERS}" ;; *.xz) xz -dc "${SYMVERS}" ;; *.zst) zstd -qdc "${SYMVERS}" ;; *) cat "${SYMVERS}" ;;
esac > "${WORK}/symvers.shipped"
cmp -s "${WORK}/symvers.shipped" "${KSRC}/Module.symvers" ||
    die "kernel-devel Module.symvers differs from the shipped kernel's ${SYMVERS##*/}"
log "Headers: $(rpm -qf "${KSRC}") matches the shipped kernel"
log "Kernel built with: $(grep -oP '^CONFIG_CC_VERSION_TEXT="\K[^"]+' "${KSRC}/.config")"
log "Compiler here:     $(gcc --version | head -1)"
endgroup

# ---------------------------------------------------------------------------
group "NVIDIA source ${DRV}"
SRC="${WORK}/open-gpu-kernel-modules"
git clone -q --depth 1 --branch "${DRV}" https://github.com/NVIDIA/open-gpu-kernel-modules.git "${SRC}" ||
    die "NVIDIA/open-gpu-kernel-modules has no tag ${DRV}"
NV_COMMIT="$(git -C "${SRC}" rev-parse HEAD)"
log "NVIDIA tag ${DRV} = ${NV_COMMIT}"
endgroup

# ---------------------------------------------------------------------------
# Stock Bazzite's kmod-nvidia comes from ublue-os/akmods: it unpacks
# negativo17's nvidia-kmod SRPM, applies ublue's patches for the kernel
# flavor (patch -p1 -F0, sorted), then rpmbuild's %autosetup -p1 applies the
# spec's Patch0..N. Reproduce that, as of when this kmod-nvidia was built.
group "Stock patches: ublue-os/akmods (${KFLAVOR})"
git clone -q --filter=blob:none https://github.com/ublue-os/akmods.git "${WORK}/akmods"
UBLUE_COMMIT="$(git -C "${WORK}/akmods" rev-list -1 --before="$(date -u -d "@${KMOD_BUILDTIME}" +%FT%TZ)" HEAD)"
git -C "${WORK}/akmods" checkout -q "${UBLUE_COMMIT}"
log "ublue-os/akmods at ${UBLUE_COMMIT} (last commit before kmod-nvidia was built)"
mapfile -t UBLUE_PATCHES < <(find "${WORK}/akmods/build_files/nvidia/patches/${KFLAVOR}" \
    -maxdepth 1 -name '*.patch' 2>/dev/null | sort)
for p in "${UBLUE_PATCHES[@]}"; do
    log "apply ublue ${p##*/}"
    patch -d "${SRC}" -p1 -F0 < "${p}" || die "ublue patch ${p##*/} does not apply to ${DRV}"
done
((${#UBLUE_PATCHES[@]})) || log "no ublue patches for ${KFLAVOR}"
endgroup

group "Stock patches: negativo17/nvidia-kmod ${DRV}-${NEG_REL}"
git clone -q --filter=blob:none https://github.com/negativo17/nvidia-kmod.git "${WORK}/neg"
NEG_COMMIT=""
for c in $(git -C "${WORK}/neg" rev-list HEAD -- nvidia-kmod.spec); do
    spec="$(git -C "${WORK}/neg" show "${c}:nvidia-kmod.spec")"
    v="$(awk '/^Version:/{print $2; exit}' <<< "${spec}")"
    r="$(awk '/^Release:/{print $2; exit}' <<< "${spec}")"
    if [[ "${v}" == "${DRV}" && "${r%%%*}" == "${NEG_REL}" ]]; then
        NEG_COMMIT="${c}"   # newest commit with this Version-Release
        break
    fi
done
[[ -n "${NEG_COMMIT}" ]] || die "no negativo17/nvidia-kmod commit has Version ${DRV} Release ${NEG_REL}"
SPEC="$(git -C "${WORK}/neg" show "${NEG_COMMIT}:nvidia-kmod.spec")"
log "negativo17/nvidia-kmod at ${NEG_COMMIT}"
grep -E '^Source0:' <<< "${SPEC}" | grep -q 'github.com/NVIDIA/open-gpu-kernel-modules/archive/' ||
    die "negativo17's Source0 is no longer NVIDIA's release archive; check the spec"
grep -q '^%autosetup -p1' <<< "${SPEC}" || die "negativo17's spec no longer uses '%autosetup -p1'; check how it patches"
mapfile -t NEG_PATCHES < <(grep -E '^Patch[0-9]+:' <<< "${SPEC}" | sed -E 's/^Patch([0-9]+):[[:space:]]+/\1 /' | sort -n)
mkdir -p "${WORK}/negpatches"
for entry in "${NEG_PATCHES[@]}"; do
    n="${entry%% *}"; ref="${entry#* }"
    case "${ref}" in
        http*) curl -fsSL --retry 3 -o "${WORK}/negpatches/${n}.patch" "${ref}" || die "cannot download Patch${n}: ${ref}" ;;
        *) git -C "${WORK}/neg" show "${NEG_COMMIT}:${ref}" > "${WORK}/negpatches/${n}.patch" || die "Patch${n} ${ref} missing" ;;
    esac
    log "apply negativo17 Patch${n}: ${ref} (sha256 $(sha256sum < "${WORK}/negpatches/${n}.patch" | cut -c1-16)...)"
    patch -d "${SRC}" -p1 --fuzz=0 --no-backup-if-mismatch -f < "${WORK}/negpatches/${n}.patch" ||
        die "negativo17 Patch${n} does not apply to ${DRV}"
done
endgroup

# ---------------------------------------------------------------------------
group "The fix: ${FIX_FILE}"
if patch -d "${SRC}" -p1 --fuzz=0 --dry-run -s < "${FIX_PATH}" > "${WORK}/fix-dryrun.log" 2>&1; then
    patch -d "${SRC}" -p1 --fuzz=0 --no-backup-if-mismatch < "${FIX_PATH}"
    grep -q 'pVirtualMemory->pDmaMappingList == NULL)$' "${SRC}/src/nvidia/src/kernel/rmapi/mapping_list.c" ||
        die "fix reported applied but mapping_list.c does not contain it"
    log "FIX APPLIED"
elif patch -d "${SRC}" -p1 --fuzz=0 --dry-run -R -s < "${FIX_PATH}" > /dev/null 2>&1; then
    die "THE FIX IS ALREADY IN NVIDIA ${DRV}: NVIDIA has merged it. This image is no longer needed; go back to stock Bazzite (brh rebase stable)."
else
    cat "${WORK}/fix-dryrun.log" >&2
    sed -n '/intermapRegisterDmaMapping(/,/^}/p' "${SRC}/src/nvidia/src/kernel/rmapi/mapping_list.c" | tail -30 >&2
    die "THE FIX NO LONGER APPLIES to NVIDIA ${DRV}: NVIDIA changed mapping_list.c (intermapRegisterDmaMapping) and may have fixed #1540 differently. Check the driver's release notes and NVIDIA/open-gpu-kernel-modules#1540 before updating the patch."
fi
endgroup

# ---------------------------------------------------------------------------
group "Compile for ${KVER}"
make -C "${SRC}" -j"$(nproc)" modules SYSSRC="${KSRC}" SYSOUT="${KSRC}" KERNEL_UNAME="${KVER}" \
    > "${WORK}/make.log" 2>&1 || {
        grep -nE -B2 -A6 '(error|Error [0-9]+|\*\*\*)' "${WORK}/make.log" | head -150
        tail -40 "${WORK}/make.log"
        die "module build failed"
    }
grep -E 'WARNING: modpost|undefined!' "${WORK}/make.log" && die "modpost reported problems"
tail -5 "${WORK}/make.log"
endgroup

# ---------------------------------------------------------------------------
group "Package and check"
STOCK_VERMAGIC="$(modinfo -F vermagic "${STOCK_KOS[0]}")"
MODULES=()
for stock in "${STOCK_KOS[@]}"; do
    base="${stock##*/}"; name="${base%.ko.xz}"
    built="${SRC}/kernel-open/${name}.ko"
    [[ -f "${built}" ]] || die "no rebuilt ${name}.ko"
    dest="${OUT}/rootfs${stock}"
    mkdir -p "${dest%/*}"
    # As rpmbuild (strip -g) and ublue-os/akmods (xz -C crc32) do.
    strip --strip-debug -o "${WORK}/${name}.ko" "${built}"
    xz --check=crc32 -T1 -c "${WORK}/${name}.ko" > "${dest}"

    version="$(modinfo -F version "${dest}")"
    vermagic="$(modinfo -F vermagic "${dest}")"
    srcv="$(modinfo -F srcversion "${dest}")"
    stock_srcv="$(modinfo -F srcversion "${stock}")"
    [[ "${version}" == "${DRV}" ]] || die "${name}: version ${version}, expected ${DRV}"
    [[ "${vermagic}" == "${STOCK_VERMAGIC}" ]] || die "${name}: vermagic '${vermagic}', stock '${STOCK_VERMAGIC}'"
    # srcversion hashes the module's kernel-interface C sources (kernel-open/).
    # Equal to stock = this tree reproduces exactly what Bazzite compiled
    # there. (The fix is in src/nvidia, the prebuilt core, so it does not
    # change srcversion.)
    [[ "${srcv}" == "${stock_srcv}" ]] ||
        die "${name}: srcversion ${srcv} differs from stock ${stock_srcv}: the source is not what stock Bazzite built (patch set mismatch)"
    log "${name}: version ${version}, vermagic ${vermagic}, srcversion ${srcv} = stock, $(stat -c %s "${stock}") -> $(stat -c %s "${dest}") bytes"
    MODULES+=("${stock}")
done

cat > "${OUT}/build-info.env" << EOF
KERNEL=${KVER}
KERNEL_PACKAGE=${KPKG}
NVIDIA_VERSION=${DRV}
STOCK_KMOD=kmod-nvidia-${DRV}-${KMOD_REL}
NVIDIA_TAG_COMMIT=${NV_COMMIT}
UBLUE_AKMODS_COMMIT=${UBLUE_COMMIT}
UBLUE_PATCHES="$(for p in "${UBLUE_PATCHES[@]}"; do printf '%s ' "${p##*/}"; done)"
NEGATIVO17_COMMIT=${NEG_COMMIT}
NEGATIVO17_PATCHES=${#NEG_PATCHES[@]}
FIX=${FIX_FILE}
FIX_SHA256=$(sha256sum < "${FIX_PATH}" | cut -d' ' -f1)
FIX_STATUS=applied
SIGNED=no
MODULES="${MODULES[*]}"
EOF
cat "${OUT}/build-info.env"
endgroup
rm -rf "${WORK}"
