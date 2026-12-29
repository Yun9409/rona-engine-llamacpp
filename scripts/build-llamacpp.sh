#!/usr/bin/env bash
set -euo pipefail
OUT_DIR="${1:-dist/arm64-v8a}"
mkdir -p "$OUT_DIR"

mkdir -p /tmp/native-build "$OUT_DIR"
# Baseline bump: upstream llama.cpp b13733 (b13701+: IQ4_NL Vulkan mmvq, Qualcomm GPU timeout split submission, Adreno 830 OpenCL q6_K fix)
LLAMA_REF="${LLAMA_REF:-b13733}"
git clone --depth 1 --branch "$LLAMA_REF" https://github.com/ggml-org/llama.cpp.git /tmp/native-build/llamacpp
echo "Checked out llama.cpp ($LLAMA_REF): $(git -C /tmp/native-build/llamacpp log -1 --oneline)"
# Patch htp-drv.cpp FastRPC fallback paths + line-buffered stdio/signal crash logger in llama-server
python3 - << 'PY_LLAMA_PATCH'
from pathlib import Path
for drv in [
    Path("/tmp/native-build/llamacpp/ggml/src/ggml-hexagon/htp/htp-drv.cpp"),
    Path("/tmp/native-build/llamacpp/ggml/src/ggml-hexagon/htp-drv.cpp"),
]:
    if drv.is_file():
        src = drv.read_text(encoding="utf-8")
        for old in [
            '    dl_handle_ptr handle { dl_load_library(path) };',
            '    dl_handle_ptr handle(dl_load_library(fs::path{ drv_name }));',
        ]:
            if old in src:
                new = (
                    old + '\n'
                    '    if (!handle) {\n'
                    '        for (const char * alt : { "/vendor/lib64/libcdsprpc.so", "/system/vendor/lib64/libcdsprpc.so", "/odm/lib64/libcdsprpc.so" }) {\n'
                    '            handle.reset(dl_load_library(fs::path{ alt }));\n'
                    '            if (handle) { GGML_LOG_INFO("ggml-hex: Loaded driver via fallback %s\\n", alt); break; }\n'
                    '        }\n'
                    '    }'
                )
                drv.write_text(src.replace(old, new, 1), encoding="utf-8")
                print(f"Patched {drv} with /vendor/lib64/libcdsprpc.so fallback")
                break
for srv_cand in [
    Path("/tmp/native-build/llamacpp/tools/server/main.cpp"),
    Path("/tmp/native-build/llamacpp/tools/server/server.cpp"),
    Path("/tmp/native-build/llamacpp/examples/server/server.cpp"),
]:
    if srv_cand.is_file():
        s = srv_cand.read_text(encoding="utf-8")
        if "kora_crash_signal_handler" not in s and "int main(int argc, char ** argv)" in s:
            hdr = (
                "#include <signal.h>\n"
                "#include <unistd.h>\n"
                "#include <cstdio>\n"
                "static void kora_crash_signal_handler(int sig) {\n"
                "    const char * msg = \"[KORA-CRASH] llama-server fatal signal\\n\";\n"
                "    if (sig == SIGSEGV) msg = \"[KORA-CRASH] llama-server SIGSEGV (11)\\n\";\n"
                "    else if (sig == SIGBUS) msg = \"[KORA-CRASH] llama-server SIGBUS (7)\\n\";\n"
                "    else if (sig == SIGABRT) msg = \"[KORA-CRASH] llama-server SIGABRT (6)\\n\";\n"
                "    else if (sig == SIGILL) msg = \"[KORA-CRASH] llama-server SIGILL (4)\\n\";\n"
                "    (void)write(STDERR_FILENO, msg, __builtin_strlen(msg));\n"
                "    _exit(128 + sig);\n"
                "}\n"
            )
            hook = (
                "int main(int argc, char ** argv) {\n"
                "    setvbuf(stdout, nullptr, _IOLBF, 0);\n"
                "    setvbuf(stderr, nullptr, _IOLBF, 0);\n"
                "    signal(SIGSEGV, kora_crash_signal_handler);\n"
                "    signal(SIGBUS, kora_crash_signal_handler);\n"
                "    signal(SIGABRT, kora_crash_signal_handler);\n"
                "    signal(SIGILL, kora_crash_signal_handler);\n"
            )
            s = hdr + s.replace("int main(int argc, char ** argv) {", hook, 1)
            srv_cand.write_text(s, encoding="utf-8")
            print(f"Patched {srv_cand} with line-buffered stdio (_IOLBF) + crash signal logger")
            break
