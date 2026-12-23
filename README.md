# bazzite-deck-nvidia-dmafix

`ghcr.io/ublue-os/bazzite-deck-nvidia:stable` with **one** change: the NVIDIA
open kernel modules are rebuilt with
[`patches/fix-1540-intermap-devmemorytable.patch`](patches/fix-1540-intermap-devmemorytable.patch),
a fix for [NVIDIA/open-gpu-kernel-modules#1540](https://github.com/NVIDIA/open-gpu-kernel-modules/issues/1540)
(`intermapRegisterDmaMapping: Failed to insert new mapping node`, then a
corrupted `DevMemoryTable` and a driver freeze).

Image: `ghcr.io/blexcellent/bazzite-deck-nvidia-dmafix:stable`
(also tagged `stable-<bazzite version>` and by date). Rebuilt every Tuesday from
the current Bazzite `:stable`, on every push to `main`, and on demand
(Actions → Build patched image → Run workflow).

## What is different from stock

| Path | Change |
|---|---|
| `/usr/lib/modules/<kver>/extra/nvidia/nvidia{,-drm,-modeset,-uvm,-peermem}.ko.xz` | rebuilt with the fix |
| `/usr/lib/modules/<kver>/modules.*` | refreshed by `depmod` |
| `/usr/lib/modules/<kver>/initramfs.img` | regenerated with Bazzite's own dracut flags (Bazzite puts the NVIDIA modules in it) |
| `/usr/share/bazzite-nvidia-dmafix/` | new: `build-info.env` (what was built) and the patch |

Userspace driver, firmware, kernel and every package are the stock ones.

## How the modules are built (`build_files/build-modules.sh`)

Both Containerfile stages start from the same Bazzite build, pinned by digest.

1. Reads the kernel, `kmod-nvidia` and `nvidia-driver` versions from the base
   image and fails unless they agree. Nothing is hard-coded.
2. Uses the image's own `kernel-devel` and proves it is the shipped kernel's
   (same `.config`, same `Module.symvers`).
3. Clones NVIDIA's official `open-gpu-kernel-modules` at the tag equal to the
   shipped driver version.
4. Applies the same downstream patches stock Bazzite builds with, from their
   original sources, matched to the shipped `kmod-nvidia`:
   - `ublue-os/akmods` `build_files/nvidia/patches/<kernel flavor>/`, at the last
     commit before that `kmod-nvidia` was built;
   - the `Patch0..N` of `negativo17/nvidia-kmod.spec` at the commit with the same
     Version-Release.
5. Applies the fix. **The build fails** if the fix no longer applies (NVIDIA
   changed the code) or is already present (NVIDIA merged it). A failed run
   opens an issue in this repository.
6. Builds, strips and xz-compresses like the stock package, then checks every
   module: version = shipped driver, vermagic = shipped kernel, and `srcversion`
   (hash of the kernel-interface sources) **equal to the stock module's**, which
   proves the source matches what Bazzite compiled.

Modules are **not signed**: Secure Boot is off on the target PC. With Secure
Boot on, the kernel would refuse them.

## Use

```bash
sudo rpm-ostree rebase ostree-unverified-registry:ghcr.io/blexcellent/bazzite-deck-nvidia-dmafix:stable
systemctl reboot
```

Check:

```bash
cat /usr/share/bazzite-nvidia-dmafix/build-info.env   # FIX_STATUS=applied
modinfo nvidia | grep -E '^(version|signer|vermagic)'  # no signer line = rebuilt module
```

Back to stock: `brh rebase stable` (or pick the previous boot entry).
