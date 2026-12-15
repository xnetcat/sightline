// Minimal C shim over the ONNX Runtime C API so Swift can run single-input float models.
#ifndef SL_ORT_H
#define SL_ORT_H
#include <stdint.h>
#include <stddef.h>

typedef struct SLSession SLSession;

/// Creates a CPU inference session. Returns NULL on failure and writes a message into `err`.
SLSession *sl_session_create(const char *model_path, int intra_threads, char *err, size_t err_len);
void sl_session_destroy(SLSession *s);

size_t sl_session_input_count(const SLSession *s);
size_t sl_session_output_count(const SLSession *s);
const char *sl_session_input_name(const SLSession *s, size_t i);
const char *sl_session_output_name(const SLSession *s, size_t i);

/// Runs the model with one float32 input tensor. Returns 0 on success.
/// Output tensors stay valid until the next run or destroy.
int sl_session_run(SLSession *s, const float *input, const int64_t *shape, size_t rank, char *err, size_t err_len);

/// Float data of output `i` from the last run (valid until the next run or destroy); `count` receives the
/// element count. Returns 0 on success; on failure (output missing, not float32, ONNX Runtime error) writes a
/// message into `err` and returns nonzero.
int sl_session_output_data(const SLSession *s, size_t i, const float **data, size_t *count, char *err, size_t err_len);
/// Shape of output `i` from the last run. Writes up to `max_rank` dims and the full rank into `rank`.
/// Returns 0 on success; nonzero with a message in `err` on failure.
int sl_session_output_shape(const SLSession *s, size_t i, int64_t *dims, size_t max_rank, size_t *rank,
                            char *err, size_t err_len);
#endif
