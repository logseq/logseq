#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <pthread.h>
#include <string.h>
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

/* SCI nests deep native frames. System threads get 512 KiB of stack on
   macOS, so JavaScript runs on its own thread, above the QuickJS limit. */
#define JS_STACK_LIMIT (2 * 1024 * 1024)
#define JS_THREAD_STACK (4 * 1024 * 1024)

enum turn { RUNNING, LOOKUP, FINISHED };

/* One synchronous call. The OCaml thread keeps its domain lock and waits,
   so OCaml strings stay in place while the JavaScript thread reads them. */
struct call {
    JSContext *ctx;
    void (*body)(struct call *);
    const char *input;
    size_t input_len;
    pthread_mutex_t mutex;
    pthread_cond_t changed;
    enum turn turn;
    double deadline;
    int64_t eid;
    const char *attr;
    size_t attr_len;
    const char *reply;
    size_t reply_len;
    int failed;
    const char *output;
    size_t output_len;
};

static void pass_turn(struct call *call, enum turn turn) {
    pthread_mutex_lock(&call->mutex);
    call->turn = turn;
    pthread_cond_signal(&call->changed);
    pthread_mutex_unlock(&call->mutex);
}

static enum turn await_turn(struct call *call, int running) {
    pthread_mutex_lock(&call->mutex);
    while ((call->turn == RUNNING) != running) pthread_cond_wait(&call->changed, &call->mutex);
    enum turn turn = call->turn;
    pthread_mutex_unlock(&call->mutex);
    return turn;
}

static void finish(struct call *call, JSValue result) {
    JSContext *ctx = call->ctx;
    call->failed = JS_IsException(result);
    if (call->failed) {
        JSValue ex = JS_GetException(ctx);
        result = JS_GetPropertyStr(ctx, ex, "message");
        JS_FreeValue(ctx, ex);
    }
    call->output = JS_ToCStringLen(ctx, &call->output_len, result);
    JS_FreeValue(ctx, result);
}

static void *js_thread(void *arg) {
    struct call *call = arg;
    JS_UpdateStackTop(JS_GetRuntime(call->ctx));
    call->body(call);
    pass_turn(call, FINISHED);
    return NULL;
}

static double thread_cpu(void) {
    struct timespec now;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

static value run_call(struct call *call, value lookup) {
    CAMLparam1(lookup);
    CAMLlocal1(out);
    CAMLlocalresult(reply);
    pthread_t thread;
    pthread_attr_t options;
    int error = pthread_mutex_init(&call->mutex, NULL);
    if (error) caml_failwith(strerror(error));
    error = pthread_cond_init(&call->changed, NULL);
    if (error) goto destroy_mutex;
    error = pthread_attr_init(&options);
    if (error) goto destroy_cond;
    error = pthread_attr_setstacksize(&options, JS_THREAD_STACK);
    if (!error) error = pthread_create(&thread, &options, js_thread, call);
    pthread_attr_destroy(&options);
    if (!error) {
        while (await_turn(call, 0) == LOOKUP) {
            double started = thread_cpu();
            call->reply = NULL;
            if (!caml_result_is_exception(reply))
                reply = caml_callback_res(lookup, Val_int(call->eid));
            if (!caml_result_is_exception(reply)) {
                value lookup_reply = caml_get_value_or_raise(reply);
                if (Is_some(lookup_reply)) {
                    value reply_value = Some_val(lookup_reply);
                    call->reply = String_val(reply_value);
                    call->reply_len = caml_string_length(reply_value);
                }
            }
            call->deadline -= thread_cpu() - started;
            pass_turn(call, RUNNING);
        }
        pthread_join(thread, NULL);
    }
destroy_cond:
    pthread_cond_destroy(&call->changed);
destroy_mutex:
    pthread_mutex_destroy(&call->mutex);
    if (error) caml_failwith(strerror(error));
    if (caml_result_is_exception(reply)) {
        if (call->output) JS_FreeCString(call->ctx, call->output);
        caml_get_value_or_raise(reply);
    }
    if (!call->output) caml_failwith("Could not read SCI result");
    out = caml_alloc_initialized_string(call->output_len, call->output);
    JS_FreeCString(call->ctx, call->output);
    if (call->failed) caml_failwith_value(out);
    CAMLreturn(out);
}

static void load_source(struct call *call) {
    finish(call, JS_Eval(call->ctx, call->input, call->input_len, "query_sci.js",
                         JS_EVAL_TYPE_GLOBAL));
}

CAMLprim value logseq_sci_create(value source) {
    CAMLparam1(source);
    CAMLlocal1(handle);
    handle = caml_alloc_custom(&sci_ops, sizeof(JSContext *), 0, 1);
    *(JSContext **)Data_custom_val(handle) = NULL;
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) caml_raise_out_of_memory();
    JS_SetMemoryLimit(rt, 128 * 1024 * 1024);
    JS_SetMaxStackSize(rt, JS_STACK_LIMIT);
    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) {
        JS_FreeRuntime(rt);
        caml_raise_out_of_memory();
    }
    *(JSContext **)Data_custom_val(handle) = ctx;
    struct call call = { .ctx = ctx, .body = load_source, .input = String_val(source),
                         .input_len = caml_string_length(source) };
    run_call(&call, Val_unit);
    CAMLreturn(handle);
}

