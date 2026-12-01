# Talos Linux System Extension for QuixiAI/nvdriver (`nvidia_rs.ko`)

This project packages [QuixiAI/nvdriver](https://github.com/QuixiAI/nvdriver) — an open-source, `#![no_std]` Rust Linux kernel driver for NVIDIA GPUs — as a **Talos Linux System Extension**.

## What Is Included

The resulting Talos System Extension OCI image (`FROM scratch`) contains:

- `/manifest.yaml` — Talos `v1alpha1` extension manifest
- `/rootfs/usr/lib/modules/<kernel-release>/extras/nvidia_rs.ko` — Core `#![no_std]` Rust + C shim driver
- `/rootfs/usr/lib/modules/<kernel-release>/extras/nvidia_rs_uvm_bridge.ko` — Optional UVM symbol bridge for stock `nvidia-uvm.ko` (when `BUILD_BRIDGES=1`)
- `/rootfs/usr/lib/modules/<kernel-release>/extras/nvidia_rs_modeset_bridge.ko` — Optional modeset/DRM bridge for stock `nvidia-modeset.ko` / `nvidia-drm.ko` (when `BUILD_BRIDGES=1`)
- `/rootfs/usr/local/lib/modprobe.d/nvidia-rs.conf` — Blacklists `nouveau` so `nvidia_rs` can claim NVIDIA PCI devices cleanly

## Key Talos Kernel Details

Talos Linux kernels are built with:

- **`LLVM=1`** and **`CONFIG_LTO_CLANG_THIN=y`** (Clang + LLD ThinLTO)
- **`CONFIG_MODVERSIONS=y`** (requires `Module.symvers` from the exact matching Talos kernel build)
- **`CONFIG_MODULE_SIG=y`** and **`CONFIG_MODULE_SIG_ALL=y`** (SHA-512 RSA module signing)

Because of `CONFIG_MODVERSIONS=y`, this extension compiles `nvdriver` with `LLVM=1`, `LD=ld.lld`, `OBJCOPY=llvm-objcopy`, and `OBJDUMP=llvm-objdump` against the exact Talos kernel tree matching your target Talos release (`x86_64-unknown-none` for `amd64`, `aarch64-unknown-none` for `arm64`).

---

## Option 1: Standalone Build (`Dockerfile` + `Makefile`)

Use this path to build and push the Talos system extension directly with `docker buildx`.

### 1. Build and Push the Extension Image

Match `TALOS_PKGS_REF` and `LINUX_VERSION` to your target Talos release (see `pkg/machinery/gendata/data/pkgs` in `siderolabs/talos`):

```bash
make build \
  REGISTRY=ghcr.io \
  USERNAME=<your-org> \
  TALOS_VERSION=v1.15.0 \
  TALOS_PKGS_REF=v1.15.0-alpha.0-94-g21ac37e \
  LINUX_VERSION=7.3.6 \
  PLATFORM=linux/amd64
```

To push to your OCI registry:

```bash
make push REGISTRY=ghcr.io USERNAME=<your-org>
```

To export and validate the extension layout locally without pushing:

```bash
make export-rootfs
make validate
```

### 2. Build a Custom Talos Installer Image

Use Talos `imager` to embed the extension into a Talos installer image:

```bash
make installer \
  REGISTRY=ghcr.io \
  USERNAME=<your-org> \
  TALOS_VERSION=v1.15.0
```

Push the resulting installer tarball to your registry (e.g., via `crane push`) and reference it in your Talos machine config.

> **Module Signing Note:** Stock Talos kernels do not expose Sidero Labs' private build-time signing key. When loading an out-of-tree module built standalone against a stock Talos kernel, pass `module.sig_enforce=0` under `machine.install.extraKernelArgs` (shown in [`examples/machineconfig-patch.yaml`](examples/machineconfig-patch.yaml)). For cryptographically signed modules with signature enforcement kept active, use **Option 2** below.

---

## Option 2: Upstream `siderolabs/pkgs` + `siderolabs/extensions` (`bldr`)

For full module signing against the exact `kernel-build` private key (`certs/signing_key.pem`), copy the drop-in `bldr` definitions from `upstream/`:

1. Copy `upstream/pkgs/nvdriver/pkg.yaml` into `siderolabs/pkgs/nvdriver/pkg.yaml`.
2. Add `nvdriver_ref`, `nvdriver_sha256`, `nvdriver_sha512`, `nvdriver_rust_version`, and `nvdriver_rust_std_{amd64,arm64}_sha{256,512}` variables to `siderolabs/pkgs/Pkgfile`, and add `nvdriver-pkg` to `TARGETS` in `siderolabs/pkgs/Makefile`.
3. Build `kernel` and `nvdriver-pkg` together in `siderolabs/pkgs` so both share the exact same `kernel-build` signing key.
4. Copy `upstream/extensions/nvdriver/` into `siderolabs/extensions/nvidia-gpu/nvdriver/` (or `drivers/nvdriver/`), add `NVDRIVER_VERSION` to `siderolabs/extensions/Pkgfile`, and build the `nvdriver` target.

---

## Talos Machine Configuration

Apply [`examples/machineconfig-patch.yaml`](examples/machineconfig-patch.yaml) to load `nvidia_rs` (and optional bridges) at boot with your desired module parameters:

```yaml
machine:
  kernel:
    modules:
      - name: nvidia_rs
        parameters:
          - pci_target=*
          - runtime_engines=1
      - name: nvidia_rs_uvm_bridge
      - name: nvidia_rs_modeset_bridge
```

### Firmware Note

For GPUs requiring firmware blobs (such as GV100 ACR/PMU firmware or Turing–Blackwell GSP-RM firmware requested via `request_firmware`), pair this extension with a firmware extension that populates `/usr/lib/firmware/nvidia/...` or `/usr/lib/firmware/nvidia-rs/...`, and pair with `nvidia-container-toolkit` for Kubernetes GPU workloads.

---

## Verification on a Talos Node

```bash
# Confirm the kernel modules are loaded
talosctl -n <node-ip> read /proc/modules | grep nvidia_rs

# Inspect driver initialization logs
talosctl -n <node-ip> dmesg | grep -i nvidia_rs

# Check character devices
talosctl -n <node-ip> ls -l /dev/nvidia*

# Check native Linux hwmon telemetry exposed by nvdriver
talosctl -n <node-ip> ls /sys/class/hwmon
```

---

## Multi-Arch CI & Releases

[`.github/workflows/release.yml`](.github/workflows/release.yml) builds native `linux/amd64` (`ubuntu-latest`) and `linux/arm64` (`ubuntu-24.04-arm`) images, validates each exported extension with `scripts/validate-extension.sh` and `modinfo`, and merges them into a multi-arch OCI manifest list on GHCR (`ghcr.io/githubcdr/talos-extension-nvdriver`):

- **Tag push (`v*`, e.g., `git tag v0.1.0-v1.14.5 && git push origin v0.1.0-v1.14.5`):** Builds with `KERNEL_BUILD_MODE=full` (with `Module.symvers` CRCs), pushes the multi-arch image to GHCR, and creates a GitHub Release.
- **Manual trigger (`workflow_dispatch`):** Lets you override `talos_version`, `talos_pkgs_ref`, `linux_version`, `nvdriver_ref`, `kernel_build_mode`, and `push_image`.
- **Pull requests:** Runs a fast `KERNEL_BUILD_MODE=modules_prepare` validation build on both architectures without pushing.
