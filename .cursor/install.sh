#!/usr/bin/env bash
#
# Cloud Agent environment bootstrap for AMD CLR (HIP + OpenCL runtimes).
#
# This script is idempotent: it may run repeatedly against cached or partially
# prepared state. It prepares everything required to configure and build the
# repository, but does not build the repository itself.
#
# What it does:
#   1. Installs the released ROCm dev stack (7.2.4) plus system build deps.
#   2. Installs the Python helper used by the HIP build (CppHeaderParser).
#   3. Builds and installs a matching rocr-runtime (HSA) from the ROCm
#      rocm-systems monorepo. The repo's `develop` branch tracks unreleased
#      ROCm and calls the newer HSA image v2 API (hsa_ext_image_*_v2), which
#      released packages do not yet provide, so the matching HSA runtime is
#      built from source and installed into /opt/rocm.
#   4. Checks out the matching `hip` project (used as HIP_COMMON_DIR).
#   5. Wires the ROCm libraries into the dynamic loader path.
#
set -euo pipefail

# --- Pinned versions -------------------------------------------------------
ROCM_APT_VERSION="7.2.4"
# rocm-systems monorepo commit that provides the matching rocr-runtime (HSA
# image v2 API) and the hip headers (HIP_COMMON_DIR).
ROCM_SYSTEMS_SHA="be1f91998fccd6cc3470e549155354404c004c8a"
ROCM_SYSTEMS_URL="https://github.com/ROCm/rocm-systems.git"

SRC_CACHE="${HOME}/.cache/clr-env"
ROCM_SYSTEMS_DIR="${SRC_CACHE}/rocm-systems"
ROCR_DIR="${ROCM_SYSTEMS_DIR}/projects/rocr-runtime"
HIP_COMMON_DIR="${ROCM_SYSTEMS_DIR}/projects/hip"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# --- 1. ROCm apt repository + packages ------------------------------------
log "Configuring ROCm ${ROCM_APT_VERSION} apt repository"
if [ ! -f /etc/apt/sources.list.d/rocm.list ]; then
  sudo mkdir -p /etc/apt/keyrings
  wget -qO - https://repo.radeon.com/rocm/rocm.gpg.key \
    | sudo gpg --dearmor -o /etc/apt/keyrings/rocm.gpg
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/rocm.gpg] https://repo.radeon.com/rocm/apt/${ROCM_APT_VERSION} noble main" \
    | sudo tee /etc/apt/sources.list.d/rocm.list >/dev/null
  printf 'Package: *\nPin: release o=repo.radeon.com\nPin-Priority: 600\n' \
    | sudo tee /etc/apt/preferences.d/rocm-pin-600 >/dev/null
fi

log "Installing ROCm dev stack and build dependencies"
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
  hsa-rocr-dev comgr libamd-comgr-dev rocm-device-libs rocm-cmake \
  rocm-llvm-dev hipcc rocprofiler-register \
  ocl-icd-opencl-dev mesa-common-dev libgl1-mesa-dev libglvnd-dev \
  build-essential g++ libstdc++-14-dev pkg-config git curl wget xxd cmake \
  libelf-dev libnuma-dev libdrm-dev python3-pip

# --- 2. Python helper for the HIP build -----------------------------------
log "Installing CppHeaderParser (used by the HIP build)"
pip3 install --break-system-packages -q CppHeaderParser

# --- 3. Matching rocr-runtime (HSA) from source ---------------------------
log "Fetching matching rocm-systems sources (pinned ${ROCM_SYSTEMS_SHA:0:12})"
mkdir -p "${SRC_CACHE}"
if [ ! -d "${ROCM_SYSTEMS_DIR}/.git" ]; then
  git init -q "${ROCM_SYSTEMS_DIR}"
  git -C "${ROCM_SYSTEMS_DIR}" remote add origin "${ROCM_SYSTEMS_URL}"
