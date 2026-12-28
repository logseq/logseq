#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <time.h>
#include "quickjs.h"

static void finalize(value handle) {
    JSContext *ctx = *(JSContext **)Data_custom_val(handle);
    if (ctx) {
        JSRuntime *rt = JS_GetRuntime(ctx);
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
    }
}

static struct custom_operations sci_ops = {
    .identifier = "logseq.query.sci",
    .finalize = finalize,
    .compare = custom_compare_default,
    .hash = custom_hash_default,
    .serialize = custom_serialize_default,
    .deserialize = custom_deserialize_default,
    .compare_ext = custom_compare_ext_default,
    .fixed_length = custom_fixed_length_default
};

static value copy_string(JSContext *ctx, JSValue v) {
    CAMLparam0();
    CAMLlocal1(out);
    size_t len;
    const char *text = JS_ToCStringLen(ctx, &len, v);
    JS_FreeValue(ctx, v);
    if (!text) caml_failwith("Could not read SCI result");
    out = caml_alloc_initialized_string(len, text);
    JS_FreeCString(ctx, text);
    CAMLreturn(out);
}

static void raise_js(JSContext *ctx) {
    JSValue ex = JS_GetException(ctx);
    JSValue msg = JS_GetPropertyStr(ctx, ex, "message");
    JS_FreeValue(ctx, ex);
    caml_failwith_value(copy_string(ctx, msg));
}

CAMLprim value logseq_sci_create(value source) {
    CAMLparam1(source);
    CAMLlocal1(handle);
    handle = caml_alloc_custom(&sci_ops, sizeof(JSContext *), 0, 1);
    *(JSContext **)Data_custom_val(handle) = NULL;
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) caml_raise_out_of_memory();
    JS_SetMemoryLimit(rt, 128 * 1024 * 1024);
    JS_SetMaxStackSize(rt, 2 * 1024 * 1024);
    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) {
        JS_FreeRuntime(rt);
        caml_raise_out_of_memory();
    }
    *(JSContext **)Data_custom_val(handle) = ctx;
    JSValue result = JS_Eval(ctx, String_val(source), caml_string_length(source),
                             "query_sci.js", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(result)) raise_js(ctx);
    JS_FreeValue(ctx, result);
    CAMLreturn(handle);
}

static JSValue lookup_attr(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args) {
    CAMLparam0();
    CAMLlocal2(attr, result);
    value *lookup = JS_GetContextOpaque(ctx);
    int64_t eid;
    if (!lookup || argc != 2 || JS_ToInt64(ctx, &eid, args[0]) < 0 || !JS_IsString(args[1]))
        CAMLreturnT(JSValue, JS_ThrowTypeError(ctx, "Invalid SCI entity lookup"));
    size_t len;
    const char *name = JS_ToCStringLen(ctx, &len, args[1]);
    if (!name) CAMLreturnT(JSValue, JS_EXCEPTION);
    attr = caml_alloc_initialized_string(len, name);
    JS_FreeCString(ctx, name);
    result = caml_callback2_exn(*lookup, Val_int(eid), attr);
    if (Is_exception_result(result))
        CAMLreturnT(JSValue, JS_ThrowInternalError(ctx, "SCI entity lookup failed"));
    CAMLreturnT(JSValue, JS_NewStringLen(ctx, String_val(result), caml_string_length(result)));
}

static double thread_cpu(void) {
    struct timespec now;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

static int expired(JSRuntime *rt, void *opaque) {
    return thread_cpu() > *(double *)opaque;
}

CAMLprim value logseq_sci_eval(value handle, value payload, value lookup) {
    CAMLparam3(handle, payload, lookup);
    JSContext *ctx = *(JSContext **)Data_custom_val(handle);
    JSRuntime *rt = JS_GetRuntime(ctx);
    JS_UpdateStackTop(rt);
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue fn = JS_GetPropertyStr(ctx, global, "logseqSci");
    JS_FreeValue(ctx, global);
    if (JS_IsException(fn)) raise_js(ctx);
    JSValue args[] = {
        JS_NewStringLen(ctx, String_val(payload), caml_string_length(payload)),
        JS_NewCFunction(ctx, lookup_attr, "lookup", 2)
    };
    double deadline = thread_cpu() + 2.0;
    JS_SetInterruptHandler(rt, expired, &deadline);
    /* The only host capability borrows a GC root for this synchronous call. */
    JS_SetContextOpaque(ctx, &lookup);
    JSValue result = JS_IsException(args[0]) || JS_IsException(args[1]) ? JS_EXCEPTION
        : JS_Call(ctx, fn, JS_UNDEFINED, 2, args);
    JS_SetContextOpaque(ctx, NULL);
    JS_SetInterruptHandler(rt, NULL, NULL);
    JS_FreeValue(ctx, args[0]);
    JS_FreeValue(ctx, args[1]);
    JS_FreeValue(ctx, fn);
    if (JS_IsException(result)) raise_js(ctx);
    CAMLreturn(copy_string(ctx, result));
}
