#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>

#if defined(_WIN32)
#define COBJMACROS
#include <caml/unixsupport.h>
#include <mstcpip.h>
#include <windows.h>
#include <netlistmgr.h>
#include <shlobj.h>
#include <caml/osdeps.h>
#include <caml/threads.h>
#elif defined(__linux__) || defined(__APPLE__)
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdbool.h>
#include <sys/types.h>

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

#ifndef _WIN32
#include <sys/utsname.h>
#endif

CAMLprim value logseq_native_unix_system_name(value unit) {
  (void)unit;
#ifdef _WIN32
  caml_invalid_argument("Unix system name is unavailable on Windows");
#else
  struct utsname info;
  if (uname(&info) < 0) caml_failwith("Could not identify the native operating system");
  return caml_copy_string(info.sysname);
#endif
}

CAMLprim value logseq_native_reveal_in_explorer(value path) {
#if defined(_WIN32)
  wchar_t *filename = caml_stat_strdup_to_utf16(String_val(path));
  caml_enter_blocking_section();
  HRESULT init = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  HRESULT status = init;
  if (SUCCEEDED(init) || init == RPC_E_CHANGED_MODE) {
    PIDLIST_ABSOLUTE item = NULL;
    status = SHParseDisplayName(filename, NULL, &item, 0, NULL);
    if (SUCCEEDED(status)) {
      // A single absolute item with zero children selects it in its parent.
      status = SHOpenFolderAndSelectItems(item, 0, NULL, 0);
      CoTaskMemFree(item);
    }
    if (SUCCEEDED(init)) CoUninitialize();
  }
  caml_stat_free(filename);
  caml_leave_blocking_section();
  if (FAILED(status)) caml_failwith("Could not select the asset in Explorer");
  return Val_unit;
#else
  (void)path;
  caml_invalid_argument("Explorer is only available on Windows");
#endif
}

CAMLprim value logseq_native_prepare_worker_probe(value fd) {
#if defined(_WIN32)
  /* Windows retries even a refused loopback connection for about two
     seconds. A stale registry entry should cost one SYN. */
  TCP_INITIAL_RTO_PARAMETERS options = {
    TCP_INITIAL_RTO_DEFAULT_RTT, TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS
  };
  DWORD bytes;
  if (WSAIoctl(Socket_val(fd), SIO_TCP_INITIAL_RTO, &options, sizeof(options),
               NULL, 0, &bytes, NULL, NULL) == SOCKET_ERROR) {
    caml_win32_maperr(WSAGetLastError());
    caml_uerror("SIO_TCP_INITIAL_RTO", Nothing);
  }
#else
  (void)fd;
#endif
  return Val_unit;
}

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

CAMLprim value logseq_native_process_exited(value process_id) {
#if defined(_WIN32)
  HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)Long_val(process_id));
  if (process == NULL)
    return Val_bool(GetLastError() == ERROR_INVALID_PARAMETER);
  DWORD status = WaitForSingleObject(process, 0);
  CloseHandle(process);
  return Val_bool(status == WAIT_OBJECT_0);
#else
  if (kill((pid_t)Long_val(process_id), 0) == 0) return Val_false;
  return Val_bool(errno == ESRCH);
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
#define LOGSEQ_CURLOPT_NOBODY         44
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

struct logseq_stream_state {
  value on_headers;
  value on_chunk;
  struct logseq_stream_buf headers;
  struct logseq_stream_buf header_block;
  size_t body_bytes;
  int callback_failed;
};

static int logseq_stream_call(value callback, const char *bytes, size_t length) {
  caml_acquire_runtime_system();
  value text = caml_alloc_initialized_string((mlsize_t)length, bytes ? bytes : "");
  value result = caml_callback_exn(callback, text);
  int ok = !Is_exception_result(result);
  caml_release_runtime_system();
  return ok;
}

static size_t logseq_stream_header_cb(char *bytes, size_t size, size_t nmemb, void *userdata) {
  struct logseq_stream_state *state = (struct logseq_stream_state *)userdata;
  size_t length = size * nmemb;
  if (!logseq_stream_append(&state->headers, bytes, length) ||
      !logseq_stream_append(&state->header_block, bytes, length)) {
    state->callback_failed = 1;
    return 0;
  }
  int block_end = (length == 1 && bytes[0] == '\n') ||
                  (length == 2 && bytes[0] == '\r' && bytes[1] == '\n');
  if (block_end) {
    if (!logseq_stream_call(state->on_headers,
                            state->header_block.bytes ? state->header_block.bytes : "",
                            state->header_block.length)) {
      state->callback_failed = 1;
      return 0;
    }
    state->header_block.length = 0;
  }
  return length;
}

