#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

#if defined(_WIN32)
#define COBJMACROS
#include <windows.h>
#include <netlistmgr.h>
#elif defined(__linux__) || defined(__APPLE__)
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdbool.h>

static bool has_usable_address(const struct sockaddr *address) {
  if (address == NULL) return false;
  if (address->sa_family == AF_INET) {
    const struct sockaddr_in *in = (const struct sockaddr_in *)address;
    const uint32_t ip = ntohl(in->sin_addr.s_addr);
    return ip != INADDR_ANY && (ip >> 24) != 127 && (ip >> 16) != 0xa9fe;
  }
  if (address->sa_family == AF_INET6) {
    const struct sockaddr_in6 *in = (const struct sockaddr_in6 *)address;
    return !IN6_IS_ADDR_UNSPECIFIED(&in->sin6_addr) &&
           !IN6_IS_ADDR_LOOPBACK(&in->sin6_addr) &&
           !IN6_IS_ADDR_LINKLOCAL(&in->sin6_addr);
  }
  return false;
}
#endif

CAMLprim value logseq_native_process_id(value process) {
#if defined(_WIN32)
  /* OCaml's Windows create_process returns a HANDLE for waitpid. */
  DWORD pid = GetProcessId((HANDLE)Long_val(process));
  if (pid == 0) caml_failwith("Could not read the db-worker process ID");
  return Val_long(pid);
#else
  return process;
#endif
}

CAMLprim value logseq_native_network_online(value unit) {
  (void)unit;
#if defined(_WIN32)
  HRESULT init = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  if (FAILED(init) && init != RPC_E_CHANGED_MODE) return Val_none;
  VARIANT_BOOL connected = VARIANT_FALSE;
  INetworkListManager *manager = NULL;
  HRESULT status = CoCreateInstance(&CLSID_NetworkListManager, NULL, CLSCTX_ALL,
                                    &IID_INetworkListManager, (void **)&manager);
  if (SUCCEEDED(status)) {
    // A connection to a local network is enough for navigator.onLine.
    status = INetworkListManager_IsConnected(manager, &connected);
    INetworkListManager_Release(manager);
  }
  if (SUCCEEDED(init)) CoUninitialize();
  if (FAILED(status)) return Val_none;
  return caml_alloc_some(Val_bool(connected != VARIANT_FALSE));
#elif defined(__linux__) || defined(__APPLE__)
  struct ifaddrs *interfaces;
  if (getifaddrs(&interfaces) != 0) return Val_none;

  // Like navigator.onLine, an active local network is enough. This does
  // not probe DNS or require a route to the Internet.
  bool online = false;
  const unsigned int link_flags = IFF_UP | IFF_RUNNING | IFF_LOOPBACK;
  for (const struct ifaddrs *it = interfaces; it != NULL; it = it->ifa_next) {
    if ((it->ifa_flags & link_flags) == (IFF_UP | IFF_RUNNING) &&
        has_usable_address(it->ifa_addr)) {
      online = true;
      break;
    }
  }
  freeifaddrs(interfaces);
  return caml_alloc_some(Val_bool(online));
#else
  return caml_alloc_some(Val_true);
#endif
}

/* Progressive plugin stream transport. POSIX uses the same runtime-dlopened
   libcurl easy interface as lui_plugin_fetch, but body bytes are delivered
   through OCaml callbacks as libcurl's write callback receives them instead
   of being accumulated into a response buffer. Windows currently reports the
   progressive transport unavailable; callers retain the buffered transport
   there. */
#if defined(__APPLE__) || defined(__linux__)

#include <caml/callback.h>
#include <caml/memory.h>
#include <caml/threads.h>
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>
#include <stdlib.h>

typedef void LOGSEQ_CURL;
typedef int LOGSEQ_CURLcode;
struct logseq_curl_slist {
  char *data;
  struct logseq_curl_slist *next;
};

