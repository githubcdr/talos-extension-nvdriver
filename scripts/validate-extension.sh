#!/usr/bin/env bash
set -euo pipefail

ROOT="${1:-_out/rootfs-export}"

if [ ! -d "${ROOT}" ]; then
  echo "ERROR: Export directory '${ROOT}' does not exist. Run 'make export-rootfs' first." >&2
  exit 1
fi

echo "== Validating Talos system extension layout in ${ROOT} =="

# 1. manifest.yaml checks
MANIFEST="${ROOT}/manifest.yaml"
if [ ! -f "${MANIFEST}" ]; then
  echo "ERROR: Missing ${MANIFEST}" >&2
  exit 1
fi

grep -q '^version: v1alpha1' "${MANIFEST}" || { echo "ERROR: manifest.yaml missing 'version: v1alpha1'" >&2; exit 1; }
grep -q '^  name: nvdriver' "${MANIFEST}" || { echo "ERROR: manifest.yaml missing 'metadata.name: nvdriver'" >&2; exit 1; }

# 2. rootfs directory checks
if [ ! -d "${ROOT}/rootfs/usr/lib/modules" ]; then
  echo "ERROR: Missing ${ROOT}/rootfs/usr/lib/modules" >&2
  exit 1
fi

MODPROBE_CONF="${ROOT}/rootfs/usr/local/lib/modprobe.d/nvidia-rs.conf"
if [ ! -f "${MODPROBE_CONF}" ]; then
  echo "ERROR: Missing ${MODPROBE_CONF}" >&2
  exit 1
fi

# 3. Kernel module presence check
KO_FILES="$(find "${ROOT}/rootfs/usr/lib/modules" -type f -name '*.ko' | sort)"
if [ -z "${KO_FILES}" ]; then
  echo "ERROR: No .ko files found under ${ROOT}/rootfs/usr/lib/modules" >&2
  exit 1
fi

echo "Found kernel modules:"
echo "${KO_FILES}"

echo "${KO_FILES}" | grep -q '/nvidia_rs\.ko$' || {
  echo "ERROR: nvidia_rs.ko not found under ${ROOT}/rootfs/usr/lib/modules" >&2
  exit 1
}

# 4. Verify no disallowed top-level rootfs paths (Talos extension allowlist)
for entry in "${ROOT}/rootfs/"*; do
  base="$(basename "${entry}")"
  case "${base}" in
    usr|etc|lib|lib64|opt) ;;
    *)
      echo "ERROR: Unexpected top-level rootfs path: ${entry}" >&2
      exit 1
      ;;
  esac
done

echo "Extension layout validation passed."
