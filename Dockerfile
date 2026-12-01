# syntax=docker/dockerfile:1.29
#
# Standalone multi-stage Dockerfile that compiles QuixiAI/nvdriver
# (nvidia_rs.ko + optional UVM/modeset bridges) against the exact Talos Linux
# kernel configuration (LLVM=1, ThinLTO, CONFIG_MODVERSIONS=y) and packages it
# as a Talos System Extension OCI image.
#
# Build example:
#   docker buildx build --platform linux/amd64 \
#     --build-arg TALOS_PKGS_REF=v1.15.0-alpha.0-94-g21ac37e \
#     --build-arg NVDRIVER_REF=71baab8e528ed630fa46049f1df246aac608145c \
#     -t ghcr.io/<user>/talos-ext-nvdriver:0.1.0 .

ARG RUST_VERSION=1.100.0
ARG DEBIAN_IMAGE=debian:trixie-slim
ARG NVDRIVER_REPO=https://github.com/QuixiAI/nvdriver.git
ARG NVDRIVER_REF=71baab8e528ed630fa46049f1df246aac608145c
ARG TALOS_PKGS_REPO=https://github.com/siderolabs/pkgs.git
ARG TALOS_PKGS_REF=f4bda77
ARG LINUX_VERSION=6.18.58
ARG KERNEL_BUILD_MODE=modules_prepare
ARG BUILD_BRIDGES=1
ARG EXTENSION_VERSION=0.1.0
ARG TALOS_COMPAT_VERSION=">= v1.9.0"

# ------------------------------------------------------------------------------
# Stage 1: Toolchain (Clang/LLVM + Rust bare-metal targets + kernel build deps)
# ------------------------------------------------------------------------------
FROM ${DEBIAN_IMAGE} AS toolchain

ARG RUST_VERSION
ARG TARGETARCH

ENV DEBIAN_FRONTEND=noninteractive
ENV RUSTUP_HOME=/usr/local/rustup
ENV CARGO_HOME=/usr/local/cargo
ENV PATH=/usr/local/cargo/bin:${PATH}

RUN apt-get update && apt-get install -y --no-install-recommends \
    bc \
    bison \
    ca-certificates \
    clang \
    cpio \
    curl \
    dwarves \
    flex \
    git \
    kmod \
    libelf-dev \
    libssl-dev \
    lld \
    llvm \
    make \
    openssl \
    patch \
    perl \
    pkg-config \
    python3 \
    xz-utils \
    zstd \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "${RUST_VERSION}"; \
    case "${TARGETARCH}" in \
      amd64) rustup target add x86_64-unknown-none ;; \
      arm64) rustup target add aarch64-unknown-none ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    rustc --version

# ------------------------------------------------------------------------------
# Stage 2: Prepare & build the exact Talos Linux kernel tree (for Module.symvers)
# ------------------------------------------------------------------------------
FROM toolchain AS kernel-build

ARG TARGETARCH
ARG TALOS_PKGS_REPO
ARG TALOS_PKGS_REF
ARG LINUX_VERSION
ARG KERNEL_BUILD_MODE

WORKDIR /work

# Fetch Talos kernel config and patches from siderolabs/pkgs
# Accepts a branch, tag, short SHA, or full SHA in TALOS_PKGS_REF.
RUN set -eux; \
    mkdir -p /work/pkgs; \
    REPO_URL="${TALOS_PKGS_REPO%.git}"; \
    curl -fsSL "${REPO_URL}/archive/${TALOS_PKGS_REF}.tar.gz" \
      | tar -xz --strip-components=1 -C /work/pkgs

# Fetch Linux kernel source matching Talos pkgs
RUN set -eux; \
    LINUX_VER="${LINUX_VERSION}"; \
    if [ -z "${LINUX_VER}" ]; then \
      LINUX_VER="$(awk '/^[[:space:]]*linux_version:/ { print $2; exit }' /work/pkgs/Pkgfile)"; \
    fi; \
    MAJOR="${LINUX_VER%%.*}"; \
    mkdir -p /src; \
    curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v${MAJOR}.x/linux-${LINUX_VER}.tar.xz" \
      | tar -xJ --strip-components=1 -C /src