PY_LLAMA_PATCH
export LLAMA_SHA="$(git -C /tmp/native-build/llamacpp rev-parse HEAD)"
export LLAMA_SHORT="$(git -C /tmp/native-build/llamacpp rev-parse --short HEAD)"
export LLAMA_DATE="$(git -C /tmp/native-build/llamacpp log -1 --format=%cI)"
{
  echo "export LLAMA_SHA=${LLAMA_SHA}"
  echo "export LLAMA_SHORT=${LLAMA_SHORT}"
  echo "export LLAMA_DATE=${LLAMA_DATE}"
} > /tmp/kora-versions.env
if [ -n "${GITHUB_ENV:-}" ]; then
  {
    echo "LLAMA_SHA=${LLAMA_SHA}"
    echo "LLAMA_SHORT=${LLAMA_SHORT}"
    echo "LLAMA_DATE=${LLAMA_DATE}"
  } >> "$GITHUB_ENV"
fi

printf 'set(CMAKE_SYSTEM_NAME Linux)\nset(CMAKE_C_COMPILER /usr/bin/cc)\nset(CMAKE_CXX_COMPILER /usr/bin/c++)\n' > /tmp/host-toolchain.cmake

GLSLC_BIN=$(which glslc || find "$ANDROID_NDK_HOME" -name glslc 2>/dev/null | head -n 1 || true)
VK_NDK_LIB="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/28/libvulkan.so"
VK_INC_DIR="/tmp/vk-sdk/include"
SPIRV_DIR="/tmp/vk-sdk/share/cmake/SPIRV-Headers"
echo "Host glslc: ${GLSLC_BIN:-NOT_FOUND} | NDK Vulkan lib: $VK_NDK_LIB"

# Cross-compile static Khronos OpenCL-ICD-Loader (libOpenCL.a) + headers for Adreno GPU OpenCL backend.
# Best-effort: if OpenCL SDK build fails for any reason, llama.cpp builds cleanly with -DGGML_OPENCL=OFF.
rm -rf /tmp/ocl-sdk /tmp/opencl-headers-src /tmp/opencl-icd-src
mkdir -p /tmp/ocl-sdk/include /tmp/ocl-sdk/lib
(
  set -e
  git clone --depth 1 https://github.com/KhronosGroup/OpenCL-Headers.git /tmp/opencl-headers-src
  cp -r /tmp/opencl-headers-src/CL /tmp/ocl-sdk/include/
  git clone --depth 1 https://github.com/KhronosGroup/OpenCL-ICD-Loader.git /tmp/opencl-icd-src
  cmake -S /tmp/opencl-icd-src -B /tmp/opencl-icd-src/build -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a \
    -DANDROID_PLATFORM=android-28 \
    -DANDROID_STL=c++_static \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-O3 -fPIC" \
    -DOPENCL_ICD_LOADER_BUILD_SHARED_LIBS=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_OPENCL_LAYERS=OFF \
    -DBUILD_TESTING=OFF \
    -DOPENCL_ICD_LOADER_HEADERS_DIR=/tmp/ocl-sdk/include
  cmake --build /tmp/opencl-icd-src/build -j"$(nproc)"
  OCL_LIB=$(find /tmp/opencl-icd-src/build -name "libOpenCL.a" | head -n 1 || true)
  if [ -n "$OCL_LIB" ] && [ -f "$OCL_LIB" ]; then
    cp "$OCL_LIB" /tmp/ocl-sdk/lib/libOpenCL.a
    echo "Static libOpenCL.a staged: $(ls -lh /tmp/ocl-sdk/lib/libOpenCL.a)"
  fi
) || echo "Static OpenCL ICD Loader setup failed (non-fatal); proceeding without OpenCL."
rm -rf /tmp/opencl-headers-src /tmp/opencl-icd-src

# Vulkan cooperative matrix (COOPMAT1) build toggle: runtime GPU safety is enforced by KoraOnDevicePlugin.java
# (GGML_VK_DISABLE_COOPMAT=1 on non-whitelisted GPUs); COOPMAT2 stays OFF for safe mobile Vulkan 1.1/1.3 compatibility.
LLAMA_VK_COOPMAT="${LLAMA_VK_COOPMAT:-ON}"
# Keep GGML_OPENMP=OFF by default on Android NDK static builds (BUILD_SHARED_LIBS=OFF, c++_static):
# enabling OpenMP links libomp.so dynamically (breaking zero-extra-shared-lib invariants) and causes thread
# contention with ggml's own pthread pool on big.LITTLE Android CPUs. Use ggml's native pthread pool +
# GGML_LLAMAFILE=ON + GGML_CPU_KLEIDIAI=ON instead. Opt-in via LLAMA_ENABLE_OPENMP=ON only if static libomp is verified.
LLAMA_ENABLE_OPENMP="${LLAMA_ENABLE_OPENMP:-OFF}"

