# Stock Bazzite Deck NVIDIA with the NVIDIA open kernel modules rebuilt to
# include one fix (patches/fix-1540-intermap-devmemorytable.patch).
#
# CI passes BASE_IMAGE pinned by digest, so both stages below use exactly the
# same Bazzite build.
ARG BASE_IMAGE="ghcr.io/ublue-os/bazzite-deck-nvidia:stable"

# Build scripts and the patch, available to RUN steps without being copied
# into the image.
FROM scratch AS ctx
COPY build_files /
COPY system_files /system_files
COPY patches /patches

### BUILDER: compile the modules. Nothing from this stage ships except /out.
FROM ${BASE_IMAGE} AS builder
RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache/libdnf5 \
    --mount=type=tmpfs,dst=/tmp \
    /ctx/build-modules.sh

### FINAL: stock image, stock modules swapped for the rebuilt ones,
### depmod and initramfs refreshed.
FROM ${BASE_IMAGE}
RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=bind,from=builder,source=/out,target=/run/nvidia-build \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    --mount=type=tmpfs,dst=/var/tmp \
    /ctx/build.sh

### LINTING
RUN bootc container lint
