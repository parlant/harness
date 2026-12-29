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

/* One instance per invocation. Runtime and retained values live until the WASM
   store is dropped. No continuation is serialized or replayed. */
static JSRuntime *rt;
static JSContext *ctx;
static JSValue bridge, next_fn, reply_fn;
static unsigned jobs, unhandled;

static void rejection(JSContext *context, JSValueConst promise,
                      JSValueConst reason, JS_BOOL handled, void *opaque) {
    (void)context; (void)promise; (void)reason; (void)opaque;
    if (handled) { if (unhandled) unhandled--; }
    else unhandled++;
}

__attribute__((export_name("run")))
int run(uint32_t length) {
    if (length > REQUEST_LIMIT) return 1;
    request[length] = 0;
    rt = JS_NewRuntime();
    if (!rt) return 2;
    JS_SetMemoryLimit(rt, 32 * 1024 * 1024);
    JS_SetMaxStackSize(rt, 256 * 1024);
    JS_SetHostPromiseRejectionTracker(rt, rejection, NULL);
    ctx = JS_NewContextRaw(rt);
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
    bridge = JS_Call(ctx, wrapper, JS_UNDEFINED, 1, &arg);
    JS_FreeValue(ctx, arg);
    JS_FreeValue(ctx, wrapper);
    if (JS_IsException(bridge)) return 3;
    next_fn = JS_GetPropertyStr(ctx, bridge, "next");
    reply_fn = JS_GetPropertyStr(ctx, bridge, "reply");
    return 0;
}

__attribute__((export_name("reply")))
int reply(uint32_t length) {
    if (length > REQUEST_LIMIT) return 1;
    request[length] = 0;
    JSValue arg = JS_ParseJSON(ctx, request, length, "reply.json");
    if (JS_IsException(arg)) return 1;
    JSValue result = JS_Call(ctx, reply_fn, bridge, 1, &arg);
    JS_FreeValue(ctx, arg);
    if (JS_IsException(result)) return 3;
    JS_FreeValue(ctx, result);
    return 0;
}

/* 0 final output, 6 outgoing call, 7 waiting for host; other codes fail. */
__attribute__((export_name("step")))
int step(void) {
    while (JS_IsJobPending(rt)) {
        JSContext *job_ctx;
        if (++jobs > 10000) return 4;
        if (JS_ExecutePendingJob(rt, &job_ctx) < 0) return 3;
    }
    JSValue result = JS_Call(ctx, next_fn, bridge, 0, NULL);
    if (JS_IsException(result)) return 3;
    if (JS_IsUndefined(result)) return 7;
    if (JS_IsNull(result)) return 4;
    size_t size;
    const char *text = JS_ToCStringLen(ctx, &size, result);
    if (!text) return 3;
    if (size > OUTPUT_LIMIT) return 5;
    memcpy(output, text, size);
    output_length = (uint32_t)size;
    JS_FreeCString(ctx, text);
    JS_FreeValue(ctx, result);
    if (size >= 8 && memcmp(output, "{\"call\":", 8) == 0) return 6;
    if (unhandled) {
        const char *failure = "{\"ok\":false,\"error\":{\"code\":\"javascript_error\",\"message\":\"Code Mode javascript_error\"}}";
        output_length = (uint32_t)strlen(failure);
        memcpy(output, failure, output_length);
    }
    return 0;
}