CAMLprim value logseq_sci_current_attr(value handle) {
    CAMLparam1(handle);
    JSContext *ctx = *(JSContext **)Data_custom_val(handle);
    struct call *call = ctx ? JS_GetContextOpaque(ctx) : NULL;
    if (!call || !call->attr) caml_invalid_argument("No active SCI entity lookup");
    CAMLreturn(caml_alloc_initialized_string(call->attr_len, call->attr));
}

static JSValue lookup_attr(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args) {
    struct call *call = JS_GetContextOpaque(ctx);
    if (!call || argc != 2 || JS_ToInt64(ctx, &call->eid, args[0]) < 0 || !JS_IsString(args[1]))
        return JS_ThrowTypeError(ctx, "Invalid SCI entity lookup");
    call->attr = JS_ToCStringLen(ctx, &call->attr_len, args[1]);
    if (!call->attr) return JS_EXCEPTION;
    pass_turn(call, LOOKUP);
    await_turn(call, 1);
    JS_FreeCString(ctx, call->attr);
    if (!call->reply) return JS_ThrowInternalError(ctx, "SCI entity lookup failed");
    return JS_NewStringLen(ctx, call->reply, call->reply_len);
}

static int expired(JSRuntime *rt, void *opaque) {
    return thread_cpu() > ((struct call *)opaque)->deadline;
}

static void eval_payload(struct call *call) {
    JSContext *ctx = call->ctx;
    JSRuntime *rt = JS_GetRuntime(ctx);
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue fn = JS_GetPropertyStr(ctx, global, "logseqSci");
    JS_FreeValue(ctx, global);
    if (JS_IsException(fn)) {
        finish(call, fn);
        return;
    }
    JSValue args[] = {
        JS_NewStringLen(ctx, call->input, call->input_len),
        JS_NewCFunction(ctx, lookup_attr, "lookup", 2)
    };
    call->deadline = thread_cpu() + 2.0;
    JS_SetInterruptHandler(rt, expired, call);
    JS_SetContextOpaque(ctx, call);
    JSValue result = JS_IsException(args[0]) || JS_IsException(args[1]) ? JS_EXCEPTION
        : JS_Call(ctx, fn, JS_UNDEFINED, 2, args);
    JS_SetContextOpaque(ctx, NULL);
    JS_SetInterruptHandler(rt, NULL, NULL);
    JS_FreeValue(ctx, args[0]);
    JS_FreeValue(ctx, args[1]);
    JS_FreeValue(ctx, fn);
    finish(call, result);
}

CAMLprim value logseq_sci_eval(value handle, value payload, value lookup) {
    CAMLparam3(handle, payload, lookup);
    struct call call = { .ctx = *(JSContext **)Data_custom_val(handle), .body = eval_payload,
                         .input = String_val(payload), .input_len = caml_string_length(payload) };
    CAMLreturn(run_call(&call, lookup));
}
