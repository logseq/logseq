#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "quickjs.h"

enum { INVALID, UNSUPPORTED, DENIED, STALE, CANCELLED, RESOURCE, RUNTIME };
static const char *error_names[] = {
    "Invalid_request", "Unsupported", "Permission_denied", "Stale_context",
    "Cancelled", "Resource_limit", "Runtime_failure"
};
/* Per-activation-round host-request budget. The round spans the whole
   microtask chain of one event delivery, so a UI plugin's activation
   (register, initial tree push, settings reads, query, re-render pushes)
   legitimately issues dozens of requests — 32 killed real panels with
   Resource_limit. Still bounded: the wall/execution deadlines are the
   primary runaway guard. */
#define MAX_CALLS 256
#define MAX_CALLBACKS 1024
#define MAX_HOST_METHODS 128
#define MAX_WIRE_DEPTH 256
/* Runaway guards, both charged to a whole activation round:

   - CPU_BUDGET is thread CPU time. Wall time inside the slice is not
     execution: a preempted process inflates monotonic() without the plugin
     running a single bytecode.
   - WALL_BUDGET spans host round-trips the plugin cannot control (worker
     queries behind startup indexing).
   - PUMP_SLICE is the soft boundary of one poll turn. It only decides when
     a pump stops handing jobs to the engine *between* jobs; an interrupted
     call cannot be resumed, so the interrupt hook must never fire on it. */
#define CPU_BUDGET 0.1
#define WALL_BUDGET 10.0
#define PUMP_SLICE 0.005

enum { CANCEL_WAITER = 3 };
enum { BUDGET_RPC = 0, BUDGET_UI_TREE = 1 };

typedef struct {
    size_t message_limit, string_limit;
    int node_limit, depth_limit;
} WireLimits;

typedef struct {
    int state, id, operation, budget_class, callback_slot;
    JSValue resolve, reject, arguments;
} Pending;

/* Host methods are declared once in Plugin_protocol.host_methods and pushed
   here at creation, so the JavaScript name table and the decoder's wire
   operation numbers share one source. */
typedef struct {
    char *name;
    int operation, arguments, callback_argument, entry_only, budget_class;
} HostMethod;

typedef struct Bridge {
    JSRuntime *runtime;
    JSContext *context;
    JSValue handler, result, object_proto, array_proto;
    JSValue callbacks[MAX_CALLBACKS];
    int callback_count, selected_slot;
    /* Released slots, reused before the high-water mark grows: a reactive view
       whose shape changes allocates a slot per new path, so a fixed 1024-slot
       ceiling without reuse retired the runtime on ordinary plugins. */
    int free_slots[MAX_CALLBACKS];
    int free_count;
    HostMethod methods[MAX_HOST_METHODS];
    int method_count;
    JSClassID object_class, array_class;
    pthread_t owner;
    int error, interrupted, active, epoch, next_request, calls;
    size_t source_limit;
    WireLimits rpc_limits;
    WireLimits ui_limits;
    double deadline, wall_deadline, execution, cpu_before;
    Pending pending[MAX_CALLS];
    struct Bridge *retired_next;
} Bridge;

static pthread_mutex_t retirement_lock = PTHREAD_MUTEX_INITIALIZER;
static Bridge *retired;

