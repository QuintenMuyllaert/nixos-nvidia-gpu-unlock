/* gpumma - cuBLAS tensor-core throughput probe.
 *
 * Measures dense GEMM throughput per data type, an LLM-prefill-shaped
 * workload, and device memory copy bandwidth, then prints JSON lines so
 * gpu-bench / gpu-compare can diff a "stock" run against an "unlocked" run.
 *
 * FP32 GEMM and memory bandwidth are controls: nvidia-gpu-unlock does not touch
 * them. If they move by more than a few percent between two runs, the
 * machine was not in the same state (clocks, power limit, background load)
 * and the comparison is not trustworthy.
 *
 * SPDX-License-Identifier: MIT
 */

#include <cublas_v2.h>
#include <cuda_runtime.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#define CUDA_CHECK(expr)                                     \
  do {                                                       \
    cudaError_t err__ = (expr);                              \
    if (err__ != cudaSuccess) {                              \
      std::fprintf(stderr, "CUDA failure at %s:%d: %s\n",   \
                   __FILE__, __LINE__, cudaGetErrorString(err__)); \
      if (err__ == cudaErrorMemoryAllocation) {              \
        std::fprintf(stderr,                                 \
          "hint: the card is saturated. Stop the job using it " \
          "and run nvidia-smi to confirm free memory.\n");   \
      }                                                      \
      std::exit(2);                                          \
    }                                                        \
  } while (0)

#define CUBLAS_CHECK(expr)                                   \
  do {                                                       \
    cublasStatus_t st__ = (expr);                            \
    if (st__ != CUBLAS_STATUS_SUCCESS) {                     \
      std::fprintf(stderr, "cuBLAS failure at %s:%d: status=%d\n", \
                   __FILE__, __LINE__, (int)st__);          \
      std::exit(3);                                          \
    }                                                        \
  } while (0)

struct GemmType {
  const char *name;
  cudaDataType_t ab;
  cudaDataType_t c;
  cublasComputeType_t compute;
  size_t ab_bytes;
  size_t c_bytes;
  bool is_int;
};

/* bf16 / fp16 / tf32 are the types the tensor-core cap sits on.
 * fp32 is the control. int8 is the already-full-speed reference. */
static const GemmType kGemmTypes[] = {
    {"bf16", CUDA_R_16BF, CUDA_R_16BF, CUBLAS_COMPUTE_32F, 2, 2, false},
    {"fp16", CUDA_R_16F, CUDA_R_16F, CUBLAS_COMPUTE_32F, 2, 2, false},
    {"tf32", CUDA_R_32F, CUDA_R_32F, CUBLAS_COMPUTE_32F_FAST_TF32, 4, 4, false},
    {"fp32", CUDA_R_32F, CUDA_R_32F, CUBLAS_COMPUTE_32F, 4, 4, false},
    {"int8", CUDA_R_8I, CUDA_R_32I, CUBLAS_COMPUTE_32I, 1, 4, true},
};

static uint64_t g_rng = 0x9e3779b97f4a7c15ULL;

static double uniform() {
  g_rng ^= g_rng << 13;
  g_rng ^= g_rng >> 7;
  g_rng ^= g_rng << 17;
  return (double)(g_rng >> 11) * (2.0 / 9007199254740991.0) - 1.0;
}

static uint16_t f32_to_bf16(float f) {
  uint32_t bits;
  std::memcpy(&bits, &f, sizeof bits);
  bits += 0x7fff + ((bits >> 16) & 1u);
  return (uint16_t)(bits >> 16);
}

static uint16_t f32_to_fp16(float f) {
  uint32_t bits;
  std::memcpy(&bits, &f, sizeof bits);
  uint16_t sign = (uint16_t)((bits >> 16) & 0x8000u);
  int32_t exp = (int32_t)((bits >> 23) & 0xffu) - 127 + 15;
  uint32_t frac = bits & 0x7fffffu;
  if (exp >= 0x1f) return (uint16_t)(sign | 0x7c00u);
  if (exp <= 0) {
    if (exp < -10) return sign;
    uint32_t m = frac | 0x800000u;
    uint32_t shift = (uint32_t)(14 - exp);
    uint32_t r = m >> shift;
    uint32_t rem = m & ((1u << shift) - 1u);
    uint32_t half = 1u << (shift - 1);
    if (rem > half || (rem == half && (r & 1u))) r += 1u;
    return (uint16_t)(sign | (r >> 13));
  }
  uint16_t r = (uint16_t)(frac >> 13);
  uint32_t rem = frac & 0x1fffu;
  if (rem > 0x1000u || (rem == 0x1000u && (r & 1u))) {
    r += 1;
    if (r == 0x400) {
      exp += 1;
      r = 0;
    }
  }
  if (exp >= 0x1f) return (uint16_t)(sign | 0x7c00u);
  return (uint16_t)(sign | ((uint16_t)exp << 10) | r);
}

