// Small C library that runs batch.spv: N fuzzing sequences on the GPU, one call
// per dispatch. The caller writes calldata straight into gpu_in() and reads
// results from gpu_out(); both stay mapped for the life of the context. There
// are two In/Out pairs (parity 0 and 1), so the caller can fill one while the
// GPU works on the other.
#ifndef GPUEVM_H
#define GPUEVM_H
#include <stdint.h>

#define GPU_IN_STRIDE 18u     // words per thread: calldata (9, big-endian), size in bytes, value (8 limbs)
#define GPU_OUT_STRIDE 24u    // see batch.comp
#define GPU_STATE_STRIDE 129u // entries used, then 8 x (key, value), 8 words each
#define GPU_COV_WORDS 64u

#define GPU_MODE_RESET 0u
#define GPU_MODE_STEP 1u
#define GPU_MODE_SYNC 2u

typedef struct gpu_ctx gpu_ctx;

// NULL on error (message on stderr). max_n = largest batch the buffers hold.
gpu_ctx *gpu_open(const char *spv_path, uint32_t max_n);
void gpu_close(gpu_ctx *ctx);

uint32_t *gpu_in(gpu_ctx *ctx, uint32_t parity);
uint32_t *gpu_out(gpu_ctx *ctx, uint32_t parity);
uint32_t *gpu_state(gpu_ctx *ctx);
uint32_t *gpu_cov(gpu_ctx *ctx);
const char *gpu_device_name(gpu_ctx *ctx);

// Starts one dispatch over n threads with the In/Out pair `parity`; at most one
// dispatch is in flight, so gpu_wait before the next submit. GPU_MODE_RESET
// fixes n; the steps after it must use the same n. 0 on success.
int gpu_submit(gpu_ctx *ctx, uint32_t n, uint32_t mode, uint32_t parity);
int gpu_wait(gpu_ctx *ctx);
// gpu_submit with parity 0, then gpu_wait.
int gpu_run(gpu_ctx *ctx, uint32_t n, uint32_t mode);

#endif
