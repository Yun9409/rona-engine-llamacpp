# rona-engine-llamacpp

Prebuilt ARM64 Android native binaries and cross-compilation scripts for `llama.cpp` (`libllama_server.so` and `libggml-htp-v*.so` Hexagon DSP skeletons).

## Highlights
- Static 16KB-page-aligned ELF64 binary (`PT_LOAD.p_align >= 0x4000`).
- Snapdragon Hexagon NPU + Vulkan GPU + Adreno OpenCL + ARM64 CPU backends.
- FastRPC driver fallback paths and unbuffered crash signal logging.