/* Fill a device buffer with pseudo-random values in [-1, 1). All-zero
 * buffers make a power-limited card look faster than it is, so the data
 * has to be dense and non-trivial for the comparison to be honest. */
static void fill_random(void *dev, size_t count, size_t bytes_per_elem, int kind) {
  const size_t elems = 1u << 22;
  std::vector<uint8_t> host(elems * 4, 0);
  for (size_t off = 0; off < count; off += elems) {
    size_t n = std::min(elems, count - off);
    for (size_t i = 0; i < n; ++i) {
      double v = uniform();
      uint8_t *p = host.data() + i * bytes_per_elem;
      if (kind == 0) {  /* int8 */
        p[0] = (uint8_t)(int8_t)(int)(v * 100.0);
      } else if (kind == 1) {  /* bf16 */
        uint16_t h = f32_to_bf16((float)v);
        std::memcpy(p, &h, sizeof h);
      } else if (kind == 2) {  /* fp16 */
        uint16_t h = f32_to_fp16((float)v);
        std::memcpy(p, &h, sizeof h);
      } else {  /* fp32 */
        float f = (float)v;
        std::memcpy(p, &f, sizeof f);
      }
    }
    CUDA_CHECK(cudaMemcpy((char *)dev + off * bytes_per_elem, host.data(),
                          n * bytes_per_elem, cudaMemcpyHostToDevice));
  }
}

static int fill_kind(const GemmType &t) {
  if (t.is_int) return 0;
  if (t.ab_bytes == 4) return 3;
  return (t.ab == CUDA_R_16BF) ? 1 : 2;
}

static void gemm(cublasHandle_t h, const GemmType &t, int M, int N, int K,
                const void *A, const void *B, void *C) {
  float alphaf = 1.0f, betaf = 0.0f;
  int alphai = 1, betai = 0;
  const void *alpha = t.is_int ? (const void *)&alphai : (const void *)&alphaf;
  const void *beta = t.is_int ? (const void *)&betai : (const void *)&betaf;
  /* cuBLAS is column-major. Row-major C = A*B is the same as
   * C^T = B^T * A^T, so swap the operands and transpose nothing.
   * lda for B^T is N, ldb for A^T is K, ldc is N. */
  CUBLAS_CHECK(cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, M, K, alpha, B, t.ab, N,
                            A, t.ab, K, beta, C, t.c, N, t.compute, CUBLAS_GEMM_DEFAULT));
}

static double bench(cublasHandle_t h, const GemmType &t, int M, int N, int K,
                    const void *A, const void *B, void *C, int iters, int warmup) {
  for (int i = 0; i < warmup; ++i) gemm(h, t, M, N, K, A, B, C);
  CUDA_CHECK(cudaDeviceSynchronize());

  cudaEvent_t begin, end;
  CUDA_CHECK(cudaEventCreate(&begin));
  CUDA_CHECK(cudaEventCreate(&end));
  CUDA_CHECK(cudaEventRecord(begin));
  for (int i = 0; i < iters; ++i) gemm(h, t, M, N, K, A, B, C);
  CUDA_CHECK(cudaEventRecord(end));
  CUDA_CHECK(cudaEventSynchronize(end));

  float ms = 0.0f;
  CUDA_CHECK(cudaEventElapsedTime(&ms, begin, end));
  CUDA_CHECK(cudaEventDestroy(begin));
  CUDA_CHECK(cudaEventDestroy(end));
  return (double)ms / (double)iters;
}

static void emit_gemm(const GemmType &t, int n, int iters, double ms) {
  double flops = 2.0 * n * n * n;
  double tflops = flops / (ms * 1e-3) / 1e12;
  std::printf("{\"bench\":\"gemm\",\"dtype\":\"%s\",\"m\":%d,\"n\":%d,\"k\":%d,"
              "\"iters\":%d,\"ms\":%.4f,\"tflops\":%.3f}\n",
              t.name, n, n, n, iters, ms, tflops);
  std::fflush(stdout);
}