# Attempt 1: Static 16KB-aligned Snapdragon Hexagon NPU + Vulkan GPU + OpenCL (Adreno) + CPU build inside official container.
# Uses BUILD_SHARED_LIBS=OFF + GGML_STATIC=ON + GGML_BACKEND_DL=OFF + c++_static + ZERO patchelf
# so ARM64 host never hits cross-.so STL / Android 14-16 linker64 PT_LOAD SIGSEGV (exit 139);
# only Hexagon DSP skeleton ELFs (libggml-htp*.so) are staged alongside static libllama_server.so.
LLAMA_BUILT_HEXAGON=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  cat > /tmp/native-build/llamacpp/_build_npu.sh << 'LLAMA_NPU_EOF'
set -e
NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK:-$(ls -d /opt/android-ndk* /opt/ndk* /usr/local/android-ndk* 2>/dev/null | head -n 1)}}"
HEX="${HEXAGON_SDK_ROOT:-$(ls -d /opt/hexagon* /opt/Qualcomm/Hexagon_SDK/* /usr/local/hexagon* 2>/dev/null | head -n 1)}"
HEX_TOOLS="$(ls -d "${HEX}/tools/HEXAGON_Tools/"* /opt/Qualcomm/HEXAGON_Tools/* 2>/dev/null | head -n 1 || true)"
GLSLC=$(which glslc 2>/dev/null || find "$NDK" /usr -name glslc 2>/dev/null | head -n 1 || true)
VK_LIB=$(find "$NDK" -path "*/aarch64-linux-android/28/libvulkan.so" 2>/dev/null | head -n 1)
HOST_CC=$(which gcc || which cc || which clang)
HOST_CXX=$(which g++ || which c++ || which clang++)
LLAMA_VK_COOPMAT="${LLAMA_VK_COOPMAT:-ON}"
LLAMA_ENABLE_OPENMP="${LLAMA_ENABLE_OPENMP:-OFF}"
printf 'set(CMAKE_SYSTEM_NAME Linux)\nset(CMAKE_C_COMPILER %s)\nset(CMAKE_CXX_COMPILER %s)\n' "$HOST_CC" "$HOST_CXX" > /tmp/host-tc.cmake
echo "Container NDK=$NDK HEX=$HEX HEX_TOOLS=$HEX_TOOLS GLSLC=$GLSLC VK_LIB=$VK_LIB VK_COOPMAT=$LLAMA_VK_COOPMAT OPENMP=$LLAMA_ENABLE_OPENMP"
HAS_OCL_SDK=0
if [ -f /opt/ocl-sdk/lib/libOpenCL.a ] && [ -f /opt/ocl-sdk/include/CL/cl.h ]; then
  HAS_OCL_SDK=1
fi
EXTRA_HEX_FLAGS=()
if [ -n "$HEX_TOOLS" ] && [ -d "$HEX_TOOLS" ]; then
  EXTRA_HEX_FLAGS+=(-DHEXAGON_TOOLS_ROOT="$HEX_TOOLS")