#define LOGSEQ_CURLOPT_WRITEDATA      10001
#define LOGSEQ_CURLOPT_URL            10002
#define LOGSEQ_CURLOPT_ERRORBUFFER    10010
#define LOGSEQ_CURLOPT_WRITEFUNCTION  20011
#define LOGSEQ_CURLOPT_USERAGENT      10018
#define LOGSEQ_CURLOPT_HTTPHEADER     10023
#define LOGSEQ_CURLOPT_HEADERDATA     10029
#define LOGSEQ_CURLOPT_HEADERFUNCTION 20079
#define LOGSEQ_CURLOPT_CUSTOMREQUEST  10036
#define LOGSEQ_CURLOPT_FOLLOWLOCATION 52
#define LOGSEQ_CURLOPT_POSTFIELDSIZE  60
#define LOGSEQ_CURLOPT_NOSIGNAL       99
#define LOGSEQ_CURLOPT_MAXREDIRS      68
#define LOGSEQ_CURLOPT_TIMEOUT_MS     155
#define LOGSEQ_CURLOPT_CONNECTTIMEOUT_MS 156
#define LOGSEQ_CURLOPT_POSTFIELDS       10015
#define LOGSEQ_CURLINFO_RESPONSE_CODE 0x200002
#define LOGSEQ_STREAM_MAX_WIRE_BYTES (32u * 1024u * 1024u)

static LOGSEQ_CURL *(*logseq_curl_easy_init)(void) = 0;
static LOGSEQ_CURLcode (*logseq_curl_easy_setopt)(LOGSEQ_CURL *, int, ...) = 0;
static LOGSEQ_CURLcode (*logseq_curl_easy_perform)(LOGSEQ_CURL *) = 0;
static LOGSEQ_CURLcode (*logseq_curl_easy_getinfo)(LOGSEQ_CURL *, int, ...) = 0;
static const char *(*logseq_curl_easy_strerror)(LOGSEQ_CURLcode) = 0;
static void (*logseq_curl_easy_cleanup)(LOGSEQ_CURL *) = 0;
static struct logseq_curl_slist *(*logseq_curl_slist_append)(struct logseq_curl_slist *, const char *) = 0;
static void (*logseq_curl_slist_free_all)(struct logseq_curl_slist *) = 0;

static pthread_once_t logseq_curl_once = PTHREAD_ONCE_INIT;
static int logseq_curl_ready = 0;

static int logseq_curl_sym(void *handle, const char *name, void **out) {
  *out = dlsym(handle, name);
  return *out != 0;
}

static void logseq_curl_load_once(void) {
  static const char *names[] = {
#if defined(__APPLE__)
    "libcurl.4.dylib", "libcurl.dylib", "/usr/lib/libcurl.dylib",
#else
    "libcurl.so.4", "libcurl.so",
#endif
    0
  };
  void *handle = 0;
  for (int i = 0; names[i] && !handle; i++)
    handle = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
  if (!handle) return;
  int ok = 1;
  ok &= logseq_curl_sym(handle, "curl_easy_init", (void **)&logseq_curl_easy_init);
  ok &= logseq_curl_sym(handle, "curl_easy_setopt", (void **)&logseq_curl_easy_setopt);
  ok &= logseq_curl_sym(handle, "curl_easy_perform", (void **)&logseq_curl_easy_perform);
  ok &= logseq_curl_sym(handle, "curl_easy_getinfo", (void **)&logseq_curl_easy_getinfo);
  ok &= logseq_curl_sym(handle, "curl_easy_strerror", (void **)&logseq_curl_easy_strerror);
  ok &= logseq_curl_sym(handle, "curl_easy_cleanup", (void **)&logseq_curl_easy_cleanup);
  ok &= logseq_curl_sym(handle, "curl_slist_append", (void **)&logseq_curl_slist_append);
  ok &= logseq_curl_sym(handle, "curl_slist_free_all", (void **)&logseq_curl_slist_free_all);
  logseq_curl_ready = ok;
}