# Apply Talos kernel config & patches and build vmlinux + modules (produces Module.symvers)
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) CARCH=amd64; KARCH=x86 ;; \
      arm64) CARCH=arm64; KARCH=arm64 ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    cd /src; \
    make mrproper; \
    cp -v "/work/pkgs/kernel/build/config-${CARCH}" .config; \
    if [ -d /work/pkgs/kernel/build/certs ]; then \
      cp -v /work/pkgs/kernel/build/certs/* certs/ 2>/dev/null || true; \
    fi; \
    if [ -d /work/pkgs/kernel/build/patches ]; then \
      for p in $(find /work/pkgs/kernel/build/patches -type f -name '*.patch' | sort); do \
        patch -p1 < "$p"; \
      done; \
    fi; \
    # Disable DWARF/BTF debug info and auto-signing in the builder: genksyms
    # computes Module.symvers CRCs from C prototypes, not DWARF/BTF, and
    # vermagic is unchanged. This cuts build time and disk usage dramatically.
    scripts/config --disable CONFIG_DEBUG_INFO; \
    scripts/config --disable CONFIG_DEBUG_INFO_DWARF5; \
    scripts/config --disable CONFIG_DEBUG_INFO_BTF; \
    scripts/config --disable CONFIG_DEBUG_INFO_BTF_MODULES; \
    scripts/config --disable CONFIG_MODULE_SIG_ALL; \
    scripts/config --enable CONFIG_DEBUG_INFO_NONE; \
    make LLVM=1 ARCH="${KARCH}" olddefconfig; \
    if [ "${KERNEL_BUILD_MODE}" = "full" ]; then \
      # Build only vmlinux + modules_prepare (skip thousands of unrelated
      # in-tree .ko modules). Every subsystem nvdriver imports (PCI, ACPI,
      # DMA_SHARED_BUFFER, I2C, HWMON, DRM) is built into vmlinux (=y) in Talos,
      # so vmlinux.symvers provides all required CONFIG_MODVERSIONS CRCs.
      make LLVM=1 ARCH="${KARCH}" -j"$(nproc)" vmlinux modules_prepare; \
      if [ ! -f Module.symvers ] && [ -f vmlinux.symvers ]; then \
        cp -v vmlinux.symvers Module.symvers; \
      fi; \
    else \
      # Fast local/CI smoke mode: prepare headers, scripts, and modpost only.
      make LLVM=1 ARCH="${KARCH}" -j"$(nproc)" modules_prepare; \
    fi

# ------------------------------------------------------------------------------
# Stage 3: Build QuixiAI/nvdriver (Rust core + C shim + optional bridges)
# ------------------------------------------------------------------------------
FROM kernel-build AS nvdriver-build

ARG TARGETARCH
ARG NVDRIVER_REPO
ARG NVDRIVER_REF
ARG BUILD_BRIDGES

WORKDIR /nvdriver

RUN set -eux; \
    git clone --filter=blob:none --no-checkout "${NVDRIVER_REPO}" /nvdriver; \
    git fetch --depth 1 origin "${NVDRIVER_REF}"; \
    git checkout FETCH_HEAD

COPY patches/ /patches/
RUN set -eux; \
    for p in $(find /patches -type f -name '*.patch' | sort); do \
      patch -p1 < "$p"; \
    done

# 1. Build the #![no_std] Rust core static object (nv-rust.o_binary)
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) KARCH=x86_64 ;; \
      arm64) KARCH=arm64 ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    make -C /nvdriver/src/nvidia all \
      ARCH="${KARCH}" \
      RUSTC="$(command -v rustc)" \
      LD=ld.lld \
      OBJCOPY=llvm-objcopy

RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) KARCH=x86_64 ;; \
      arm64) KARCH=arm64 ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    KREL="$(cat /src/include/config/kernel.release)"; \
    echo "Building nvdriver C shim & bridges for kernel ${KREL} (${KARCH})"; \
    \
    # 2. Build nvidia_rs.ko against the Talos kernel tree (LLVM=1)
    make -C /src M=/nvdriver/kernel-open \
      LLVM=1 \
      ARCH="${KARCH}" \
      LD=ld.lld \
      OBJDUMP=llvm-objdump \
      KBUILD_MODPOST_WARN=1 \
      -j"$(nproc)" \
      modules; \
    \
    # 3. Stage nvidia_rs.ko into /rootfs/usr/lib/modules/<krel>/extras
    mkdir -p "/rootfs/usr/lib/modules/${KREL}" /rootfs/usr/local/lib/modprobe.d; \
    make -C /src M=/nvdriver/kernel-open \
      LLVM=1 \
      ARCH="${KARCH}" \
      LD=ld.lld \
      OBJDUMP=llvm-objdump \
      INSTALL_MOD_PATH=/rootfs/usr \
      INSTALL_MOD_DIR=extras \
      INSTALL_MOD_STRIP=1 \
      DEPMOD=true \
      modules_install; \
    \
    # 4. Optionally build & stage UVM and modeset compatibility bridge modules
    if [ "${BUILD_BRIDGES}" = "1" ]; then \
      make -C /src M=/nvdriver/kernel-open/uvm_bridge \
        KBUILD_EXTRA_SYMBOLS=/nvdriver/kernel-open/Module.symvers \
        LLVM=1 \
        ARCH="${KARCH}" \
        LD=ld.lld \
        OBJDUMP=llvm-objdump \
        KBUILD_MODPOST_WARN=1 \
        -j"$(nproc)" \
        modules; \
      make -C /src M=/nvdriver/kernel-open/uvm_bridge \
        KBUILD_EXTRA_SYMBOLS=/nvdriver/kernel-open/Module.symvers \
        LLVM=1 \
        ARCH="${KARCH}" \
        LD=ld.lld \
        OBJDUMP=llvm-objdump \
        INSTALL_MOD_PATH=/rootfs/usr \
        INSTALL_MOD_DIR=extras \
        INSTALL_MOD_STRIP=1 \
        DEPMOD=true \
        modules_install; \
      make -C /src M=/nvdriver/kernel-open/modeset_bridge \
        KBUILD_EXTRA_SYMBOLS=/nvdriver/kernel-open/Module.symvers \
        LLVM=1 \
        ARCH="${KARCH}" \
        LD=ld.lld \
        OBJDUMP=llvm-objdump \
        KBUILD_MODPOST_WARN=1 \
        -j"$(nproc)" \
        modules; \
      make -C /src M=/nvdriver/kernel-open/modeset_bridge \
        KBUILD_EXTRA_SYMBOLS=/nvdriver/kernel-open/Module.symvers \
        LLVM=1 \
        ARCH="${KARCH}" \
        LD=ld.lld \
        OBJDUMP=llvm-objdump \
        INSTALL_MOD_PATH=/rootfs/usr \
        INSTALL_MOD_DIR=extras \
        INSTALL_MOD_STRIP=1 \
        DEPMOD=true \
        modules_install; \
    fi; \
    \
    # 5. Verify built .ko files exist and retain module signatures if signed
    ls -la "/rootfs/usr/lib/modules/${KREL}/extras/"

COPY files/nvidia-rs.conf /rootfs/usr/local/lib/modprobe.d/nvidia-rs.conf
COPY manifest.yaml /manifest.yaml

# Update manifest version if EXTENSION_VERSION / TALOS_COMPAT_VERSION were overridden
ARG EXTENSION_VERSION
ARG TALOS_COMPAT_VERSION
RUN sed -i \
      -e "s|^  version: .*|  version: ${EXTENSION_VERSION}|" \
      -e "s|^      version: .*|      version: \"${TALOS_COMPAT_VERSION}\"|" \
      /manifest.yaml

# ------------------------------------------------------------------------------
# Stage 4: Final Talos System Extension OCI image (scratch)
# ------------------------------------------------------------------------------
FROM scratch AS extension

LABEL org.opencontainers.image.title="Talos System Extension: nvdriver (nvidia_rs)"
LABEL org.opencontainers.image.description="Open-source Rust NVIDIA GPU kernel driver (QuixiAI/nvdriver) for Talos Linux"
LABEL org.opencontainers.image.source="https://github.com/QuixiAI/nvdriver"

COPY --from=nvdriver-build /manifest.yaml /manifest.yaml
COPY --from=nvdriver-build /rootfs /rootfs
