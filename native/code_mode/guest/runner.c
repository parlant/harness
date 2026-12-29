/* Trusted, source-built interpreter adapter. No quickjs-libc/std/os modules. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include "quickjs.h"
#include "bootstrap.h"

#define REQUEST_LIMIT 1048576
#define OUTPUT_LIMIT 1048575
static char request[REQUEST_LIMIT + 1];
static char output[OUTPUT_LIMIT + 1];
static uint32_t output_length;

/* QuickJS seeds Math.random during context creation. Never read a host clock. */
int gettimeofday(struct timeval *tv, void *tz) {
    (void)tz;
    tv->tv_sec = 0;
    tv->tv_usec = 1;
    return 0;
}

__attribute__((export_name("request_ptr")))
uint32_t request_ptr(void) { return (uint32_t)(uintptr_t)request; }
__attribute__((export_name("output_ptr")))
uint32_t output_ptr(void) { return (uint32_t)(uintptr_t)output; }
__attribute__((export_name("output_len")))
uint32_t output_len(void) { return output_length; }

/* One instance per request. Runtime/values are reclaimed with the WASM store,
   including failure paths. Never free a partially initialized JS runtime. */
__attribute__((export_name("run")))
int run(uint32_t length) {
    if (length > REQUEST_LIMIT) return 1;
    request[length] = 0;
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) return 2;
    JS_SetMemoryLimit(rt, 32 * 1024 * 1024);
    JS_SetMaxStackSize(rt, 256 * 1024);
    JSContext *ctx = JS_NewContextRaw(rt);
    if (!ctx) return 2;
    if (JS_AddIntrinsicBaseObjects(ctx) || JS_AddIntrinsicEval(ctx) ||
        JS_AddIntrinsicStringNormalize(ctx) || JS_AddIntrinsicRegExp(ctx) ||
        JS_AddIntrinsicJSON(ctx) || JS_AddIntrinsicProxy(ctx) ||
        JS_AddIntrinsicMapSet(ctx) || JS_AddIntrinsicTypedArrays(ctx) ||
        JS_AddIntrinsicPromise(ctx)) return 2;
    JSValue wrapper = JS_Eval(ctx, (const char *)bootstrap, sizeof(bootstrap) - 1,
                             "bootstrap.js", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(wrapper)) return 2;
    JSValue arg = JS_ParseJSON(ctx, request, length, "request.json");
    if (JS_IsException(arg)) return 1;
    JSValue promise = JS_Call(ctx, wrapper, JS_UNDEFINED, 1, &arg);
    if (JS_IsException(promise)) return 3;
    unsigned jobs = 0;
    while (JS_PromiseState(ctx, promise) == JS_PROMISE_PENDING) {
        JSContext *job_ctx;
        if (++jobs > 10000) return 4;
        int status = JS_ExecutePendingJob(rt, &job_ctx);
        if (status < 0) return 3;
        if (status == 0) return 4; /* unresolved promise: there is no I/O loop */
    }
    if (JS_PromiseState(ctx, promise) != JS_PROMISE_FULFILLED) return 3;
    JSValue result = JS_PromiseResult(ctx, promise);
    size_t size;
    const char *text = JS_ToCStringLen(ctx, &size, result);
    if (!text) return 3;
    if (size > OUTPUT_LIMIT) return 5;
    memcpy(output, text, size);
    output_length = (uint32_t)size;
    return 0;
}