static int logseq_curl_resolve(void) {
  pthread_once(&logseq_curl_once, logseq_curl_load_once);
  return logseq_curl_ready;
}

struct logseq_stream_buf {
  char *bytes;
  size_t length;
  size_t capacity;
  int failed;
};

static int logseq_stream_append(struct logseq_stream_buf *buffer, const char *bytes, size_t length) {
  if (buffer->failed) return 0;
  if (length > LOGSEQ_STREAM_MAX_WIRE_BYTES || buffer->length + length > LOGSEQ_STREAM_MAX_WIRE_BYTES) {
    buffer->failed = 1;
    return 0;
  }
  if (buffer->length + length > buffer->capacity) {
    size_t capacity = buffer->capacity ? buffer->capacity : 4096;
    while (capacity < buffer->length + length) capacity *= 2;
    char *next = (char *)realloc(buffer->bytes, capacity);
    if (!next) {
      buffer->failed = 1;
      return 0;
    }
    buffer->bytes = next;
    buffer->capacity = capacity;
  }
  memcpy(buffer->bytes + buffer->length, bytes, length);
  buffer->length += length;
  return 1;
}

enum logseq_stream_node_kind {
  LOGSEQ_STREAM_NODE_HEADERS,
  LOGSEQ_STREAM_NODE_CHUNK
};

struct logseq_stream_node {
  struct logseq_stream_node *next;
  enum logseq_stream_node_kind kind;
  size_t sequence;
  size_t length;
  char bytes[];
};

struct logseq_stream_exchange {
  pthread_mutex_t lock;
  pthread_cond_t available;
  pthread_cond_t consumed;
  struct logseq_stream_node *head;
  struct logseq_stream_node *tail;
  size_t next_sequence;
  size_t completed_sequence;
  int producer_done;
  int abort;
};

struct logseq_stream_job {
  LOGSEQ_CURL *curl;
  char *body_copy;
  struct logseq_curl_slist *header_list;
  char error_buffer[256];
  struct logseq_stream_exchange exchange;
  struct logseq_stream_buf headers;
  struct logseq_stream_buf header_block;
  size_t body_bytes;
  int transport_failed;
  int consumer_failed;
  LOGSEQ_CURLcode rc;
  long status;
};

static void logseq_stream_abort(struct logseq_stream_job *job);

/* libcurl invokes its callbacks on this raw producer pthread, which never
   enters OCaml. It copies each wire chunk into a handoff node and waits
   until the registered OCaml consumer has delivered it, preserving
   incremental backpressure without reentering the runtime inside curl. */
static int logseq_stream_enqueue(struct logseq_stream_job *job,
                                 enum logseq_stream_node_kind kind,
                                 const char *bytes, size_t length) {
  struct logseq_stream_exchange *exchange = &job->exchange;
  struct logseq_stream_node *node =
    (struct logseq_stream_node *)malloc(sizeof(*node) + length);
  if (!node) {
    job->transport_failed = 1;
    logseq_stream_abort(job);
    return 0;
  }
  node->next = NULL;
  node->kind = kind;
  node->length = length;
  if (length) memcpy(node->bytes, bytes, length);

  pthread_mutex_lock(&exchange->lock);
  node->sequence = ++exchange->next_sequence;
  if (exchange->abort) {
    pthread_mutex_unlock(&exchange->lock);
    free(node);
    return 0;
  }
  if (exchange->tail) exchange->tail->next = node;
  else exchange->head = node;
  exchange->tail = node;
  pthread_cond_broadcast(&exchange->available);
  while (!exchange->abort && exchange->completed_sequence < node->sequence)
    pthread_cond_wait(&exchange->consumed, &exchange->lock);
  int ok = !exchange->abort;
  pthread_mutex_unlock(&exchange->lock);
  return ok;
}