fi
configure_npu_llama() {
  local build_dir="$1"
  local arch_flags="$2"
  local kleidi_flag="$3"
  local llamafile_flag="$4"
  local vk_coopmat_flag="$5"
  local ocl_flag="$6"
  local vk_args=()
  if [ -n "$GLSLC" ] && [ -n "$VK_LIB" ]; then
    vk_args=(
      -DGGML_VULKAN=ON
      -DGGML_VULKAN_COOPMAT="$vk_coopmat_flag"
      -DGGML_VULKAN_COOPMAT2=OFF
      -DVulkan_GLSLC_EXECUTABLE="$GLSLC"
      -DVulkan_LIBRARY="$VK_LIB"
      -DVulkan_INCLUDE_DIR=/opt/vk-sdk/include
      -DSPIRV-Headers_DIR=/opt/vk-sdk/share/cmake/SPIRV-Headers
      -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH
      -DGGML_VULKAN_SHADERS_GEN_TOOLCHAIN=/tmp/host-tc.cmake
    )
  fi
  local ocl_args=(-DGGML_OPENCL=OFF)
  if [ "$ocl_flag" = "ON" ] && [ "$HAS_OCL_SDK" -eq 1 ]; then
    ocl_args=(
      -DGGML_OPENCL=ON
      -DGGML_OPENCL_EMBED_KERNELS=ON
      -DGGML_OPENCL_USE_ADRENO_KERNELS=ON
      -DGGML_OPENCL_USE_ADRENO_BIN_KERNELS=ON
      -DGGML_OPENCL_ADRENO_BIN_KERNELS_FETCH=ON
      -DOpenCL_INCLUDE_DIR=/opt/ocl-sdk/include
      -DOpenCL_LIBRARY=/opt/ocl-sdk/lib/libOpenCL.a
    )
  fi
  rm -rf "$build_dir"
  cmake -S . -B "$build_dir" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a \
    -DANDROID_PLATFORM=android-28 \
    -DANDROID_STL=c++_static \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-O3 ${arch_flags} -D_GNU_SOURCE" \
    -DCMAKE_CXX_FLAGS="-O3 ${arch_flags} -D_GNU_SOURCE" \
    -DCMAKE_EXE_LINKER_FLAGS="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_STATIC=ON \
    -DGGML_BACKEND_DL=OFF \
    -DPREBUILT_LIB_DIR=android_aarch64 \
    -DGGML_HEXAGON=ON \
    -DGGML_CPU_KLEIDIAI="$kleidi_flag" \
    -DHEXAGON_SDK_ROOT="$HEX" \
    ${EXTRA_HEX_FLAGS[@]+"${EXTRA_HEX_FLAGS[@]}"} \
    ${vk_args[@]+"${vk_args[@]}"} \
    "${ocl_args[@]}" \
    -DGGML_OPENMP="$LLAMA_ENABLE_OPENMP" \
    -DGGML_NATIVE=OFF \
    -DGGML_LLAMAFILE="$llamafile_flag" \
    -DLLAMA_OPENSSL=OFF \
    -DLLAMA_CURL=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_TOOLS=ON \
    -DLLAMA_BUILD_SERVER=ON
}
try_npu_llama_build() {
  local build_dir="$1"
  local arch_flags="$2"
  local kleidi_flag="$3"
  local llamafile_flag="$4"
  local vk_coopmat_flag="$5"
  local ocl_flag="$6"
  echo "=== Attempting NPU llama-server ($build_dir): arch='$arch_flags' KLEIDIAI=$kleidi_flag LLAMAFILE=$llamafile_flag VK_COOPMAT=$vk_coopmat_flag OCL=$ocl_flag OPENMP=$LLAMA_ENABLE_OPENMP ==="
  if configure_npu_llama "$build_dir" "$arch_flags" "$kleidi_flag" "$llamafile_flag" "$vk_coopmat_flag" "$ocl_flag" \
    && cmake --build "$build_dir" --target llama-server -j"$(nproc)"; then
    LAST_OK_VK_COOPMAT="$vk_coopmat_flag"
    LAST_OK_OCL="$ocl_flag"
    return 0
  fi
  return 1
}
build_npu_llama_with_fallbacks() {
  local build_dir="$1"
  local arch_flags="$2"
  local init_vk_coopmat="$3"
  local init_ocl="$4"
  if try_npu_llama_build "$build_dir" "$arch_flags" ON ON "$init_vk_coopmat" "$init_ocl"; then
    return 0
  fi
  if [ "$init_vk_coopmat" = "ON" ]; then
    echo "Fallback ($build_dir): retrying with GGML_VULKAN_COOPMAT=OFF (in case glslc lacks cooperative matrix support)..."
    if try_npu_llama_build "$build_dir" "$arch_flags" ON ON OFF "$init_ocl"; then
      return 0
    fi
  fi
  echo "Fallback ($build_dir): retrying with GGML_CPU_KLEIDIAI=OFF..."
  if try_npu_llama_build "$build_dir" "$arch_flags" OFF ON "$init_vk_coopmat" "$init_ocl"; then
    return 0
  fi
  echo "Fallback ($build_dir): retrying with GGML_LLAMAFILE=OFF..."
  if try_npu_llama_build "$build_dir" "$arch_flags" ON OFF "$init_vk_coopmat" "$init_ocl"; then
    return 0
  fi
  echo "Fallback ($build_dir): retrying safe baseline flags (KLEIDIAI=OFF LLAMAFILE=OFF VK_COOPMAT=OFF OCL=$init_ocl)..."
  if try_npu_llama_build "$build_dir" "$arch_flags" OFF OFF OFF "$init_ocl"; then
    return 0
  fi
  if [ "$init_ocl" = "ON" ]; then
    echo "Fallback ($build_dir): retrying with GGML_OPENCL=OFF (preserving KleidiAI/Llamafile/COOPMAT)..."
    if try_npu_llama_build "$build_dir" "$arch_flags" ON ON "$init_vk_coopmat" OFF; then
      return 0
    fi
    echo "Fallback ($build_dir): retrying minimal safe baseline (KLEIDIAI=OFF LLAMAFILE=OFF VK_COOPMAT=OFF OCL=OFF)..."
    if try_npu_llama_build "$build_dir" "$arch_flags" OFF OFF OFF OFF; then
      return 0
    fi
  fi
  return 1
}
INIT_OCL="OFF"
if [ "$HAS_OCL_SDK" -eq 1 ]; then
  INIT_OCL="ON"
