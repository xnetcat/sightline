#include "sl_ort.h"
#include "onnxruntime_c_api.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SL_MAX_IO 8

struct SLSession {
    const OrtApi *api;
    OrtEnv *env;
    OrtSession *session;
    OrtMemoryInfo *mem;
    OrtAllocator *alloc;
    size_t n_in, n_out;
    char *in_names[SL_MAX_IO];
    char *out_names[SL_MAX_IO];
    OrtValue *outputs[SL_MAX_IO];
};

static int sl_fail(const OrtApi *api, OrtStatus *st, char *err, size_t err_len) {
    if (!st) return 0;
    if (err && err_len) snprintf(err, err_len, "%s", api->GetErrorMessage(st));
    api->ReleaseStatus(st);
    return 1;
}

static void sl_release_outputs(SLSession *s) {
    for (size_t i = 0; i < SL_MAX_IO; i++) {
        if (s->outputs[i]) { s->api->ReleaseValue(s->outputs[i]); s->outputs[i] = NULL; }
    }
}

SLSession *sl_session_create(const char *model_path, int intra_threads, char *err, size_t err_len) {
    const OrtApi *api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!api) { if (err && err_len) snprintf(err, err_len, "ONNX Runtime API version mismatch"); return NULL; }
    SLSession *s = calloc(1, sizeof(SLSession));
    if (!s) { if (err && err_len) snprintf(err, err_len, "out of memory"); return NULL; }
    s->api = api;
    OrtSessionOptions *opts = NULL;
    if (sl_fail(api, api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "sightline", &s->env), err, err_len)) goto fail;
    if (sl_fail(api, api->CreateSessionOptions(&opts), err, err_len)) goto fail;
    if (sl_fail(api, api->SetIntraOpNumThreads(opts, intra_threads > 0 ? intra_threads : 2), err, err_len)) goto fail;
    if (sl_fail(api, api->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL), err, err_len)) goto fail;
    if (sl_fail(api, api->CreateSession(s->env, model_path, opts, &s->session), err, err_len)) goto fail;
    api->ReleaseSessionOptions(opts); opts = NULL;
    if (sl_fail(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &s->mem), err, err_len)) goto fail;
    if (sl_fail(api, api->GetAllocatorWithDefaultOptions(&s->alloc), err, err_len)) goto fail;
    if (sl_fail(api, api->SessionGetInputCount(s->session, &s->n_in), err, err_len)) goto fail;
    if (sl_fail(api, api->SessionGetOutputCount(s->session, &s->n_out), err, err_len)) goto fail;
    if (s->n_in > SL_MAX_IO || s->n_out > SL_MAX_IO) { if (err && err_len) snprintf(err, err_len, "too many model inputs/outputs"); goto fail; }
    for (size_t i = 0; i < s->n_in; i++) {
        char *n = NULL;
        if (sl_fail(api, api->SessionGetInputName(s->session, i, s->alloc, &n), err, err_len)) goto fail;
        s->in_names[i] = strdup(n);
        if (sl_fail(api, api->AllocatorFree(s->alloc, n), err, err_len) || !s->in_names[i]) goto fail_names;
    }
    for (size_t i = 0; i < s->n_out; i++) {
        char *n = NULL;
        if (sl_fail(api, api->SessionGetOutputName(s->session, i, s->alloc, &n), err, err_len)) goto fail;
        s->out_names[i] = strdup(n);
        if (sl_fail(api, api->AllocatorFree(s->alloc, n), err, err_len) || !s->out_names[i]) goto fail_names;
    }
    return s;
fail_names:
    if (err && err_len && !err[0]) snprintf(err, err_len, "out of memory");
fail:
    if (opts) api->ReleaseSessionOptions(opts);
    sl_session_destroy(s);
    return NULL;
}

void sl_session_destroy(SLSession *s) {
    if (!s) return;
    sl_release_outputs(s);
    for (size_t i = 0; i < SL_MAX_IO; i++) { free(s->in_names[i]); free(s->out_names[i]); }
    if (s->mem) s->api->ReleaseMemoryInfo(s->mem);
    if (s->session) s->api->ReleaseSession(s->session);
    if (s->env) s->api->ReleaseEnv(s->env);
    free(s);
}