static void logseq_stream_abort(struct logseq_stream_job *job) {
  pthread_mutex_lock(&job->exchange.lock);
  job->exchange.abort = 1;
  pthread_cond_broadcast(&job->exchange.available);
  pthread_cond_broadcast(&job->exchange.consumed);
  pthread_mutex_unlock(&job->exchange.lock);
}

static size_t logseq_stream_header_cb(char *bytes, size_t size, size_t nmemb, void *userdata) {
  struct logseq_stream_job *job = (struct logseq_stream_job *)userdata;
  size_t length = size * nmemb;
  if (!logseq_stream_append(&job->headers, bytes, length) ||
      !logseq_stream_append(&job->header_block, bytes, length)) {
    job->transport_failed = 1;
    logseq_stream_abort(job);
    return 0;
  }
  int block_end = (length == 1 && bytes[0] == '\n') ||
                  (length == 2 && bytes[0] == '\r' && bytes[1] == '\n');
  if (block_end) {
    if (!logseq_stream_enqueue(job, LOGSEQ_STREAM_NODE_HEADERS,
                               job->header_block.bytes ? job->header_block.bytes : "",
                               job->header_block.length)) {
      job->transport_failed = 1;
      logseq_stream_abort(job);
      return 0;
    }
    job->header_block.length = 0;
  }
  return length;
}

static size_t logseq_stream_body_cb(char *bytes, size_t size, size_t nmemb, void *userdata) {
  struct logseq_stream_job *job = (struct logseq_stream_job *)userdata;
  size_t length = size * nmemb;
  if (length > LOGSEQ_STREAM_MAX_WIRE_BYTES ||
      job->body_bytes + length > LOGSEQ_STREAM_MAX_WIRE_BYTES) {
    job->transport_failed = 1;
    logseq_stream_abort(job);
    return 0;
  }
  job->body_bytes += length;
  if (!logseq_stream_enqueue(job, LOGSEQ_STREAM_NODE_CHUNK, bytes, length)) {
    job->transport_failed = 1;
    logseq_stream_abort(job);
    return 0;
  }
  return length;
}

static void *logseq_stream_produce(void *userdata) {
  struct logseq_stream_job *job = (struct logseq_stream_job *)userdata;
  job->rc = logseq_curl_easy_perform(job->curl);
  logseq_curl_easy_getinfo(job->curl, LOGSEQ_CURLINFO_RESPONSE_CODE, &job->status);
  logseq_curl_easy_cleanup(job->curl);
  job->curl = NULL;
  free(job->body_copy);
  job->body_copy = NULL;
  if (job->header_list) {
    logseq_curl_slist_free_all(job->header_list);
    job->header_list = NULL;
  }
  pthread_mutex_lock(&job->exchange.lock);
  job->exchange.producer_done = 1;
  pthread_cond_broadcast(&job->exchange.available);
  pthread_mutex_unlock(&job->exchange.lock);
  return NULL;
}

/* OCaml values are allocated and callbacks invoked only while the calling
   registered thread owns the runtime; the runtime is released only while
   waiting in the pthread condition variable or joining the producer.
   Callback parameters are roots too: allocating the chunk string can run
   the copying minor GC, which updates rooted cells but cannot rewrite an
   unrooted C parameter copy. */
static int logseq_stream_call(value callback, const char *bytes, size_t length) {
  CAMLparam1(callback);
  CAMLlocal2(text, result);
  text = caml_alloc_initialized_string((mlsize_t)length, bytes ? bytes : "");
  result = caml_callback_exn(callback, text);
  int ok = !Is_exception_result(result);
  if (!ok) (void)Extract_exception(result);
  CAMLreturnT(int, ok);
}

static struct logseq_stream_node *logseq_stream_pop(struct logseq_stream_job *job) {
  struct logseq_stream_exchange *exchange = &job->exchange;
  pthread_mutex_lock(&exchange->lock);
  while (!exchange->head && !exchange->producer_done && !exchange->abort)
    pthread_cond_wait(&exchange->available, &exchange->lock);
  struct logseq_stream_node *node = exchange->head;
  if (node) {
    exchange->head = node->next;
    if (!exchange->head) exchange->tail = NULL;
  }
  pthread_mutex_unlock(&exchange->lock);
  return node;
}