fi
LAST_OK_VK_COOPMAT="$LLAMA_VK_COOPMAT"
LAST_OK_OCL="$INIT_OCL"
# Baseline arm64-v8a binary MUST stay on armv8.2-a+fp16+dotprod (never force +i8mm globally) to prevent SIGILL on older ARMv8.2 devices.
# KleidiAI uses ARM runtime feature detection (ggml_cpu_has_dotprod/i8mm/sme) and ships ARMv8.2+dotprod microkernels safely.
build_npu_llama_with_fallbacks build-sd-npu "-march=armv8.2-a+fp16+dotprod" "$LLAMA_VK_COOPMAT" "$INIT_OCL"
for T in $(ninja -C build-sd-npu -t targets all 2>/dev/null | cut -d: -f1 | grep -E '^(ggml-htp|htp-v)' | sort -u); do
  echo "Building Hexagon DSP skeleton target: $T"
  cmake --build build-sd-npu --target "$T" -j"$(nproc)" || true
done
# Runtime-dispatched +i8mm variant (loaded only after runtime /proc/cpuinfo verifies all cores support i8mm)
if [ "${BUILD_I8MM_VARIANT:-1}" = "1" ]; then
  build_npu_llama_with_fallbacks build-sd-npu-i8mm "-march=armv8.2-a+fp16+dotprod+i8mm" "$LAST_OK_VK_COOPMAT" "$LAST_OK_OCL" \
    || echo "Optional +i8mm NPU variant build failed (non-fatal)"
fi
LLAMA_NPU_EOF
  OCL_MOUNT=()
  if [ -d /tmp/ocl-sdk/lib ]; then
    OCL_MOUNT+=(-v /tmp/ocl-sdk:/opt/ocl-sdk:ro)
  fi
  if docker run --rm --platform linux/amd64 \
    -u "$(id -u):$(id -g)" \
    -e HOME=/tmp \
    -e LLAMA_VK_COOPMAT="$LLAMA_VK_COOPMAT" \
    -e LLAMA_ENABLE_OPENMP="$LLAMA_ENABLE_OPENMP" \
    -e BUILD_I8MM_VARIANT="${BUILD_I8MM_VARIANT:-1}" \
    -v /tmp/native-build/llamacpp:/workspace/llamacpp \
    -v /tmp/vk-sdk:/opt/vk-sdk:ro \
    ${OCL_MOUNT[@]+"${OCL_MOUNT[@]}"} \
    -w /workspace/llamacpp \
    ghcr.io/snapdragon-toolchain/arm64-android:v0.8 bash /workspace/llamacpp/_build_npu.sh; then
    CAND_BIN=$(find /tmp/native-build/llamacpp/build-sd-npu/bin -maxdepth 2 -type f -name "llama-server" | head -n 1 || true)
    HAS_HTP_SKEL=$(find /tmp/native-build/llamacpp/build-sd-npu -type f -name "libggml-htp*.so*" ! -path "*/ship/*" ! -path "*/CMakeFiles/*" | head -n 1 || true)
    NEEDED_CHECK=$(readelf -d "$CAND_BIN" 2>/dev/null || true)
    if [ -n "$CAND_BIN" ] && [ -n "$HAS_HTP_SKEL" ] \
      && echo "$NEEDED_CHECK" | grep -q "libvulkan.so" \
      && ! echo "$NEEDED_CHECK" | grep -qE "libc\+\+_shared\.so|libOpenCL\.so|libllama\.so|libggml\.so"; then
      LLAMA_BUILT_HEXAGON=1
      echo "Static 16KB Hexagon NPU + Vulkan GPU + OpenCL + CPU llama.cpp build SUCCEEDED!"
    else
      echo "Static Hexagon container validation failed (bin=$CAND_BIN, skel=$HAS_HTP_SKEL); falling back to NDK Vulkan GPU build..."
    fi
  else
    echo "Snapdragon container build failed; falling back to NDK Vulkan GPU build..."
  fi
fi