static double monotonic(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

/* the execution budget must be thread CPU time, not wall time inside the
   slice: a preempted process inflates monotonic measurements without the
   plugin executing a single bytecode, and loaded CI machines killed
   legitimate activations */
static double thread_cpu(void) {
    struct timespec now;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

static void classify_error(Bridge *bridge, JSValueConst exception) {
    JSContext *context = bridge->context;
    if (bridge->error != RUNTIME) return;
    if (JS_IsString(exception)) {
        size_t length;
        const char *name = JS_ToCStringLen(context, &length, exception);
        if (name) {
            for (int i = 0; i <= RUNTIME; i++)
                if (length == strlen(error_names[i]) && !memcmp(name, error_names[i], length))
                    bridge->error = i;
            JS_FreeCString(context, name);
        }
    } else if (JS_IsError(context, exception)) {
        JSPropertyDescriptor descriptor = {0, JS_UNDEFINED, JS_UNDEFINED, JS_UNDEFINED};
        JSAtom key = JS_NewAtom(context, "message");
        int found = JS_GetOwnProperty(context, &descriptor, exception, key);
        JS_FreeAtom(context, key);
        if (found == 1) {
            if ((descriptor.flags & JS_PROP_TMASK) == JS_PROP_NORMAL && JS_IsString(descriptor.value)) {
                size_t length;
                const char *message = JS_ToCStringLen(context, &length, descriptor.value);
                if (message) {
                    for (int i = 0; i <= RUNTIME; i++)
                        if (length == strlen(error_names[i]) && !memcmp(message, error_names[i], length))
                            bridge->error = i;
                    if (length == 13 && !memcmp(message, "out of memory", 13)) bridge->error = RESOURCE;
                    JS_FreeCString(context, message);
                }
            }
            JS_FreeValue(context, descriptor.value);
            JS_FreeValue(context, descriptor.getter);
            JS_FreeValue(context, descriptor.setter);
        }
    }
}

static void clear_exception(Bridge *bridge) {
    JSValue exception = JS_GetException(bridge->context);
    classify_error(bridge, exception);
    JS_FreeValue(bridge->context, exception);
}

/* The engine calls this from inside a running call, so returning 1 abandons
   that call: the bytecode, its pending microtasks and any partially built
   value are lost. Only a genuine budget overrun may do that; the pump slice
   is not one, because a single synchronous entry (a view render, a tree
   serialization, a batch of host replies) routinely needs longer than a
   turn and killing the runtime for it made ordinary plugins unusable. */
static int interrupt(JSRuntime *runtime, void *opaque) {
    Bridge *bridge = opaque;
    (void)runtime;
    if (monotonic() >= bridge->wall_deadline ||
        bridge->execution + (thread_cpu() - bridge->cpu_before) >= CPU_BUDGET) {
        bridge->interrupted = 1;
        return 1;
    }
    return 0;
}

static double enter(Bridge *bridge, double slice) {
    double now = monotonic();
    bridge->cpu_before = thread_cpu();
    bridge->deadline = fmin(now + slice, bridge->wall_deadline);
    return now;
}

static void leave(Bridge *bridge, double before) {
    (void)before;
    bridge->execution += thread_cpu() - bridge->cpu_before;
    if (bridge->interrupted || bridge->execution >= CPU_BUDGET ||
        monotonic() >= bridge->wall_deadline)
        bridge->error = RESOURCE;
}

static void release_callback_slot(Bridge *bridge, int slot);

static void stop(Bridge *bridge) {
    bridge->active = 0;
    JS_FreeValue(bridge->context, bridge->result);
    bridge->result = JS_UNDEFINED;
    for (int i = 0; i < MAX_CALLS; i++) {
        if (bridge->pending[i].state) {
            if (bridge->pending[i].state == 1 && bridge->pending[i].callback_slot) {
                release_callback_slot(bridge, bridge->pending[i].callback_slot);
            }
            /* Dropping an activation must settle every host request it
               owned. Leaving the promise pending retains the async
               continuation forever and poisons SDK wrappers that serialize
               later callbacks behind it. */
            JSValue error = JS_NewString(bridge->context, error_names[CANCELLED]);
            JSValue result = JS_Call(bridge->context, bridge->pending[i].reject,
                                     JS_UNDEFINED, 1, &error);
            JS_FreeValue(bridge->context, error);
            JS_FreeValue(bridge->context, result);
            JS_FreeValue(bridge->context, bridge->pending[i].resolve);
            JS_FreeValue(bridge->context, bridge->pending[i].reject);
            JS_FreeValue(bridge->context, bridge->pending[i].arguments);
            bridge->pending[i].resolve = JS_UNDEFINED;
            bridge->pending[i].reject = JS_UNDEFINED;
            bridge->pending[i].arguments = JS_UNDEFINED;
            bridge->pending[i].callback_slot = 0;
            bridge->pending[i].state = 0;
        }
    }
}

static void destroy(Bridge *bridge) {
    if (bridge->context) {
        stop(bridge);
        JS_FreeValue(bridge->context, bridge->handler);
        for (int i = 0; i < bridge->callback_count; i++)
            JS_FreeValue(bridge->context, bridge->callbacks[i]);
        JS_FreeValue(bridge->context, bridge->object_proto);
        JS_FreeValue(bridge->context, bridge->array_proto);
        JS_FreeContext(bridge->context);
    }
    for (int i = 0; i < bridge->method_count; i++) free(bridge->methods[i].name);
    if (bridge->runtime) JS_FreeRuntime(bridge->runtime);
    free(bridge);
}

static void drain_retired(void) {
    Bridge *ready = NULL;
    pthread_mutex_lock(&retirement_lock);
    Bridge **entry = &retired;
    while (*entry) {
        Bridge *bridge = *entry;
        if (pthread_equal(bridge->owner, pthread_self())) {
            *entry = bridge->retired_next;
            bridge->retired_next = ready;
            ready = bridge;
        } else entry = &bridge->retired_next;
    }
    pthread_mutex_unlock(&retirement_lock);
    while (ready) {
        Bridge *next = ready->retired_next;
        destroy(ready);
        ready = next;
    }
}

static void finalize(value handle) {
    Bridge *bridge = *(Bridge **)Data_custom_val(handle);
    if (!bridge) return;
    *(Bridge **)Data_custom_val(handle) = NULL;
    if (pthread_equal(bridge->owner, pthread_self())) destroy(bridge);
    else {
        /* Explicit close is required; finalization may only retire on the owner. */
        pthread_mutex_lock(&retirement_lock);
        bridge->retired_next = retired;
        retired = bridge;
        pthread_mutex_unlock(&retirement_lock);
    }
}

static struct custom_operations operations = {
    .identifier = "logseq.quickjs.runtime.v1",
    .finalize = finalize,
    .compare = custom_compare_default,
    .hash = custom_hash_default,
    .serialize = custom_serialize_default,
    .deserialize = custom_deserialize_default,
    .compare_ext = custom_compare_ext_default,
    .fixed_length = custom_fixed_length_default
};

static Bridge *owned(value handle) {
    Bridge *bridge = *(Bridge **)Data_custom_val(handle);
    if (!bridge) caml_invalid_argument("Closed QuickJS runtime");
    if (!pthread_equal(bridge->owner, pthread_self()))
        caml_invalid_argument("QuickJS runtime accessed outside its owner thread");
    drain_retired();
    return bridge;
}

static int valid_utf8(const unsigned char *text, size_t length) {
    for (size_t i = 0; i < length;) {
        unsigned first = text[i++], count, lo = 0x80, hi = 0xbf;
        if (first < 0x80) continue;
        if (first >= 0xc2 && first <= 0xdf) count = 1;
        else if (first >= 0xe0 && first <= 0xef) {
            count = 2;
            if (first == 0xe0) lo = 0xa0;
            if (first == 0xed) hi = 0x9f;
        } else if (first >= 0xf0 && first <= 0xf4) {
            count = 3;
            if (first == 0xf0) lo = 0x90;
            if (first == 0xf4) hi = 0x8f;
        } else return 0;
        if (length - i < count || text[i] < lo || text[i] > hi) return 0;
        i++;
        while (--count) {
            if (text[i] < 0x80 || text[i] > 0xbf) return 0;
            i++;
        }
    }
    return 1;
}

typedef struct {
    size_t bytes;
    int nodes;
    int fatal;
    void *ancestors[MAX_WIRE_DEPTH + 1];
} Budget;

static value copy_string(Bridge *bridge, JSValueConst string, Budget *budget,
                         const WireLimits *limits) {
    CAMLparam0();
    CAMLlocal1(copy);
    size_t length;
    const char *text = JS_ToCStringLen(bridge->context, &length, string);
    if (!text) {
        budget->fatal = 1;
        bridge->error = RESOURCE;
        CAMLreturn(Val_unit);
    }
    if (length > limits->string_limit || length > limits->message_limit - budget->bytes)
        bridge->error = RESOURCE;
    else {
        budget->bytes += length;
        if (!valid_utf8((const unsigned char *)text, length)) bridge->error = INVALID;
    }
    if (bridge->error >= 0) {
        JS_FreeCString(bridge->context, text);
        CAMLreturn(Val_unit);
    }
    copy = caml_alloc_initialized_string(length, text);
    JS_FreeCString(bridge->context, text);
    CAMLreturn(copy);
}

static int own_data(Bridge *bridge, JSValueConst object, JSAtom key, JSValue *out,
                    Budget *budget) {
    JSPropertyDescriptor descriptor = {0, JS_UNDEFINED, JS_UNDEFINED, JS_UNDEFINED};
    int found = JS_GetOwnProperty(bridge->context, &descriptor, object, key);
    if (found != 1) {
        if (found < 0) {
            budget->fatal = 1;
            bridge->error = RUNTIME;
        } else {
            bridge->error = INVALID;
        }
        return 0;
    }
    if ((descriptor.flags & JS_PROP_TMASK) != JS_PROP_NORMAL) {
        JS_FreeValue(bridge->context, descriptor.value);
        JS_FreeValue(bridge->context, descriptor.getter);
        JS_FreeValue(bridge->context, descriptor.setter);
        bridge->error = INVALID;
        return 0;
    }
    *out = descriptor.value;
    JS_FreeValue(bridge->context, descriptor.getter);
    JS_FreeValue(bridge->context, descriptor.setter);
    return 1;
}

/* Matches the portable Json.t constructor order, never engine object layouts. */
static value to_json(Bridge *bridge, JSValueConst input, int depth, Budget *budget,
                     const WireLimits *limits) {
    CAMLparam0();
    CAMLlocal5(output, body, child, pair, key_copy);
    JSContext *context = bridge->context;
    if (++budget->nodes > limits->node_limit || depth > limits->depth_limit ||
        limits->message_limit - budget->bytes < 16) {
        bridge->error = RESOURCE;
        CAMLreturn(Val_unit);
    }
    budget->bytes += 16;
    if (JS_IsNull(input)) CAMLreturn(Val_int(0));
    if (JS_IsBool(input)) {
        output = caml_alloc(1, 0);
        Store_field(output, 0, Val_bool(JS_ToBool(context, input)));
        CAMLreturn(output);
    }
    if (JS_IsNumber(input)) {
        double number;
        if (JS_ToFloat64(context, &number, input) < 0 || !isfinite(number)) {
            bridge->error = INVALID;
            CAMLreturn(Val_unit);
        }
        body = caml_copy_double(number);
        output = caml_alloc(1, 1);
        Store_field(output, 0, body);
        CAMLreturn(output);
    }
    if (JS_IsString(input)) {
        body = copy_string(bridge, input, budget, limits);
        if (bridge->error >= 0) CAMLreturn(Val_unit);
        output = caml_alloc(1, 2);
        Store_field(output, 0, body);
        CAMLreturn(output);
    }
    JSClassID class_id = JS_GetClassID(input);
    int array = class_id == bridge->array_class;
    if (!array && class_id != bridge->object_class) {
        bridge->error = INVALID;
        CAMLreturn(Val_unit);
    }
    void *pointer = JS_VALUE_GET_PTR(input);
    for (int i = 0; i < depth; i++) if (budget->ancestors[i] == pointer) {
        bridge->error = INVALID;
        CAMLreturn(Val_unit);
    }
    budget->ancestors[depth] = pointer;
    JSValue prototype = JS_GetPrototype(context, input);
    JSValue expected = array ? bridge->array_proto : bridge->object_proto;
    int valid = (!array && JS_IsNull(prototype)) ||
        (JS_IsObject(prototype) && JS_VALUE_GET_PTR(prototype) == JS_VALUE_GET_PTR(expected));
    JS_FreeValue(context, prototype);
    if (!valid) { bridge->error = INVALID; CAMLreturn(Val_unit); }
    JSPropertyEnum *properties;
    uint32_t count;
    if (JS_GetOwnPropertyNames(context, &properties, &count, input,
                              JS_GPN_STRING_MASK | JS_GPN_SYMBOL_MASK) < 0) {
        budget->fatal = 1;
        bridge->error = RESOURCE;
        CAMLreturn(Val_unit);
    }
    if (count > (uint32_t)limits->node_limit) bridge->error = RESOURCE;
    body = Val_emptylist;
    if (bridge->error < 0 && array) {
        JSAtom atom = JS_NewAtom(context, "length");
        JSValue length_value = JS_UNDEFINED;
        uint32_t length = 0;
        if (own_data(bridge, input, atom, &length_value, budget)) {
            if (!JS_IsNumber(length_value) || JS_ToUint32(context, &length, length_value) < 0)
                bridge->error = INVALID;
            JS_FreeValue(context, length_value);
        }
        JS_FreeAtom(context, atom);
        if (bridge->error < 0) {
            if (length > (uint32_t)limits->node_limit) bridge->error = RESOURCE;
            else if (count != length + 1) bridge->error = INVALID;
        }
        if (bridge->error < 0) {
            body = caml_alloc(length, 0);
            for (uint32_t i = 0; i < length; i++) Store_field(body, i, Val_unit);
            for (uint32_t i = 0; i < length && bridge->error < 0; i++) {
                JSAtom index = JS_NewAtomUInt32(context, i);
                JSValue element;
                if (own_data(bridge, input, index, &element, budget)) {
                    child = to_json(bridge, element, depth + 1, budget, limits);
                    JS_FreeValue(context, element);
                    Store_field(body, i, child);
                }
                JS_FreeAtom(context, index);
            }
        }
    } else if (bridge->error < 0) {
        for (uint32_t i = count; i > 0 && bridge->error < 0; i--) {
            JSAtom atom = properties[i - 1].atom;
            JSValue key = JS_AtomToValue(context, atom), element;
            if (JS_IsException(key)) {
                budget->fatal = 1;
                bridge->error = RESOURCE;
            } else if (!JS_IsString(key)) bridge->error = INVALID;
            else key_copy = copy_string(bridge, key, budget, limits);
            JS_FreeValue(context, key);
            if (bridge->error < 0 && own_data(bridge, input, atom, &element, budget)) {
                child = to_json(bridge, element, depth + 1, budget, limits);
                JS_FreeValue(context, element);
                pair = caml_alloc_tuple(2);
                Store_field(pair, 0, key_copy);
                Store_field(pair, 1, child);
                output = caml_alloc_tuple(2);
                Store_field(output, 0, pair);
                Store_field(output, 1, body);
                body = output;
            }
        }
    }
    JS_FreePropertyEnum(context, properties, count);
    if (bridge->error >= 0) CAMLreturn(Val_unit);
    output = caml_alloc(1, array ? 3 : 4);
    Store_field(output, 0, body);
    CAMLreturn(output);
}

static JSValue from_json(JSContext *context, value input) {
    if (Is_long(input)) return JS_NULL;
    value body = Field(input, 0);
    switch (Tag_val(input)) {
    case 0: return JS_NewBool(context, Bool_val(body));
    case 1: return JS_NewFloat64(context, Double_val(body));
    case 2: return JS_NewStringLen(context, String_val(body), caml_string_length(body));
    case 3: {
        JSValue array = JS_NewArray(context);
        if (JS_IsException(array)) return array;
        for (mlsize_t i = 0; i < Wosize_val(body); i++) {
            JSValue child = from_json(context, Field(body, i));
            if (JS_IsException(child) || JS_DefinePropertyValueUint32(context, array, i, child,
                    JS_PROP_ENUMERABLE) < 0) { JS_FreeValue(context, array); return JS_EXCEPTION; }
        }
        return array;
    }
    case 4: {
        JSValue object = JS_NewObjectProto(context, JS_NULL);
        if (JS_IsException(object)) return object;
        for (; Is_block(body); body = Field(body, 1)) {
            value pair = Field(body, 0), key = Field(pair, 0);
            JSAtom atom = JS_NewAtomLen(context, String_val(key), caml_string_length(key));
            JSValue child = from_json(context, Field(pair, 1));
            int ok = JS_IsException(child) ? -1 : JS_DefinePropertyValue(context, object,
                atom, child, JS_PROP_ENUMERABLE);
            JS_FreeAtom(context, atom);
            if (ok < 0) { JS_FreeValue(context, object); return JS_EXCEPTION; }
        }
        JS_PreventExtensions(context, object);
        return object;
    }
    default: return JS_ThrowInternalError(context, "Invalid host value");
    }
}

static JSModuleDef *deny_module(JSContext *context, const char *name, void *opaque) {
    (void)name;
    Bridge *bridge = opaque;
    bridge->error = UNSUPPORTED;
    JS_ThrowTypeError(context, "Plugin imports are unavailable");
    return NULL;
}

/* Slots are 1-based: 0 is reserved for the plugin entry point, which is not a
   host callback. */
static int take_callback_slot(Bridge *bridge) {
    if (bridge->free_count > 0) return bridge->free_slots[--bridge->free_count];
    if (bridge->callback_count >= MAX_CALLBACKS) return 0;
    return ++bridge->callback_count;
}

static void release_callback_slot(Bridge *bridge, int slot) {
    if (slot < 1 || slot > bridge->callback_count) return;
    if (!JS_IsFunction(bridge->context, bridge->callbacks[slot - 1])) return;
    JS_FreeValue(bridge->context, bridge->callbacks[slot - 1]);
    bridge->callbacks[slot - 1] = JS_UNDEFINED;
    bridge->free_slots[bridge->free_count++] = slot;
}

static int slot_is_live(Bridge *bridge, int slot) {
    return slot >= 1 && slot <= bridge->callback_count &&
           JS_IsFunction(bridge->context, bridge->callbacks[slot - 1]);
}

static JSValue host_request(JSContext *context, JSValueConst this_value, int argc,
                            JSValueConst *argv, int magic, JSValue *data) {
    (void)this_value; (void)magic;
    Bridge *bridge = JS_GetContextOpaque(context);
    int operation = JS_VALUE_GET_INT(data[1]);
    int arguments = JS_VALUE_GET_INT(data[2]);
    int callback_arg = JS_VALUE_GET_INT(data[3]);
    int entry_only = JS_VALUE_GET_INT(data[4]);
    int budget_class = JS_VALUE_GET_INT(data[5]);
    if (argc != arguments)
        return JS_Throw(context, JS_NewString(context, error_names[INVALID]));
    if (!bridge->active || JS_VALUE_GET_INT(data[0]) != bridge->epoch)
        return JS_Throw(context, JS_NewString(context, error_names[CANCELLED]));
    if (entry_only && bridge->selected_slot != 0)
        return JS_Throw(context, JS_NewString(context, error_names[UNSUPPORTED]));
    if (callback_arg >= 0 && !JS_IsFunction(context, argv[callback_arg]))
        return JS_Throw(context, JS_NewString(context, error_names[INVALID]));
    if (bridge->calls >= MAX_CALLS || bridge->next_request == INT_MAX) {
        bridge->error = RESOURCE;
        return JS_ThrowInternalError(context, "Plugin request budget exhausted");
    }
    int slot = 0;
    if (callback_arg >= 0) {
        slot = take_callback_slot(bridge);
        if (slot == 0) {
            bridge->error = RESOURCE;
            return JS_Throw(context, JS_NewString(context, error_names[RESOURCE]));
        }
    }
    int index = 0;
    while (index < MAX_CALLS && bridge->pending[index].state) index++;
    if (index == MAX_CALLS) {
        if (slot) release_callback_slot(bridge, slot);
        bridge->error = RESOURCE;
        return JS_ThrowOutOfMemory(context);
    }
    JSValue input = JS_NewArray(context);
    if (JS_IsException(input)) {
        if (slot) release_callback_slot(bridge, slot);
        bridge->error = RESOURCE;
        return input;
    }
    for (int i = 0; i < argc; i++) {
        JSValue argument = callback_arg == i
            ? JS_NewInt32(context, slot) : JS_DupValue(context, argv[i]);
        if (JS_DefinePropertyValueUint32(context, input, i, argument,
                                        JS_PROP_ENUMERABLE) < 0) {
            JS_FreeValue(context, input);
            if (slot) release_callback_slot(bridge, slot);
            bridge->error = RESOURCE;
            return JS_EXCEPTION;
        }
    }
    JSValue functions[2];
    JSValue promise = JS_NewPromiseCapability(context, functions);
    if (JS_IsException(promise)) {
        JS_FreeValue(context, input);
        if (slot) release_callback_slot(bridge, slot);
        bridge->error = RESOURCE;
        return promise;
    }
    bridge->pending[index] = (Pending){
        1, ++bridge->next_request, operation, budget_class, slot,
        functions[0], functions[1], input
    };
    if (slot) bridge->callbacks[slot - 1] = JS_DupValue(context, argv[callback_arg]);
    bridge->calls++;
    return promise;
}

/* limits is [| memory; stack; source;
                rpc_message; rpc_string; rpc_nodes; rpc_depth;
                ui_message; ui_string; ui_nodes; ui_depth;
                max_calls |]. */
CAMLprim value logseq_quickjs_create(value limits) {
    CAMLparam1(limits);
    CAMLlocal1(handle);
    if (Wosize_val(limits) != 12) caml_invalid_argument("QuickJS limits");
    long memory_limit = Long_val(Field(limits, 0));
    long stack_limit = Long_val(Field(limits, 1));
    long source_limit = Long_val(Field(limits, 2));
    long rpc_message_limit = Long_val(Field(limits, 3));
    long rpc_string_limit = Long_val(Field(limits, 4));
    int rpc_node_limit = Int_val(Field(limits, 5));
    int rpc_depth_limit = Int_val(Field(limits, 6));
    long ui_message_limit = Long_val(Field(limits, 7));
    long ui_string_limit = Long_val(Field(limits, 8));
    int ui_node_limit = Int_val(Field(limits, 9));
    int ui_depth_limit = Int_val(Field(limits, 10));
    int max_calls = Int_val(Field(limits, 11));
    if (memory_limit <= 0 || stack_limit <= 0 || source_limit <= 0 ||
        rpc_message_limit <= 0 || rpc_string_limit <= 0 || rpc_node_limit <= 0 ||
        rpc_depth_limit < 0 || rpc_depth_limit > MAX_WIRE_DEPTH ||
        ui_message_limit <= 0 || ui_string_limit <= 0 || ui_node_limit <= 0 ||
        ui_depth_limit < 0 || ui_depth_limit > MAX_WIRE_DEPTH ||
        max_calls != MAX_CALLS)
        caml_invalid_argument("QuickJS limits");
    drain_retired();
    handle = caml_alloc_custom_mem(&operations, sizeof(Bridge *), 24 * 1024 * 1024);
    *(Bridge **)Data_custom_val(handle) = NULL;
    Bridge *bridge = calloc(1, sizeof(*bridge));
    if (!bridge) caml_raise_out_of_memory();
    bridge->owner = pthread_self();
    bridge->error = -1;
    bridge->handler = bridge->result = bridge->object_proto = bridge->array_proto = JS_UNDEFINED;
    *(Bridge **)Data_custom_val(handle) = bridge;
    bridge->source_limit = (size_t)source_limit;
    bridge->rpc_limits = (WireLimits){
        (size_t)rpc_message_limit, (size_t)rpc_string_limit, rpc_node_limit, rpc_depth_limit
    };
    bridge->ui_limits = (WireLimits){
        (size_t)ui_message_limit, (size_t)ui_string_limit, ui_node_limit, ui_depth_limit
    };
    bridge->runtime = JS_NewRuntime();
    if (!bridge->runtime) goto failed;
    JS_SetMemoryLimit(bridge->runtime, (size_t)memory_limit);
    JS_SetMaxStackSize(bridge->runtime, (size_t)stack_limit);
    JS_SetInterruptHandler(bridge->runtime, interrupt, bridge);
    JS_SetModuleLoaderFunc(bridge->runtime, NULL, deny_module, bridge);
    bridge->wall_deadline = monotonic() + WALL_BUDGET;
    bridge->deadline = monotonic() + 0.1;
    bridge->context = JS_NewContext(bridge->runtime);
    if (!bridge->context) goto failed;
    JS_SetContextOpaque(bridge->context, bridge);
    JSValue global = JS_GetGlobalObject(bridge->context);
    /* Native blocking waits cannot be preempted by the bytecode interrupt hook. */
    int hidden = JS_DefinePropertyValueStr(bridge->context, global, "Atomics", JS_UNDEFINED, 0);
    hidden |= JS_DefinePropertyValueStr(bridge->context, global, "SharedArrayBuffer", JS_UNDEFINED, 0);
    JS_FreeValue(bridge->context, global);
    if (hidden < 0) goto failed;
    JSValue object = JS_NewObject(bridge->context), array = JS_NewArray(bridge->context);
    if (JS_IsException(object) || JS_IsException(array)) {
        JS_FreeValue(bridge->context, object); JS_FreeValue(bridge->context, array);
        goto failed;
    }
    bridge->object_class = JS_GetClassID(object);
    bridge->array_class = JS_GetClassID(array);
    bridge->object_proto = JS_GetPrototype(bridge->context, object);
    bridge->array_proto = JS_GetPrototype(bridge->context, array);
    JS_FreeValue(bridge->context, object); JS_FreeValue(bridge->context, array);
    CAMLreturn(handle);
failed:
    *(Bridge **)Data_custom_val(handle) = NULL;
    destroy(bridge);
    caml_failwith("QuickJS initialization failed");
}

CAMLprim value logseq_quickjs_load(value handle, value source) {
    CAMLparam2(handle, source);
    Bridge *bridge = owned(handle);
    if (!JS_IsUndefined(bridge->handler)) CAMLreturn(Val_int(INVALID + 1));
    size_t length = caml_string_length(source);
    if (length > bridge->source_limit) CAMLreturn(Val_int(RESOURCE + 1));
    if (!valid_utf8((const unsigned char *)String_val(source), length)) CAMLreturn(Val_int(INVALID + 1));
    bridge->wall_deadline = monotonic() + WALL_BUDGET;
    double before = enter(bridge, PUMP_SLICE);
    JSValue module = JS_Eval(bridge->context, String_val(source), length, "plugin.mjs",
                            JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
    if (!JS_IsException(module)) {
        JSModuleDef *definition = JS_VALUE_GET_PTR(module);
        JSValue result = JS_EvalFunction(bridge->context, module);
        if (JS_IsException(result)) bridge->error = RUNTIME;
        else if (JS_PromiseState(bridge->context, result) == JS_PROMISE_PENDING)
            bridge->error = UNSUPPORTED;
        else if (JS_PromiseState(bridge->context, result) == JS_PROMISE_REJECTED)
            bridge->error = RUNTIME;
        else {
            JSValue space = JS_GetModuleNamespace(bridge->context, definition);
            if (JS_IsException(space)) bridge->error = RESOURCE;
            else {
                bridge->handler = JS_GetPropertyStr(bridge->context, space, "run");
                if (!JS_IsFunction(bridge->context, bridge->handler)) bridge->error = INVALID;
            }
            JS_FreeValue(bridge->context, space);
        }
        JS_FreeValue(bridge->context, result);
    } else if (bridge->error < 0) bridge->error = RUNTIME;
    leave(bridge, before);
    if (bridge->error >= 0) clear_exception(bridge);
    CAMLreturn(Val_int(bridge->error + 1));
}

/* A layout runs between turns of its own sandbox, possibly while a command
   awaits a host reply. Keep the command's epoch, promises and budget intact.
   Never pump jobs or expose a live host during a synchronous projection. */
static int project_interrupt(JSRuntime *runtime, void *opaque) {
    (void)runtime;
    return monotonic() >= *(const double *)opaque;
}

CAMLprim value logseq_quickjs_project(value handle, value slot, value input, value seconds) {
    CAMLparam4(handle, slot, input, seconds);
    CAMLlocal2(payload, option);
    Bridge *bridge = owned(handle);
    int index = Int_val(slot);
    if (!slot_is_live(bridge, index)) CAMLreturn(Val_int(0));
    JSContext *ctx = bridge->context;
    int active = bridge->active, error = bridge->error;
    int jobs = JS_IsJobPending(bridge->runtime);
    bridge->active = 0;
    bridge->error = -1;
    double deadline = monotonic() + Double_val(seconds);
    JS_UpdateStackTop(bridge->runtime);
    JS_SetInterruptHandler(bridge->runtime, project_interrupt, &deadline);
    JSValue arg = from_json(ctx, input);
    JSValue result = JS_IsException(arg) ? JS_EXCEPTION :
        JS_Call(ctx, bridge->callbacks[index - 1], JS_UNDEFINED, 1, &arg);
    JS_FreeValue(ctx, arg);
    if (JS_IsException(result)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        bridge->error = RUNTIME;
    } else {
        Budget budget = {0};
        payload = to_json(bridge, result, 0, &budget, &bridge->rpc_limits);
        if (JS_HasException(ctx)) JS_FreeValue(ctx, JS_GetException(ctx));
    }
    JS_FreeValue(ctx, result);
    JS_SetInterruptHandler(bridge->runtime, interrupt, bridge);
    int ok = bridge->error < 0 && monotonic() < deadline &&
             (jobs || !JS_IsJobPending(bridge->runtime));
    bridge->active = active;
    bridge->error = error;
    if (!ok) CAMLreturn(Val_int(0));
    option = caml_alloc(1, 0);
    Store_field(option, 0, payload);
    CAMLreturn(option);
}

CAMLprim value logseq_quickjs_has_callback(value handle, value slot) {
    CAMLparam2(handle, slot);
    Bridge *bridge = owned(handle);
    CAMLreturn(Val_bool(slot_is_live(bridge, Int_val(slot))));
}

CAMLprim value logseq_quickjs_release_callback(value handle, value slot) {
    CAMLparam2(handle, slot);
    Bridge *bridge = owned(handle);
    release_callback_slot(bridge, Int_val(slot));
    CAMLreturn(Val_unit);
}

/* Live host callbacks, for diagnostics and for the probes that assert slot
   bookkeeping stays bounded. */
CAMLprim value logseq_quickjs_callback_count(value handle) {
    CAMLparam1(handle);
    Bridge *bridge = owned(handle);
    int live = 0;
    for (int i = 0; i < bridge->callback_count; i++)
        if (JS_IsFunction(bridge->context, bridge->callbacks[i])) live++;
    CAMLreturn(Val_int(live));
}

/* Limits exported so the OCaml side does not repeat them as literals; it
   asserts agreement with Plugin_protocol once at initialization. */
CAMLprim value logseq_quickjs_max_callbacks(value unit) {
    CAMLparam1(unit);
    CAMLreturn(Val_int(MAX_CALLBACKS));
}

CAMLprim value logseq_quickjs_max_calls(value unit) {
    CAMLparam1(unit);
    CAMLreturn(Val_int(MAX_CALLS));
}

CAMLprim value logseq_quickjs_max_wire_depth(value unit) {
    CAMLparam1(unit);
    CAMLreturn(Val_int(MAX_WIRE_DEPTH));
}

/* config is [| operation; arguments; callback_argument; entry_only; budget_class |]. */
CAMLprim value logseq_quickjs_add_method(value handle, value name, value config) {
    CAMLparam3(handle, name, config);
    if (Wosize_val(config) != 5) caml_invalid_argument("QuickJS host method config");
    int budget_class = Int_val(Field(config, 4));
    if (budget_class != BUDGET_RPC && budget_class != BUDGET_UI_TREE)
        caml_invalid_argument("QuickJS host method budget");
    Bridge *bridge = owned(handle);
    if (bridge->method_count >= MAX_HOST_METHODS)
        caml_invalid_argument("Too many QuickJS host methods");
    size_t length = caml_string_length(name);
    char *copy = malloc(length + 1);
    if (!copy) caml_raise_out_of_memory();
    memcpy(copy, String_val(name), length + 1);
    HostMethod *method = &bridge->methods[bridge->method_count++];
    method->name = copy;
    method->operation = Int_val(Field(config, 0));
    method->arguments = Int_val(Field(config, 1));
    method->callback_argument = Int_val(Field(config, 2));
    method->entry_only = Int_val(Field(config, 3)) != 0;
    method->budget_class = budget_class;
    CAMLreturn(Val_unit);
}

static value start_impl(value handle, value slot, int with_args, value payload) {
    CAMLparam3(handle, slot, payload);
    Bridge *bridge = owned(handle);
    if (bridge->active || JS_IsUndefined(bridge->handler)) CAMLreturn(Val_int(INVALID + 1));
    int selected = Int_val(slot);
    /* A released slot is not an error to the engine: it is a stale event for a
       control the plugin has already replaced, so fail closed instead of
       calling a hole. Slot 0 is the plugin entry point, not a callback. */
    if (selected < 0 || selected > bridge->callback_count ||
        (selected > 0 && !JS_IsFunction(bridge->context, bridge->callbacks[selected - 1])))
        CAMLreturn(Val_int(INVALID + 1));
    if (bridge->epoch == INT_MAX) CAMLreturn(Val_int(RESOURCE + 1));
    bridge->epoch++;
    bridge->active = 1;
    bridge->selected_slot = selected;
    bridge->calls = 0;
    bridge->execution = 0;
    /* Invocation failures are isolated and the runtime is reusable, so the
       error lattice and interrupt latch must not leak across epochs. */
    bridge->error = -1;
    bridge->interrupted = 0;
    /* 10s wall clock: this span includes host round-trips the plugin
       cannot control (db-worker queries behind startup indexing), and
       1s killed legitimate activations and rapid interaction chains on
       device. The 0.1s CPU execution budget remains the actual runaway
       guard. */
    bridge->wall_deadline = monotonic() + WALL_BUDGET;
    double before = enter(bridge, PUMP_SLICE);
    /* stop() rejects pending requests on a stale graph. Let their finally
       handlers release the old SDK host before the next DB callback runs.
       Old host functions already fail the epoch check. Charge cleanup to
       the same bounded job slice as ordinary promise continuations. */
    if (bridge->epoch > 1) {
        JSContext *job_context;
        while (JS_IsJobPending(bridge->runtime) && monotonic() < bridge->deadline) {
            if (JS_ExecutePendingJob(bridge->runtime, &job_context) < 0) {
                bridge->error = RUNTIME;
                break;
            }
        }
        if (JS_IsJobPending(bridge->runtime)) bridge->error = RESOURCE;
        if (bridge->error >= 0) {
            leave(bridge, before);
            clear_exception(bridge);
            CAMLreturn(Val_int(bridge->error + 1));
        }
    }
    JSValue host = JS_NewObjectProto(bridge->context, JS_NULL);
    if (JS_IsException(host)) bridge->error = RESOURCE;
    for (int i = 0; i < bridge->method_count && bridge->error < 0; i++) {
        HostMethod *method = &bridge->methods[i];
        JSValue data[] = {JS_NewInt32(bridge->context, bridge->epoch),
            JS_NewInt32(bridge->context, method->operation),
            JS_NewInt32(bridge->context, method->arguments),
            JS_NewInt32(bridge->context, method->callback_argument),
            JS_NewInt32(bridge->context, method->entry_only),
            JS_NewInt32(bridge->context, method->budget_class)};
        JSValue function = JS_NewCFunctionData(bridge->context, host_request,
            method->arguments, 0, 6, data);
        if (JS_IsException(function) || JS_DefinePropertyValueStr(bridge->context, host,
                method->name, function, JS_PROP_ENUMERABLE) < 0) bridge->error = RESOURCE;
    }
    if (bridge->error < 0) {
        JS_PreventExtensions(bridge->context, host);
        JSValue handler = selected == 0 ? bridge->handler : bridge->callbacks[selected - 1];
        if (with_args) {
            JSValue arguments[2];
            arguments[0] = host;
            arguments[1] = from_json(bridge->context, payload);
            if (JS_IsException(arguments[1])) bridge->error = RESOURCE;
            else {
                bridge->result = JS_Call(bridge->context, handler, JS_UNDEFINED, 2, arguments);
                JS_FreeValue(bridge->context, arguments[1]);
            }
        } else {
            bridge->result = JS_Call(bridge->context, handler, JS_UNDEFINED, 1, &host);
        }
        if (JS_IsException(bridge->result)) bridge->error = RUNTIME;
    }
    JS_FreeValue(bridge->context, host);
    leave(bridge, before);
    if (bridge->error >= 0) clear_exception(bridge);
    CAMLreturn(Val_int(bridge->error + 1));
}

CAMLprim value logseq_quickjs_start(value handle, value slot) {
    CAMLparam2(handle, slot);
    value result = start_impl(handle, slot, 0, Val_unit);
    CAMLreturn(result);
}

CAMLprim value logseq_quickjs_start_event(value handle, value slot, value payload) {
    CAMLparam3(handle, slot, payload);
    value result = start_impl(handle, slot, 1, payload);
    CAMLreturn(result);
}

static value failed_event(int error) {
    CAMLparam0(); CAMLlocal1(event);
    event = caml_alloc(1, 2); Store_field(event, 0, Val_int(error));
    CAMLreturn(event);
}

/* Poll outcomes. The two immediates must match the constant constructors of
   Quickjs_runtime.event in order: Waiting, then Jobs. Jobs tells the owner the
   engine still has work it can run by itself, so the next turn should follow
   immediately; Waiting means only a host reply can advance the activation, so
   the owner must not spin. */
enum { WAITING = 0, JOBS = 1 };

/* True while the engine holds jobs that a later turn can still run: the pump
   slice stops handing them over, it never discards them. */
static int jobs_pending(Bridge *bridge) {
    return JS_IsJobPending(bridge->runtime);
}

/* A cancellation waiter must be rejected by stop() but must not keep a
   successfully completed invocation waiting for its own cancellation. */
CAMLprim value logseq_quickjs_cancel_waiter(value handle, value request) {
    CAMLparam2(handle, request);
    Bridge *bridge = owned(handle);
    for (int i = 0; i < MAX_CALLS; i++) {
        Pending *pending = &bridge->pending[i];
        if (pending->state == 2 && pending->id == Int_val(request)) {
            pending->state = CANCEL_WAITER;
            break;
        }
    }
    CAMLreturn(Val_unit);
}

CAMLprim value logseq_quickjs_poll(value handle) {
    CAMLparam1(handle);
    CAMLlocal2(event, payload);
    Bridge *bridge = owned(handle);
    double before = enter(bridge, PUMP_SLICE);
    JSContext *job_context;
    for (int count = 0; count < 32 && bridge->error < 0 &&
         monotonic() < bridge->deadline && JS_IsJobPending(bridge->runtime); count++) {
        if (JS_ExecutePendingJob(bridge->runtime, &job_context) < 0) {
            bridge->error = RUNTIME;
            clear_exception(bridge);
        }
    }
    leave(bridge, before);
    if (bridge->error >= 0) CAMLreturn(failed_event(bridge->error));
    for (int i = 0; i < MAX_CALLS; i++) if (bridge->pending[i].state == 1) {
        Pending *pending = &bridge->pending[i];
        const WireLimits *limits = pending->budget_class == BUDGET_UI_TREE
            ? &bridge->ui_limits : &bridge->rpc_limits;
        Budget budget = {0};
        double marshal_cpu_before = thread_cpu();
        payload = to_json(bridge, pending->arguments, 0, &budget, limits);
        bridge->execution += thread_cpu() - marshal_cpu_before;
        if (bridge->interrupted || bridge->execution >= CPU_BUDGET ||
            monotonic() >= bridge->wall_deadline) {
            bridge->error = RESOURCE;
            if (JS_HasException(bridge->context)) clear_exception(bridge);
            CAMLreturn(failed_event(bridge->error));
        }
        if (bridge->error >= 0) {
            int err = bridge->error;
            if ((err == INVALID || err == RESOURCE) &&
                !budget.fatal && !JS_HasException(bridge->context)) {
                /* Marshaling validation/budget rejections belong to this single
                   host request: settle only its promise and keep the runtime
                   recoverable. True runaway guards (CPU/wall deadlines, OOM,
                   interrupted execution) remain fatal above/below. */
                bridge->error = -1;
                payload = Val_unit;
                if (pending->callback_slot) {
                    release_callback_slot(bridge, pending->callback_slot);
                    pending->callback_slot = 0;
                }
                JS_FreeValue(bridge->context, pending->arguments);
                pending->arguments = JS_UNDEFINED;
                double reject_before = enter(bridge, PUMP_SLICE);
                JSValue reason = JS_NewString(bridge->context, error_names[err]);
                JSValue call_result = JS_IsException(reason) ? JS_EXCEPTION :
                    JS_Call(bridge->context, pending->reject, JS_UNDEFINED, 1, &reason);
                JS_FreeValue(bridge->context, reason);
                if (JS_IsException(call_result)) {
                    bridge->error = RUNTIME;
                    clear_exception(bridge);
                }
                JS_FreeValue(bridge->context, call_result);
                JS_FreeValue(bridge->context, pending->resolve);
                JS_FreeValue(bridge->context, pending->reject);
                pending->resolve = JS_UNDEFINED;
                pending->reject = JS_UNDEFINED;
                pending->state = 0;
                leave(bridge, reject_before);
                if (bridge->error >= 0) CAMLreturn(failed_event(bridge->error));
                continue;
            }
            if (JS_HasException(bridge->context)) clear_exception(bridge);
            CAMLreturn(failed_event(bridge->error));
        }
        JS_FreeValue(bridge->context, pending->arguments);
        pending->arguments = JS_UNDEFINED;
        pending->state = 2;
        event = caml_alloc(3, 0);
        Store_field(event, 0, Val_int(pending->id));
        Store_field(event, 1, Val_int(pending->operation));
        Store_field(event, 2, payload);
        CAMLreturn(event);
    }
    int state = JS_PromiseState(bridge->context, bridge->result);
    if (state == JS_PROMISE_PENDING)
        CAMLreturn(Val_int(jobs_pending(bridge) ? JOBS : WAITING));
    JSValue result = state < 0 ? JS_DupValue(bridge->context, bridge->result)
                              : JS_PromiseResult(bridge->context, bridge->result);
    if (state == JS_PROMISE_REJECTED) {
        bridge->error = RUNTIME;
        classify_error(bridge, result);
        JS_FreeValue(bridge->context, result);
        CAMLreturn(failed_event(bridge->error));
    }
    int pending = jobs_pending(bridge);
    for (int i = 0; i < MAX_CALLS; i++) {
        if (bridge->pending[i].state != CANCEL_WAITER) pending |= bridge->pending[i].state;
    }
    if (pending) {
        JS_FreeValue(bridge->context, result);
        CAMLreturn(Val_int(jobs_pending(bridge) ? JOBS : WAITING));
    }
    Budget budget = {0};
    double result_cpu_before = thread_cpu();
    payload = to_json(bridge, result, 0, &budget, &bridge->rpc_limits);
    bridge->execution += thread_cpu() - result_cpu_before;
    JS_FreeValue(bridge->context, result);
    if (bridge->interrupted || bridge->execution >= CPU_BUDGET ||
        monotonic() >= bridge->wall_deadline)
        bridge->error = RESOURCE;
    if (bridge->error >= 0) {
        if (JS_HasException(bridge->context)) clear_exception(bridge);
        CAMLreturn(failed_event(bridge->error));
    }
    event = caml_alloc(1, 1); Store_field(event, 0, payload);
    CAMLreturn(event);
}

CAMLprim value logseq_quickjs_complete(value handle, value request, value success, value payload) {
    CAMLparam4(handle, request, success, payload);
    Bridge *bridge = owned(handle);
    for (int i = 0; i < MAX_CALLS; i++) {
        Pending *pending = &bridge->pending[i];
        if (pending->state == 2 && pending->id == Int_val(request)) {
            double before = enter(bridge, PUMP_SLICE);
            JSValue argument = from_json(bridge->context, payload);
            JSValue function = Bool_val(success) ? pending->resolve : pending->reject;
            JSValue result = JS_IsException(argument) ? JS_EXCEPTION :
                JS_Call(bridge->context, function, JS_UNDEFINED, 1, &argument);
            JS_FreeValue(bridge->context, argument);
            if (JS_IsException(result)) { bridge->error = RUNTIME; clear_exception(bridge); }
            JS_FreeValue(bridge->context, result);
            JS_FreeValue(bridge->context, pending->resolve);
            JS_FreeValue(bridge->context, pending->reject);
            pending->resolve = JS_UNDEFINED;
            pending->reject = JS_UNDEFINED;
            pending->callback_slot = 0;
            pending->state = 0;
            leave(bridge, before);
            break;
        }
    }
    CAMLreturn(Val_unit);
}

CAMLprim value logseq_quickjs_stop(value handle) {
    CAMLparam1(handle);
    stop(owned(handle));
    CAMLreturn(Val_unit);
}

CAMLprim value logseq_quickjs_close(value handle) {
    CAMLparam1(handle);
    if (*(Bridge **)Data_custom_val(handle)) {
        Bridge *bridge = owned(handle);
        *(Bridge **)Data_custom_val(handle) = NULL;
        destroy(bridge);
    }
    CAMLreturn(Val_unit);
}


/* Small persistent evaluator used by built-in native renderers. Unlike the
   plugin bridge above, this API evaluates trusted application-owned source
   synchronously and returns only strings. */
typedef struct {
    JSRuntime *runtime;
    JSContext *context;
} EvalRuntime;

static void eval_finalize_runtime(value handle) {
    EvalRuntime *eval = *(EvalRuntime **)Data_custom_val(handle);
    if (!eval) return;
    *(EvalRuntime **)Data_custom_val(handle) = NULL;
    if (eval->context) JS_FreeContext(eval->context);
    if (eval->runtime) JS_FreeRuntime(eval->runtime);
    free(eval);
}

static struct custom_operations eval_operations = {
    .identifier = "logseq.quickjs.eval.v1",
    .finalize = eval_finalize_runtime,
    .compare = custom_compare_default,
    .hash = custom_hash_default,
    .serialize = custom_serialize_default,
    .deserialize = custom_deserialize_default,
    .compare_ext = custom_compare_ext_default,
    .fixed_length = custom_fixed_length_default
};

CAMLprim value logseq_qjs_create(value unit) {
    CAMLparam1(unit);
    CAMLlocal1(handle);
    EvalRuntime *eval = calloc(1, sizeof(EvalRuntime));
    if (!eval) caml_raise_out_of_memory();
    eval->runtime = JS_NewRuntime();
    if (eval->runtime) eval->context = JS_NewContext(eval->runtime);
    if (!eval->runtime || !eval->context) {
        if (eval->context) JS_FreeContext(eval->context);
        if (eval->runtime) JS_FreeRuntime(eval->runtime);
        free(eval);
        caml_raise_out_of_memory();
    }
    handle = caml_alloc_custom(&eval_operations, sizeof(EvalRuntime *), 0, 1);
    *(EvalRuntime **)Data_custom_val(handle) = eval;
    CAMLreturn(handle);
}

static void eval_throw_exception(JSContext *context) {
    JSValue exception = JS_GetException(context);
    const char *text = JS_ToCString(context, exception);
    char message[1024];
    snprintf(message, sizeof(message), "QuickJS evaluation failed: %s",
             text ? text : "unknown error");
    if (text) JS_FreeCString(context, text);
    JS_FreeValue(context, exception);
    caml_failwith(message);
}

CAMLprim value logseq_qjs_eval(value handle, value source) {
    CAMLparam2(handle, source);
    CAMLlocal1(copy);
    EvalRuntime *eval = *(EvalRuntime **)Data_custom_val(handle);
    if (!eval) caml_invalid_argument("Closed QuickJS evaluator");
    size_t length = caml_string_length(source);
    JSValue result = JS_Eval(eval->context, String_val(source), length,
                             "logseq-native.js", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(result)) eval_throw_exception(eval->context);
    size_t out_length = 0;
    const char *text = JS_ToCStringLen(eval->context, &out_length, result);
    if (!text) {
        JS_FreeValue(eval->context, result);
        eval_throw_exception(eval->context);
    }
    copy = caml_alloc_initialized_string(out_length, text);
    JS_FreeCString(eval->context, text);
    JS_FreeValue(eval->context, result);
    CAMLreturn(copy);
}

CAMLprim value logseq_qjs_close(value handle) {
    CAMLparam1(handle);
    EvalRuntime *eval = *(EvalRuntime **)Data_custom_val(handle);
    if (eval) {
        *(EvalRuntime **)Data_custom_val(handle) = NULL;
        if (eval->context) JS_FreeContext(eval->context);
        if (eval->runtime) JS_FreeRuntime(eval->runtime);
        free(eval);
    }
    CAMLreturn(Val_unit);
}

/* Invoke the linked bundle without compiling source on every layout pass.
   Graph and pane values enter the runtime exclusively as data. */
CAMLprim value logseq_qjs_workspace(value handle, value request) {
    CAMLparam2(handle, request);
    CAMLlocal1(copy);
    EvalRuntime *eval = *(EvalRuntime **)Data_custom_val(handle);
    if (!eval) caml_invalid_argument("Closed workspace runtime");
    JSContext *ctx = eval->context;
    JS_UpdateStackTop(eval->runtime);
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue sdk = JS_GetPropertyStr(ctx, global, "LogseqCore");
    JS_FreeValue(ctx, global);
    if (JS_IsException(sdk)) eval_throw_exception(ctx);
    JSValue arg = JS_NewStringLen(ctx, String_val(request), caml_string_length(request));
    if (JS_IsException(arg)) {
        JS_FreeValue(ctx, sdk);
        eval_throw_exception(ctx);
    }
    JSValue dispatch = JS_GetPropertyStr(ctx, sdk, "dispatch");
    JSValue result = JS_IsException(dispatch) ? JS_EXCEPTION
        : JS_Call(ctx, dispatch, sdk, 1, &arg);
    JS_FreeValue(ctx, dispatch);
    JS_FreeValue(ctx, arg);
    JS_FreeValue(ctx, sdk);
    if (JS_IsException(result)) eval_throw_exception(ctx);
    if (!JS_IsString(result)) {
        JS_FreeValue(ctx, result);
        caml_failwith("Workspace did not return JSON");
    }
    size_t len;
    const char *text = JS_ToCStringLen(ctx, &len, result);
    JS_FreeValue(ctx, result);
    if (!text) eval_throw_exception(ctx);
    copy = caml_alloc_initialized_string(len, text);
    JS_FreeCString(ctx, text);
    CAMLreturn(copy);
}