static void logseq_stream_consume(struct logseq_stream_job *job,
                                  value on_headers, value on_chunk) {
  CAMLparam2(on_headers, on_chunk);
  for (;;) {
    caml_release_runtime_system();
    struct logseq_stream_node *node = logseq_stream_pop(job);
    caml_acquire_runtime_system();
    if (!node) break;
    value callback = node->kind == LOGSEQ_STREAM_NODE_HEADERS ? on_headers : on_chunk;
    size_t sequence = node->sequence;
    int ok = logseq_stream_call(callback, node->bytes, node->length);
    free(node);
    pthread_mutex_lock(&job->exchange.lock);
    job->exchange.completed_sequence = sequence;
    if (!ok) {
      job->consumer_failed = 1;
      job->exchange.abort = 1;
      pthread_cond_broadcast(&job->exchange.available);
    }
    pthread_cond_broadcast(&job->exchange.consumed);
    pthread_mutex_unlock(&job->exchange.lock);
    if (!ok) break;
  }
  CAMLreturn0;
}

CAMLprim value logseq_plugin_stream_available(value unit) {
  CAMLparam1(unit);
  CAMLreturn(Val_bool(logseq_curl_resolve()));
}

static value logseq_stream_perform_impl(value v_url, value v_method, value v_headers,
                                        value v_body, value v_timeout,
                                        value v_on_headers, value v_on_chunk) {
  CAMLparam5(v_url, v_method, v_headers, v_body, v_timeout);
  CAMLxparam2(v_on_headers, v_on_chunk);
  CAMLlocal3(v_error, v_raw_headers, v_result);

  if (!logseq_curl_resolve())
    caml_failwith("plugin stream transport: libcurl not available");

  struct logseq_stream_job job;
  memset(&job, 0, sizeof(job));
  pthread_mutex_init(&job.exchange.lock, NULL);
  pthread_cond_init(&job.exchange.available, NULL);
  pthread_cond_init(&job.exchange.consumed, NULL);

  job.curl = logseq_curl_easy_init();
  if (!job.curl) {
    pthread_cond_destroy(&job.exchange.consumed);
    pthread_cond_destroy(&job.exchange.available);
    pthread_mutex_destroy(&job.exchange.lock);
    caml_failwith("plugin stream transport: curl_easy_init failed");
  }

  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_ERRORBUFFER, job.error_buffer);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_URL, String_val(v_url));
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_CUSTOMREQUEST, String_val(v_method));
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_WRITEFUNCTION, logseq_stream_body_cb);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_WRITEDATA, &job);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_HEADERFUNCTION, logseq_stream_header_cb);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_HEADERDATA, &job);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_NOSIGNAL, 1L);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_USERAGENT, "logseq-plugin-stream/1");
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_FOLLOWLOCATION, 0L);
  logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_MAXREDIRS, 0L);
  long timeout_ms = Int64_val(v_timeout);
  if (timeout_ms > 0) {
    logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_TIMEOUT_MS, timeout_ms);
    logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_CONNECTTIMEOUT_MS, timeout_ms);
  }

  LOGSEQ_CURLcode rc = 0;
  mlsize_t body_length = caml_string_length(v_body);
  if (body_length > 0) {
    job.body_copy = (char *)malloc((size_t)body_length);
    if (!job.body_copy) {
      logseq_curl_easy_cleanup(job.curl);
      pthread_cond_destroy(&job.exchange.consumed);
      pthread_cond_destroy(&job.exchange.available);
      pthread_mutex_destroy(&job.exchange.lock);
      caml_failwith("plugin stream transport: out of memory");
    }
    memcpy(job.body_copy, String_val(v_body), (size_t)body_length);
    rc = logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_POSTFIELDSIZE, (long)body_length);
    if (rc == 0)
      rc = logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_POSTFIELDS, job.body_copy);
  }
  mlsize_t header_count = Wosize_val(v_headers);
  for (mlsize_t i = 0; i < header_count; i++)
    job.header_list = logseq_curl_slist_append(job.header_list, String_val(Field(v_headers, i)));
  if (job.header_list) logseq_curl_easy_setopt(job.curl, LOGSEQ_CURLOPT_HTTPHEADER, job.header_list);

  pthread_t producer;
  int producer_started = 0;
  if (rc == 0) {
    producer_started = pthread_create(&producer, NULL, logseq_stream_produce, &job) == 0;
    if (producer_started) logseq_stream_consume(&job, v_on_headers, v_on_chunk);
    else rc = -1;
  }

  if (producer_started) {
    caml_release_runtime_system();
    pthread_join(producer, NULL);
    caml_acquire_runtime_system();
  } else {
    logseq_curl_easy_cleanup(job.curl);
    free(job.body_copy);
    if (job.header_list) logseq_curl_slist_free_all(job.header_list);
  }

  int ok = producer_started && job.rc == 0 && !job.consumer_failed &&
           !job.transport_failed && !job.headers.failed && !job.header_block.failed;
  if (job.consumer_failed)
    v_error = caml_copy_string("plugin stream callback failed");
  else if (job.transport_failed || job.headers.failed || job.header_block.failed)
    v_error = caml_copy_string("plugin stream response exceeds transport cap");
  else if (!producer_started)
    v_error = caml_copy_string("plugin stream transport: producer thread failed");
  else if (job.rc != 0) {
    const char *message = job.error_buffer[0] ? job.error_buffer : logseq_curl_easy_strerror(job.rc);
    v_error = caml_copy_string(message);
  } else
    v_error = caml_copy_string("");

  v_raw_headers = caml_alloc_initialized_string((mlsize_t)job.headers.length,
                                                job.headers.bytes ? job.headers.bytes : "");
  free(job.headers.bytes);
  free(job.header_block.bytes);
  pthread_cond_destroy(&job.exchange.consumed);
  pthread_cond_destroy(&job.exchange.available);
  pthread_mutex_destroy(&job.exchange.lock);
  v_result = caml_alloc_tuple(4);
  Store_field(v_result, 0, Val_bool(ok));
  Store_field(v_result, 1, Val_long(job.status));
  Store_field(v_result, 2, v_error);
  Store_field(v_result, 3, v_raw_headers);
  CAMLreturn(v_result);
}