if [ "$LLAMA_BUILT_HEXAGON" -eq 1 ]; then
  LLAMA_BUILD_DIR="/tmp/native-build/llamacpp/build-sd-npu"
  LLAMA_BIN=$(find "$LLAMA_BUILD_DIR/bin" -maxdepth 2 -type f -name "llama-server" | head -n 1)
  cp "$LLAMA_BIN" "$OUT_DIR"/libllama_server.so
  LLAMA_I8MM_BIN=$(find /tmp/native-build/llamacpp/build-sd-npu-i8mm/bin -maxdepth 2 -type f -name "llama-server" 2>/dev/null | head -n 1 || true)
  if [ -n "$LLAMA_I8MM_BIN" ] && [ -f "$LLAMA_I8MM_BIN" ]; then
    cp "$LLAMA_I8MM_BIN" "$OUT_DIR"/libllama_server_i8mm.so
    echo "Staged runtime-dispatched +i8mm binary: libllama_server_i8mm.so"
  fi
  find "$LLAMA_BUILD_DIR" -type f -name "libggml-htp*.so*" ! -path "*/ship/*" ! -path "*/CMakeFiles/*" | while read -r HTP_SO; do
    CLEAN_HTP=$(basename "$HTP_SO" | sed -E 's/\.so(\.[0-9]+)+$/.so/')
    cp -f "$HTP_SO" "$OUT_DIR/$CLEAN_HTP"
  done