size_t sl_session_input_count(const SLSession *s) { return s->n_in; }
size_t sl_session_output_count(const SLSession *s) { return s->n_out; }
const char *sl_session_input_name(const SLSession *s, size_t i) { return i < s->n_in ? s->in_names[i] : NULL; }
const char *sl_session_output_name(const SLSession *s, size_t i) { return i < s->n_out ? s->out_names[i] : NULL; }

int sl_session_run(SLSession *s, const float *input, const int64_t *shape, size_t rank, char *err, size_t err_len) {
    const OrtApi *api = s->api;
    sl_release_outputs(s);
    size_t count = 1;
    for (size_t i = 0; i < rank; i++) count *= (size_t)shape[i];
    OrtValue *in = NULL;
    if (sl_fail(api, api->CreateTensorWithDataAsOrtValue(s->mem, (void *)input, count * sizeof(float), shape, rank,
                                                         ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in), err, err_len)) return 1;
    const OrtValue *ins[1] = { in };
    OrtStatus *st = api->Run(s->session, NULL, (const char *const *)s->in_names, ins, 1,
                             (const char *const *)s->out_names, s->n_out, s->outputs);
    api->ReleaseValue(in);
    return sl_fail(api, st, err, err_len);
}

int sl_session_output_data(const SLSession *s, size_t i, const float **data, size_t *count, char *err, size_t err_len) {
    if (data) *data = NULL;
    if (count) *count = 0;
    if (i >= s->n_out || !s->outputs[i]) {
        if (err && err_len) snprintf(err, err_len, "output %zu was not produced", i);
        return 1;
    }
    const OrtApi *api = s->api;
    OrtTensorTypeAndShapeInfo *info = NULL;
    if (sl_fail(api, api->GetTensorTypeAndShape(s->outputs[i], &info), err, err_len)) return 1;
    ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    size_t n = 0;
    int failed = sl_fail(api, api->GetTensorElementType(info, &type), err, err_len)
        || sl_fail(api, api->GetTensorShapeElementCount(info, &n), err, err_len);
    api->ReleaseTensorTypeAndShapeInfo(info);
    if (failed) return 1;
    if (type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
        if (err && err_len) snprintf(err, err_len, "output %zu is not float32 (element type %d)", i, (int)type);
        return 1;
    }
    float *p = NULL;
    if (sl_fail(api, api->GetTensorMutableData(s->outputs[i], (void **)&p), err, err_len)) return 1;
    if (!p && n > 0) {
        if (err && err_len) snprintf(err, err_len, "output %zu has no data", i);
        return 1;
    }
    if (data) *data = p;
    if (count) *count = n;
    return 0;
}

int sl_session_output_shape(const SLSession *s, size_t i, int64_t *dims, size_t max_rank, size_t *rank_out,
                            char *err, size_t err_len) {
    if (rank_out) *rank_out = 0;
    if (i >= s->n_out || !s->outputs[i]) {
        if (err && err_len) snprintf(err, err_len, "output %zu was not produced", i);
        return 1;
    }
    const OrtApi *api = s->api;
    OrtTensorTypeAndShapeInfo *info = NULL;
    if (sl_fail(api, api->GetTensorTypeAndShape(s->outputs[i], &info), err, err_len)) return 1;
    size_t rank = 0;
    int64_t tmp[16] = {0};
    int failed = sl_fail(api, api->GetDimensionsCount(info, &rank), err, err_len);
    if (!failed && rank > 16) {
        if (err && err_len) snprintf(err, err_len, "output %zu has rank %zu (at most 16 supported)", i, rank);
        failed = 1;
    }
    if (!failed) failed = sl_fail(api, api->GetDimensions(info, tmp, rank), err, err_len);
    api->ReleaseTensorTypeAndShapeInfo(info);
    if (failed) return 1;
    if (dims) for (size_t k = 0; k < rank && k < max_rank; k++) dims[k] = tmp[k];
    if (rank_out) *rank_out = rank;
    return 0;
}