fi
git -C "${ROCM_SYSTEMS_DIR}" sparse-checkout init --cone
git -C "${ROCM_SYSTEMS_DIR}" sparse-checkout set projects/rocr-runtime projects/hip
if ! git -C "${ROCM_SYSTEMS_DIR}" cat-file -e "${ROCM_SYSTEMS_SHA}^{commit}" 2>/dev/null; then
  git -C "${ROCM_SYSTEMS_DIR}" fetch --filter=blob:none --depth 1 origin "${ROCM_SYSTEMS_SHA}"
fi
git -C "${ROCM_SYSTEMS_DIR}" checkout -q --force "${ROCM_SYSTEMS_SHA}"

# The develop trap handler uses HW_REG_WAVE_SCHED_MODE, a gfx12 hwreg name that
# only newer LLVM assemblers know. Teach the released clang-22 assembler its id
# (26) so it emits the identical encoding. Harmless: it is device-side code and
# only compiles the same value the newer assembler would.
TRAP_S="${ROCR_DIR}/runtime/hsa-runtime/core/runtime/trap_handler/trap_handler_gfx12.s"
if ! grep -q "HW_REG_WAVE_SCHED_MODE, 26" "${TRAP_S}"; then
  python3 - "${TRAP_S}" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
needle = "  s_setreg_b32      hwreg(HW_REG_WAVE_SCHED_MODE, 0, 2), ttmp2"
guard = (
    "  .ifndef HW_REG_WAVE_SCHED_MODE\n"
    "  .set HW_REG_WAVE_SCHED_MODE, 26\n"
    "  .endif\n"
)
if guard not in s:
    s = s.replace(needle, guard + needle, 1)
    open(p, "w").write(s)
PY
fi

# Only (re)build HSA if the installed headers lack the image v2 API.
if ! grep -q "hsa_ext_image_create_v2" /opt/rocm/include/hsa/hsa_ext_image.h 2>/dev/null; then
  log "Building rocr-runtime (HSA) from source and installing into /opt/rocm"
  cmake -S "${ROCR_DIR}" -B "${ROCR_DIR}/build" \
    -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_PREFIX_PATH=/opt/rocm \
    -DCMAKE_INSTALL_PREFIX=/opt/rocm \
    -DBUILD_SHARED_LIBS=ON
  cmake --build "${ROCR_DIR}/build" -j"$(nproc)"
  sudo cmake --install "${ROCR_DIR}/build"
else
  log "rocr-runtime with image v2 API already installed; skipping HSA build"
fi

# --- 4. Dynamic loader + OpenCL ICD directory -----------------------------
log "Registering ROCm libraries with the dynamic loader"
printf '/opt/rocm/lib\n/opt/rocm/lib/llvm/lib\n' \
  | sudo tee /etc/ld.so.conf.d/rocm.conf >/dev/null
sudo ldconfig

# Ensure the OpenCL vendor ICD directory exists so a freshly built
# libamdocl64.so can be registered (echo <path> > amdocl64.icd) and picked up
# by clinfo / any OpenCL app without extra setup.
sudo mkdir -p /etc/OpenCL/vendors

log "Environment ready."
cat <<EOF

HIP_COMMON_DIR = ${HIP_COMMON_DIR}

Build the OpenCL runtime:
  cmake -S . -B build-ocl -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \\
        -DCMAKE_PREFIX_PATH=/opt/rocm -DCLR_BUILD_OCL=ON \\
        -DCMAKE_INSTALL_PREFIX=\$PWD/build-ocl/install
  cmake --build build-ocl -j\$(nproc)

Build the HIP runtime:
  cmake -S . -B build-hip -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \\
        -DCMAKE_PREFIX_PATH=/opt/rocm -DCLR_BUILD_HIP=ON -DHIP_PLATFORM=amd \\
        -DHIP_COMMON_DIR=${HIP_COMMON_DIR} -DHIPCC_BIN_DIR=/opt/rocm/bin \\
        -DCMAKE_INSTALL_PREFIX=\$PWD/build-hip/install
  cmake --build build-hip -j\$(nproc)
EOF