else
  # Guaranteed single-binary Android NDK Static Vulkan GPU + OpenCL + CPU build
  LLAMA_BUILD_DIR="/tmp/native-build/llamacpp/build"
  HOST_HAS_OCL_SDK=0
  if [ -f /tmp/ocl-sdk/lib/libOpenCL.a ] && [ -f /tmp/ocl-sdk/include/CL/cl.h ]; then
    HOST_HAS_OCL_SDK=1
  fi
  configure_host_llama() {
    local build_dir="$1"
    local arch_flags="$2"
    local kleidi_flag="$3"
    local llamafile_flag="$4"
    local vk_coopmat_flag="$5"
    local ocl_flag="$6"
    local ocl_args=(-DGGML_OPENCL=OFF)
    if [ "$ocl_flag" = "ON" ] && [ "$HOST_HAS_OCL_SDK" -eq 1 ]; then
      ocl_args=(
        -DGGML_OPENCL=ON
        -DGGML_OPENCL_EMBED_KERNELS=ON
        -DGGML_OPENCL_USE_ADRENO_KERNELS=ON
        -DGGML_OPENCL_USE_ADRENO_BIN_KERNELS=ON
        -DGGML_OPENCL_ADRENO_BIN_KERNELS_FETCH=ON
        -DOpenCL_INCLUDE_DIR=/tmp/ocl-sdk/include
        -DOpenCL_LIBRARY=/tmp/ocl-sdk/lib/libOpenCL.a
      )
    fi
    rm -rf "$build_dir"
    cmake -S /tmp/native-build/llamacpp -B "$build_dir" -G Ninja \
      -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
      -DANDROID_ABI=arm64-v8a \
      -DANDROID_PLATFORM=android-28 \
      -DANDROID_STL=c++_static \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_FLAGS="-O3 ${arch_flags}" \
      -DCMAKE_CXX_FLAGS="-O3 ${arch_flags}" \
      -DCMAKE_EXE_LINKER_FLAGS="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384" \
      -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
      -DBUILD_SHARED_LIBS=OFF \
      -DGGML_STATIC=ON \
      -DGGML_CPU_KLEIDIAI="$kleidi_flag" \
      -DGGML_VULKAN=ON \
      -DGGML_VULKAN_COOPMAT="$vk_coopmat_flag" \
      -DGGML_VULKAN_COOPMAT2=OFF \
      -DVulkan_GLSLC_EXECUTABLE="$GLSLC_BIN" \
      -DVulkan_LIBRARY="$VK_NDK_LIB" \
      -DVulkan_INCLUDE_DIR="$VK_INC_DIR" \
      -DSPIRV-Headers_DIR="$SPIRV_DIR" \
      -DGGML_VULKAN_SHADERS_GEN_TOOLCHAIN=/tmp/host-toolchain.cmake \
      "${ocl_args[@]}" \
      -DGGML_OPENMP="$LLAMA_ENABLE_OPENMP" \
      -DGGML_NATIVE=OFF \
      -DGGML_LLAMAFILE="$llamafile_flag" \
      -DLLAMA_OPENSSL=OFF \
      -DLLAMA_CURL=OFF \
      -DLLAMA_BUILD_TESTS=OFF \
      -DLLAMA_BUILD_EXAMPLES=OFF \
      -DLLAMA_BUILD_TOOLS=ON \
      -DLLAMA_BUILD_SERVER=ON
  }
  try_host_llama_build() {
    local build_dir="$1"
    local arch_flags="$2"
    local kleidi_flag="$3"
    local llamafile_flag="$4"
    local vk_coopmat_flag="$5"
    local ocl_flag="$6"
    echo "=== Attempting NDK host llama-server ($build_dir): arch='$arch_flags' KLEIDIAI=$kleidi_flag LLAMAFILE=$llamafile_flag VK_COOPMAT=$vk_coopmat_flag OCL=$ocl_flag OPENMP=$LLAMA_ENABLE_OPENMP ==="
    if configure_host_llama "$build_dir" "$arch_flags" "$kleidi_flag" "$llamafile_flag" "$vk_coopmat_flag" "$ocl_flag" \
      && cmake --build "$build_dir" --target llama-server -j"$(nproc)"; then
      HOST_OK_VK_COOPMAT="$vk_coopmat_flag"
      HOST_OK_OCL="$ocl_flag"
      return 0
    fi
    return 1
  }
  build_host_llama_with_fallbacks() {
    local build_dir="$1"
    local arch_flags="$2"
    local init_vk_coopmat="$3"
    local init_ocl="$4"
    if try_host_llama_build "$build_dir" "$arch_flags" ON ON "$init_vk_coopmat" "$init_ocl"; then
      return 0
    fi
    if [ "$init_vk_coopmat" = "ON" ]; then
      echo "Fallback ($build_dir): retrying with GGML_VULKAN_COOPMAT=OFF (in case glslc lacks cooperative matrix support)..."
      if try_host_llama_build "$build_dir" "$arch_flags" ON ON OFF "$init_ocl"; then
        return 0
      fi
    fi
    echo "Fallback ($build_dir): retrying with GGML_CPU_KLEIDIAI=OFF..."
    if try_host_llama_build "$build_dir" "$arch_flags" OFF ON "$init_vk_coopmat" "$init_ocl"; then
      return 0
    fi
    echo "Fallback ($build_dir): retrying with GGML_LLAMAFILE=OFF..."
    if try_host_llama_build "$build_dir" "$arch_flags" ON OFF "$init_vk_coopmat" "$init_ocl"; then
      return 0
    fi
    echo "Fallback ($build_dir): retrying safe baseline flags (KLEIDIAI=OFF LLAMAFILE=OFF VK_COOPMAT=OFF OCL=$init_ocl)..."
    if try_host_llama_build "$build_dir" "$arch_flags" OFF OFF OFF "$init_ocl"; then
      return 0
    fi
    if [ "$init_ocl" = "ON" ]; then
      echo "Fallback ($build_dir): retrying with GGML_OPENCL=OFF (preserving KleidiAI/Llamafile/COOPMAT)..."
      if try_host_llama_build "$build_dir" "$arch_flags" ON ON "$init_vk_coopmat" OFF; then
        return 0
      fi
      echo "Fallback ($build_dir): retrying minimal safe baseline (KLEIDIAI=OFF LLAMAFILE=OFF VK_COOPMAT=OFF OCL=OFF)..."
      if try_host_llama_build "$build_dir" "$arch_flags" OFF OFF OFF OFF; then
        return 0
      fi
    fi
    return 1
  }
  HOST_INIT_OCL="OFF"
  if [ "$HOST_HAS_OCL_SDK" -eq 1 ]; then
    HOST_INIT_OCL="ON"
  fi
  HOST_OK_VK_COOPMAT="$LLAMA_VK_COOPMAT"
  HOST_OK_OCL="$HOST_INIT_OCL"
  # Baseline arm64-v8a binary MUST stay on armv8.2-a+fp16+dotprod (never force +i8mm globally) to prevent SIGILL on older ARMv8.2 devices.
  build_host_llama_with_fallbacks /tmp/native-build/llamacpp/build "-march=armv8.2-a+fp16+dotprod" "$LLAMA_VK_COOPMAT" "$HOST_INIT_OCL"
  LLAMA_BIN=$(find /tmp/native-build/llamacpp/build/bin -maxdepth 2 -type f -name "llama-server" | head -n 1)
  cp "$LLAMA_BIN" "$OUT_DIR"/libllama_server.so
  if [ "${BUILD_I8MM_VARIANT:-1}" = "1" ]; then
    if build_host_llama_with_fallbacks /tmp/native-build/llamacpp/build-i8mm "-march=armv8.2-a+fp16+dotprod+i8mm" "$HOST_OK_VK_COOPMAT" "$HOST_OK_OCL"; then
      LLAMA_I8MM_BIN=$(find /tmp/native-build/llamacpp/build-i8mm/bin -maxdepth 2 -type f -name "llama-server" 2>/dev/null | head -n 1 || true)
      if [ -n "$LLAMA_I8MM_BIN" ] && [ -f "$LLAMA_I8MM_BIN" ]; then
        cp "$LLAMA_I8MM_BIN" "$OUT_DIR"/libllama_server_i8mm.so
        echo "Staged runtime-dispatched +i8mm binary: libllama_server_i8mm.so"
      fi
    else
      echo "Optional +i8mm host NDK variant build failed (non-fatal)"
    fi
  fi