struct Shape {
  const char *name;
  int M, K, N;
};

/* Prefill-shaped workload: one Llama-3-8B-like transformer layer, repeated
 * `layers` times. Dense bf16/fp16/tf32 GEMMs with FP32 accumulation, which
 * is exactly the path the tensor-core cap sits on. Reports tokens/s so the
 * headline number is what a real LLM prefill would see. */
static void run_transformer(cublasHandle_t h, const GemmType &t, int seq,
                            int layers, int warmup_layers) {
  const int hidden = 4096, kv = 1024, ffn = 14336;
  std::vector<Shape> shapes = {
      {"q_proj", seq, hidden, hidden},
      {"k_proj", seq, hidden, kv},
      {"v_proj", seq, hidden, kv},
      {"attn_scores", seq, hidden, seq},
      {"attn_context", seq, seq, hidden},
      {"o_proj", seq, hidden, hidden},
      {"gate", seq, hidden, ffn},
      {"up", seq, hidden, ffn},
      {"down", seq, ffn, hidden},
  };

  std::vector<void *> A(shapes.size()), W(shapes.size()), C(shapes.size());
  double flops_per_layer = 0.0;
  for (size_t i = 0; i < shapes.size(); ++i) {
    const Shape &s = shapes[i];
    CUDA_CHECK(cudaMalloc(&A[i], (size_t)s.M * s.K * t.ab_bytes));
    CUDA_CHECK(cudaMalloc(&W[i], (size_t)s.K * s.N * t.ab_bytes));
    CUDA_CHECK(cudaMalloc(&C[i], (size_t)s.M * s.N * t.c_bytes));
    fill_random(A[i], (size_t)s.M * s.K, t.ab_bytes, fill_kind(t));
    fill_random(W[i], (size_t)s.K * s.N, t.ab_bytes, fill_kind(t));
    flops_per_layer += 2.0 * s.M * s.K * s.N;
  }

  for (int l = 0; l < warmup_layers; ++l)
    for (size_t i = 0; i < shapes.size(); ++i)
      gemm(h, t, shapes[i].M, shapes[i].N, shapes[i].K, A[i], W[i], C[i]);
  CUDA_CHECK(cudaDeviceSynchronize());

  cudaEvent_t begin, end;
  CUDA_CHECK(cudaEventCreate(&begin));
  CUDA_CHECK(cudaEventCreate(&end));
  CUDA_CHECK(cudaEventRecord(begin));
  for (int l = 0; l < layers; ++l)
    for (size_t i = 0; i < shapes.size(); ++i)
      gemm(h, t, shapes[i].M, shapes[i].N, shapes[i].K, A[i], W[i], C[i]);
  CUDA_CHECK(cudaEventRecord(end));
  CUDA_CHECK(cudaEventSynchronize(end));

  float ms = 0.0f;
  CUDA_CHECK(cudaEventElapsedTime(&ms, begin, end));
  CUDA_CHECK(cudaEventDestroy(begin));
  CUDA_CHECK(cudaEventDestroy(end));

  double sec = ms * 1e-3;
  std::printf("{\"bench\":\"xform\",\"dtype\":\"%s\",\"seq\":%d,\"layers\":%d,"
              "\"ms\":%.4f,\"tflops\":%.3f,\"tokens_per_s\":%.2f}\n",
              t.name, seq, layers, ms, (flops_per_layer * layers) / sec / 1e12,
              (double)seq / sec);
  std::fflush(stdout);

  for (size_t i = 0; i < shapes.size(); ++i) {
    CUDA_CHECK(cudaFree(A[i]));
    CUDA_CHECK(cudaFree(W[i]));
    CUDA_CHECK(cudaFree(C[i]));
  }
}