CAMLprim value logseq_plugin_stream_perform(value v_url, value v_method, value v_headers,
                                            value v_body, value v_timeout,
                                            value v_on_headers, value v_on_chunk) {
  return logseq_stream_perform_impl(v_url, v_method, v_headers, v_body, v_timeout,
                                    v_on_headers, v_on_chunk);
}

CAMLprim value logseq_plugin_stream_perform_bc(value *argv, int argn) {
  if (argn != 7) caml_invalid_argument("logseq_plugin_stream_perform");
  return logseq_stream_perform_impl(argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6]);
}

#else

CAMLprim value logseq_plugin_stream_available(value unit) {
  CAMLparam1(unit);
  CAMLreturn(Val_false);
}

CAMLprim value logseq_plugin_stream_perform(value v_url, value v_method, value v_headers,
                                            value v_body, value v_timeout,
                                            value v_on_headers, value v_on_chunk) {
  CAMLparam5(v_url, v_method, v_headers, v_body, v_timeout);
  CAMLxparam2(v_on_headers, v_on_chunk);
  caml_failwith("plugin stream transport unavailable on this platform");
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_plugin_stream_perform_bc(value *argv, int argn) {
  (void)argv;
  (void)argn;
  caml_failwith("plugin stream transport unavailable on this platform");
  return Val_unit;
}

#endif