static size_t logseq_stream_body_cb(char *bytes, size_t size, size_t nmemb, void *userdata) {
  struct logseq_stream_state *state = (struct logseq_stream_state *)userdata;
  size_t length = size * nmemb;
  if (length > LOGSEQ_STREAM_MAX_WIRE_BYTES ||
      state->body_bytes + length > LOGSEQ_STREAM_MAX_WIRE_BYTES)
    return 0;
  state->body_bytes += length;
  if (!logseq_stream_call(state->on_chunk, bytes, length)) {
    state->callback_failed = 1;
    return 0;
  }
  return length;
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
  CAMLlocal4(v_error, v_raw_headers, v_result, v_unused);

  if (!logseq_curl_resolve())
    caml_failwith("plugin stream transport: libcurl not available");

  LOGSEQ_CURL *curl = logseq_curl_easy_init();
  if (!curl) caml_failwith("plugin stream transport: curl_easy_init failed");

  char error_buffer[256];
  error_buffer[0] = '\0';
  struct logseq_stream_state state;
  state.on_headers = v_on_headers;
  state.on_chunk = v_on_chunk;
  state.headers.bytes = 0;
  state.headers.length = 0;
  state.headers.capacity = 0;
  state.headers.failed = 0;
  state.header_block.bytes = 0;
  state.header_block.length = 0;
  state.header_block.capacity = 0;
  state.header_block.failed = 0;
  state.body_bytes = 0;
  state.callback_failed = 0;

  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_ERRORBUFFER, error_buffer);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_URL, String_val(v_url));
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_CUSTOMREQUEST, String_val(v_method));
  if (strcmp(String_val(v_method), "HEAD") == 0)
    logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_NOBODY, 1L);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_WRITEFUNCTION, logseq_stream_body_cb);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_WRITEDATA, &state);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_HEADERFUNCTION, logseq_stream_header_cb);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_HEADERDATA, &state);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_NOSIGNAL, 1L);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_USERAGENT, "logseq-plugin-stream/1");
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_FOLLOWLOCATION, 0L);
  logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_MAXREDIRS, 0L);
  long timeout_ms = Int64_val(v_timeout);
  if (timeout_ms > 0) {
    logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_TIMEOUT_MS, timeout_ms);
    logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_CONNECTTIMEOUT_MS, timeout_ms);
  }

  LOGSEQ_CURLcode rc = 0;
  mlsize_t body_length = caml_string_length(v_body);
  char *body_copy = 0;
  if (body_length > 0) {
    body_copy = (char *)malloc((size_t)body_length);
    if (!body_copy) {
      logseq_curl_easy_cleanup(curl);
      caml_failwith("plugin stream transport: out of memory");
    }
    memcpy(body_copy, String_val(v_body), (size_t)body_length);
    rc = logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_POSTFIELDSIZE, (long)body_length);
    if (rc == 0)
      rc = logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_POSTFIELDS, body_copy);
  }
  mlsize_t header_count = Wosize_val(v_headers);
  struct logseq_curl_slist *header_list = 0;
  for (mlsize_t i = 0; i < header_count; i++)
    header_list = logseq_curl_slist_append(header_list, String_val(Field(v_headers, i)));
  if (header_list) logseq_curl_easy_setopt(curl, LOGSEQ_CURLOPT_HTTPHEADER, header_list);

  if (rc == 0) {
    /* The runtime lock is released for the whole transfer, so other
       threads allocate and trigger minor GCs while libcurl fires the
       callbacks. The CAMLparam roots on v_on_headers/v_on_chunk protect
       the parameters, but the copies inside `state` are invisible to the
       GC: a young closure can be moved (or, unreferenced, collected)
       mid-transfer and the callback would jump into a stale address.
       Generational global roots keep the copies both alive and updated. */
    caml_register_generational_global_root(&state.on_headers);
    caml_register_generational_global_root(&state.on_chunk);
    caml_release_runtime_system();
    rc = logseq_curl_easy_perform(curl);
    caml_acquire_runtime_system();
    caml_remove_generational_global_root(&state.on_headers);
    caml_remove_generational_global_root(&state.on_chunk);
  }

  long status = 0;
  logseq_curl_easy_getinfo(curl, LOGSEQ_CURLINFO_RESPONSE_CODE, &status);
  logseq_curl_easy_cleanup(curl);
  free(body_copy);
  if (header_list) logseq_curl_slist_free_all(header_list);

  int ok = rc == 0 && !state.callback_failed && !state.headers.failed && !state.header_block.failed;
  if (state.callback_failed)
    v_error = caml_copy_string("plugin stream callback failed");
  else if (state.headers.failed || state.header_block.failed)
    v_error = caml_copy_string("plugin stream response exceeds transport cap");
  else if (rc != 0) {
    const char *message = error_buffer[0] ? error_buffer : logseq_curl_easy_strerror(rc);
    v_error = caml_copy_string(message);
  } else
    v_error = caml_copy_string("");

  v_raw_headers = caml_alloc_initialized_string((mlsize_t)state.headers.length,
                                                state.headers.bytes ? state.headers.bytes : "");
  free(state.headers.bytes);
  free(state.header_block.bytes);
  v_result = caml_alloc_tuple(4);
  Store_field(v_result, 0, Val_bool(ok));
  Store_field(v_result, 1, Val_long(status));
  Store_field(v_result, 2, v_error);
  Store_field(v_result, 3, v_raw_headers);
  v_unused = Val_unit;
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