/* Control probe: memory copy bandwidth, which nvidia-gpu-unlock does not touch. */
static void run_mem(int MiB, int iters, int warmup) {
  size_t bytes = (size_t)MiB * 1024u * 1024u;
  void *src = nullptr, *dst = nullptr;
  CUDA_CHECK(cudaMalloc(&src, bytes));
  CUDA_CHECK(cudaMalloc(&dst, bytes));
  fill_random(src, bytes / 4, 4, 3);

  for (int i = 0; i < warmup; ++i)
    CUDA_CHECK(cudaMemcpy(dst, src, bytes, cudaMemcpyDeviceToDevice));
  CUDA_CHECK(cudaDeviceSynchronize());

  cudaEvent_t begin, end;
  CUDA_CHECK(cudaEventCreate(&begin));
  CUDA_CHECK(cudaEventCreate(&end));
  CUDA_CHECK(cudaEventRecord(begin));
  for (int i = 0; i < iters; ++i)
    CUDA_CHECK(cudaMemcpy(dst, src, bytes, cudaMemcpyDeviceToDevice));
  CUDA_CHECK(cudaEventRecord(end));
  CUDA_CHECK(cudaEventSynchronize(end));

  float ms = 0.0f;
  CUDA_CHECK(cudaEventElapsedTime(&ms, begin, end));
  CUDA_CHECK(cudaEventDestroy(begin));
  CUDA_CHECK(cudaEventDestroy(end));

  double per = (double)ms / (double)iters;
  std::printf("{\"bench\":\"mem\",\"dtype\":\"copy\",\"mib\":%d,\"iters\":%d,"
              "\"ms\":%.4f,\"gbytes_per_s\":%.2f}\n",
              MiB, iters, per, (double)bytes / (per * 1e-3) / 1e9);
  std::fflush(stdout);

  CUDA_CHECK(cudaFree(src));
  CUDA_CHECK(cudaFree(dst));
}

static void emit_meta(int gpu) {
  cudaDeviceProp prop;
  CUDA_CHECK(cudaGetDeviceProperties(&prop, gpu));
  int driver = 0, runtime = 0, cublas_ver = 0;
  cudaDriverGetVersion(&driver);
  cudaRuntimeGetVersion(&runtime);
  cublasGetVersion_v2(nullptr, &cublas_ver);

  /* prop.uuid is cudaUUID_t = struct CUuuid_st { char bytes[16]; }, NOT a
   * string. Passing a struct through varargs is undefined behaviour, and
   * printf reads the 16 struct bytes as a pointer, which segfaults. Format
   * the bytes as nvidia-smi's GPU-<hex> form. */
  const unsigned char *u = (const unsigned char *)prop.uuid.bytes;
  char uuid[48];
  std::snprintf(uuid, sizeof uuid,
                "GPU-%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
                u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7],
                u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]);

  char pci[32] = "unknown";
  if (cudaDeviceGetPCIBusId(pci, sizeof pci, gpu) != cudaSuccess) {
    std::strcpy(pci, "unknown");
  }

  std::printf("{\"bench\":\"meta\",\"gpu\":%d,\"name\":\"%s\",\"cc\":\"%d.%d\","
              "\"uuid\":\"%s\",\"pci\":\"%s\",\"driver\":%d,\"runtime\":%d,\"cublas\":%d,"
              "\"sm_count\":%d,\"mem_mib\":%.0f}\n",
              gpu, prop.name, prop.major, prop.minor, uuid, pci, driver, runtime,
              cublas_ver, prop.multiProcessorCount, prop.totalGlobalMem / 1048576.0);
  std::fflush(stdout);
}

static std::vector<int> parse_sizes(const char *s) {
  std::vector<int> out;
  const char *p = s;
  while (p && *p) {
    out.push_back(std::atoi(p));
    const char *comma = std::strchr(p, ',');
    if (!comma) break;
    p = comma + 1;
  }
  return out;
}

static std::vector<const GemmType *> pick_types(const char *csv) {
  std::vector<const GemmType *> out;
  if (std::strcmp(csv, "all") == 0) {
    for (const GemmType &t : kGemmTypes) out.push_back(&t);
    return out;
  }
  const char *p = csv;
  while (p && *p) {
    const char *comma = std::strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : std::strlen(p);
    bool found = false;
    for (const GemmType &t : kGemmTypes) {
      if (std::strlen(t.name) == len && std::strncmp(t.name, p, len) == 0) {
        out.push_back(&t);
        found = true;
        break;
      }
    }
    if (!found) {
      std::fprintf(stderr, "unknown dtype '%.*s'\n", (int)len, p);
      std::exit(4);
    }
    if (!comma) break;
    p = comma + 1;
  }
  return out;
}