fi

# Stage optional Qualcomm Adreno A8X OpenCL binary kernel library (dlopen-loaded) only when 16KB-page aligned
ADRENO_KERN_SO=$(find "$LLAMA_BUILD_DIR" -maxdepth 3 -type f -name "libadreno-opencl-kernels.so" | head -n 1 || true)
if [ -n "$ADRENO_KERN_SO" ] && [ -f "$ADRENO_KERN_SO" ]; then
  if readelf -lW "$ADRENO_KERN_SO" 2>/dev/null | grep "LOAD" | awk '{print $NF}' | grep -qE '^0x(4000|8000|[1-9a-f][0-9a-f]{4,})$'; then
    cp -f "$ADRENO_KERN_SO" "$OUT_DIR"/libadreno-opencl-kernels.so
    echo "Staged 16KB-aligned libadreno-opencl-kernels.so for Adreno A8X OpenCL acceleration"
  else
    echo "Skipping libadreno-opencl-kernels.so (PT_LOAD alignment < 16KB); builtin Adreno A8X dp4a kernels remain active"
  fi
fi

STRIP_BIN=$(find "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt" -name llvm-strip | head -n 1)
if [ -n "$STRIP_BIN" ]; then
  for LLAMA_SO in "$OUT_DIR"/libllama_server*.so; do
    [ -f "$LLAMA_SO" ] && "$STRIP_BIN" "$LLAMA_SO" || true
  done
fi
echo "=== Verifying llama.cpp static ELF dynamic links & 16KB page alignment ==="
for LLAMA_SO in "$OUT_DIR"/libllama_server*.so; do
  [ -f "$LLAMA_SO" ] || continue
  readelf -d "$LLAMA_SO" | grep NEEDED || true
  readelf -lW "$LLAMA_SO" | grep -E "LOAD|GNU_RELRO" || true
  readelf -d "$LLAMA_SO" | grep -q "libvulkan.so"
  if readelf -d "$LLAMA_SO" | grep -qE "libc\+\+_shared\.so|libOpenCL\.so"; then
    echo "ERROR: $(basename "$LLAMA_SO") unexpectedly depends on libc++_shared.so or libOpenCL.so"
    exit 1
  fi
  if [ "${LLAMA_ENABLE_OPENMP:-OFF}" != "ON" ] && readelf -d "$LLAMA_SO" | grep -q "libomp\.so"; then
    echo "ERROR: $(basename "$LLAMA_SO") unexpectedly depends on libomp.so"
    exit 1
  fi
done
ls -lh "$OUT_DIR"/
python3 - "$OUT_DIR" << 'PY_ALIGN'
import glob, os, struct, sys
out_dir = sys.argv[1]
checked = 0
for path in sorted(glob.glob(os.path.join(out_dir, "*.so"))):
    name = os.path.basename(path)
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2:
        if "libggml-htp" in name:
            continue
        raise SystemExit(f"ERROR: {name} is not ELF64")
    e_machine = struct.unpack_from("<H", data, 18)[0]
    if e_machine != 183:  # AArch64 only; skip Hexagon DSP ELFs
        continue
    e_phoff, = struct.unpack_from("<Q", data, 32)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    aligns = [
        struct.unpack_from("<Q", data, e_phoff + i * e_phentsize + 48)[0]
        for i in range(e_phnum)
        if struct.unpack_from("<I", data, e_phoff + i * e_phentsize)[0] == 1
    ]
    bad = [hex(a) for a in aligns if a < 0x4000]
    if not aligns or bad:
        raise SystemExit(f"ERROR: {name} PT_LOAD align < 0x4000: {bad} (all={[hex(a) for a in aligns]})")
    print(f"OK 16KB ELF64 verified: {name} PT_LOAD p_align={[hex(a) for a in aligns]}")
    checked += 1
assert checked >= 1, f"No AArch64 ELF64 .so verified in {out_dir}"
PY_ALIGN
sudo rm -rf /tmp/native-build/llamacpp || true
df -h /