static void usage() {
  std::fprintf(stderr,
      "usage: gpumma [--mode=all,meta,mem,gemm,xform] [--dtypes=all|bf16,fp16,tf32,fp32,int8]\n"
      "             [--sizes=4096,8192,12288,16384] [--seq=2048] [--layers=32]\n"
      "             [--iters=20] [--warmup=2] [--mem-mib=512] [--gpu=0] [--seed=N]\n"
      "mode=meta prints only the device metadata, no GPU work.\n"
      "JSON lines go to stdout. Nothing is written to disk.\n");
}

static bool valid_mode(const std::string &m) {
  return m == "all" || m == "meta" || m == "mem" || m == "gemm" || m == "xform";
}

int main(int argc, char **argv) {
  std::string mode = "all";
  std::string dtypes = "all";
  std::string sizes = "4096,8192,12288,16384";
  int seq = 2048, layers = 32, iters = 20, warmup = 2, mem_mib = 512, gpu = 0;

  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    if (a == "--help" || a == "-h") {
      usage();
      return 0;
    }
    size_t eq = a.find('=');
    std::string key = (eq == std::string::npos) ? a : a.substr(0, eq);
    std::string val = (eq == std::string::npos) ? "" : a.substr(eq + 1);
    if (key == "--mode") mode = val;
    else if (key == "--dtypes") dtypes = val;
    else if (key == "--sizes") sizes = val;
    else if (key == "--seq") seq = std::atoi(val.c_str());
    else if (key == "--layers") layers = std::atoi(val.c_str());
    else if (key == "--iters") iters = std::atoi(val.c_str());
    else if (key == "--warmup") warmup = std::atoi(val.c_str());
    else if (key == "--mem-mib") mem_mib = std::atoi(val.c_str());
    else if (key == "--gpu") gpu = std::atoi(val.c_str());
    else if (key == "--seed") g_rng = (uint64_t)std::strtoull(val.c_str(), nullptr, 10) | 1u;
    else {
      std::fprintf(stderr, "unknown argument: %s\n", a.c_str());
      usage();
      return 4;
    }
  }

  if (iters < 1) iters = 1;
  if (warmup < 0) warmup = 0;

  if (!valid_mode(mode)) {
    std::fprintf(stderr, "unknown mode '%s'\n", mode.c_str());
    usage();
    return 4;
  }

  CUDA_CHECK(cudaSetDevice(gpu));

  cublasHandle_t handle;
  CUBLAS_CHECK(cublasCreate(&handle));
  /* Keep TF32 off for the plain FP32 control. Without this, cublas may
   * silently use TF32 for FP32 GEMMs and the control stops being a control. */
  CUBLAS_CHECK(cublasSetMathMode(handle, CUBLAS_MATH_DISALLOW_REDUCED_PRECISION_REDUCTION));

  emit_meta(gpu);

  std::vector<const GemmType *> types = pick_types(dtypes.c_str());
  std::vector<int> size_list = parse_sizes(sizes.c_str());

  auto wants = [&](const char *name) { return mode == "all" || mode == name; };

  if (wants("mem")) run_mem(mem_mib, iters, warmup);

  if (wants("gemm")) {
    for (const GemmType *t : types) {
      for (int n : size_list) {
        size_t ab_count = (size_t)n * (size_t)n;
        void *A = nullptr, *B = nullptr, *C = nullptr;
        CUDA_CHECK(cudaMalloc(&A, ab_count * t->ab_bytes));
        CUDA_CHECK(cudaMalloc(&B, ab_count * t->ab_bytes));
        CUDA_CHECK(cudaMalloc(&C, (size_t)n * (size_t)n * t->c_bytes));
        fill_random(A, ab_count, t->ab_bytes, fill_kind(*t));
        fill_random(B, ab_count, t->ab_bytes, fill_kind(*t));
        double ms = bench(handle, *t, n, n, n, A, B, C, iters, warmup);
        emit_gemm(*t, n, iters, ms);
        CUDA_CHECK(cudaFree(A));
        CUDA_CHECK(cudaFree(B));
        CUDA_CHECK(cudaFree(C));
      }
    }
  }

  if (wants("xform")) {
    for (const GemmType *t : types) run_transformer(handle, *t, seq, layers, warmup);
  }

  CUBLAS_CHECK(cublasDestroy(handle));
  CUDA_CHECK(cudaDeviceSynchronize());
  return 0;
}
