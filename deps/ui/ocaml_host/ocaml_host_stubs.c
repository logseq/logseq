/* C stubs for the OCaml native host executable.

   Outbound channel for the in-process OCaml application:
   instead of bouncing to function pointers the host installs,
   the wakeup and platform-request trampolines call back into OCaml
   through named values the Bridge module registers at startup. The
   js-name shims the linked library references (atob, require,
   loadIconNames) keep the same behavior as the bridge
   copy. */

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/domain_state.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/printexc.h>
#include <caml/threads.h>

#include <stdlib.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#if defined(_WIN32)
#define COBJMACROS
#include <windows.h>
#include <commctrl.h>
#include <wincodec.h>
#include <wincred.h>
#include <shellapi.h>
#include <io.h>
#include <fcntl.h>
#endif
#include <SDL3/SDL.h>
#if defined(_WIN32)
#include "windows_caption.h"
#endif
#include <webp/decode.h>
#include <webp/demux.h>
#if defined(__linux__)
#include <jpeglib.h>
#include <gio/gio.h>
#include <lcms2.h>
#include <png.h>
#include <setjmp.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <limits.h>
#include <pthread.h>
#include <malloc.h>
#endif
#if defined(__APPLE__) || defined(_WIN32)
#include <webp/encode.h>
#endif
#if defined(__APPLE__)
#include <Carbon/Carbon.h>
#include <limits.h>
#include <objc/objc.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <Security/Security.h>
#endif

CAMLprim value logseq_native_malloc_trim(value unit) {
#if defined(__GLIBC__)
  return Val_bool(malloc_trim(0) != 0);
#else
  return Val_false;
#endif
}

CAMLprim value logseq_native_pool_push(value unit) {
#ifdef __APPLE__
  extern void *objc_autoreleasePoolPush(void);
  return caml_copy_nativeint((intnat)objc_autoreleasePoolPush());
#else
  return caml_copy_nativeint(0);
#endif
}

CAMLprim value logseq_native_pool_pop(value pool) {
#ifdef __APPLE__
  extern void objc_autoreleasePoolPop(void *);
  objc_autoreleasePoolPop((void *)Nativeint_val(pool));
#endif
  return Val_unit;
}

#if defined(__APPLE__)
static pthread_mutex_t credential_mutex = PTHREAD_MUTEX_INITIALIZER;

static OSStatus credential_operation(int operation, CFMutableDictionaryRef query,
                                     CFDataRef input, CFTypeRef *found) {
  if (operation == 0) {
    CFDictionarySetValue(query, kSecReturnData, kCFBooleanTrue);
    CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);
    return SecItemCopyMatching(query, found);
  }
  if (operation == 2) return SecItemDelete(query);
  if (operation == 3) {
    CFDictionarySetValue(query, kSecValueData, input);
    CFDictionarySetValue(query, kSecAttrLabel, CFDictionaryGetValue(query, kSecAttrService));
    return SecItemAdd(query, NULL);
  }

  const void *update_key = kSecValueData, *update_value = input;
  CFDictionaryRef update = CFDictionaryCreate(NULL, &update_key, &update_value,
    1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  OSStatus status = SecItemUpdate(query, update);
  if (status == errSecItemNotFound) {
    CFDictionarySetValue(query, kSecValueData, input);
    CFDictionarySetValue(query, kSecAttrLabel, CFDictionaryGetValue(query, kSecAttrService));
    status = SecItemAdd(query, NULL);
    if (status == errSecDuplicateItem) {
      CFDictionaryRemoveValue(query, kSecValueData);
      CFDictionaryRemoveValue(query, kSecAttrLabel);
      status = SecItemUpdate(query, update);
    }
  }
  CFRelease(update);
  return status;
}

static OSStatus credential_without_interaction(int operation, CFMutableDictionaryRef query,
                                               CFDataRef input, CFTypeRef *found) {
  /* These items live in the file-based keychain. Its UI setting is process-wide,
     so the caller holds credential_mutex for interactive operations as well. */
  Boolean was_allowed;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  OSStatus status = SecKeychainGetUserInteractionAllowed(&was_allowed);
  if (status != errSecSuccess) return status;
  if (!was_allowed) return credential_operation(operation, query, input, found);
  status = SecKeychainSetUserInteractionAllowed(false);
  if (status != errSecSuccess) return status;
  status = credential_operation(operation, query, input, found);
  OSStatus restore_status = SecKeychainSetUserInteractionAllowed(was_allowed);
#pragma clang diagnostic pop
  return restore_status == errSecSuccess ? status : restore_status;
}
#endif

#if defined(_WIN32)
/* GUI-subsystem processes start without standard handles. The CRT reserves
   descriptors 0/1/2 even when their handles are invalid, while the OCaml runtime
   expects the Unix-style standard descriptors themselves to be valid. */
static void logseq_windows_standard_fix(int fd, DWORD standard) {
  if (GetStdHandle(standard) != NULL) return;
  int nul = _open("NUL", _O_RDWR);
  if (nul < 0) return;
  if (_dup2(nul, fd) == 0) {
    HANDLE handle = (HANDLE)_get_osfhandle(fd);
    if (handle && handle != INVALID_HANDLE_VALUE) SetStdHandle(standard, handle);
  }
  _close(nul);
}

static void logseq_windows_stream_fix(FILE *stream, const char *mode) {
  if (_fileno(stream) < 0) freopen("NUL", mode, stream);
}

__attribute__((constructor)) static void logseq_windows_stdio_init(void) {
  logseq_windows_standard_fix(0, STD_INPUT_HANDLE);
  logseq_windows_standard_fix(1, STD_OUTPUT_HANDLE);
  logseq_windows_standard_fix(2, STD_ERROR_HANDLE);
  logseq_windows_stream_fix(stdin, "r");
  logseq_windows_stream_fix(stdout, "w");
  logseq_windows_stream_fix(stderr, "w");
}

static WCHAR *logseq_wide_from_utf8_bytes(const char *text, int input) {
  int size = MultiByteToWideChar(CP_UTF8, 0, text, input, NULL, 0);
  if (size <= 0) return NULL;
  WCHAR *wide = malloc((size_t)size * sizeof(WCHAR));
  if (!wide) caml_raise_out_of_memory();
  if (MultiByteToWideChar(CP_UTF8, 0, text, input, wide, size) != size) {
    free(wide);
    return NULL;
  }
  return wide;
}

static WCHAR *logseq_wide_from_utf8(value text_v) {
  return logseq_wide_from_utf8_bytes(String_val(text_v),
    (int)caml_string_length(text_v) + 1);
}

static HRESULT logseq_decode_wic(BYTE *encoded, DWORD length, BYTE **pixels,
                                 UINT *width, UINT *height, UINT *size);

static char *logseq_utf8_from_wide(const WCHAR *wide) {
  int size = WideCharToMultiByte(CP_UTF8, 0, wide, -1, NULL, 0, NULL, NULL);
  if (size <= 0) return NULL;
  char *text = malloc((size_t)size);
  if (!text) caml_raise_out_of_memory();
  if (WideCharToMultiByte(CP_UTF8, 0, wide, -1, text, size, NULL, NULL) != size) {
    free(text);
    return NULL;
  }
  return text;
}
#endif

#if defined(__linux__)
/* Linux credentials follow the keytar-compatible libsecret schema used by
   other desktop runtimes. libsecret is dlopened so installations without a
   secret service can still run and fall back at the OCaml layer. */
typedef struct logseq_gerror {
  uint32_t domain;
  int32_t code;
  char *message;
} logseq_gerror;

typedef struct logseq_glist {
  void *data;
  struct logseq_glist *next;
  struct logseq_glist *prev;
} logseq_glist;

typedef struct {
  void *glib;
  void *gio;
  void *gobject;
  void *libsecret;
  void *bus;
  void *schema;
  uint32_t dbus_error_quark;
  int state;
  void *(*hash_table_new_full)(void *, void *, void *, void *);
  int (*hash_table_insert)(void *, void *, void *);
  void (*hash_table_unref)(void *);
  char *(*str_dup)(const char *);
  void (*free_fn)(void *);
  void (*error_free)(void *);
  void *str_hash;
  void *str_equal;
  void (*object_unref)(void *);
  void (*list_free)(void *);
  void *(*schema_newv)(const char *, int32_t, void *);
  void *(*value_new)(const void *, int64_t, const char *);
  const void *(*value_get)(void *, size_t *);
  void (*value_unref)(void *);
  void *(*service_get)(int32_t, void *, void **);
  int (*service_store)(void *, void *, void *, const char *, const char *,
    void *, void *, void **);
  void *(*service_lookup)(void *, void *, void *, void *, void **);
  void *(*service_search)(void *, void *, void *, int32_t, void *, void **);
  int (*item_get_locked)(void *);
  void *(*item_get_secret)(void *);
  int (*item_delete)(void *, void *, void **);
  void *(*bus_get_sync)(int32_t, void *, void **);
} logseq_secret_api;

#define LOGSEQ_SECRET_INIT 0
#define LOGSEQ_SECRET_READY 1
#define LOGSEQ_SECRET_UNSUPPORTED 2
#define LOGSEQ_SECRET_SCHEMA_ATTRIBUTE_STRING 0
#define LOGSEQ_SECRET_SCHEMA_NONE 0
#define LOGSEQ_G_BUS_TYPE_SESSION 2
#define LOGSEQ_SECRET_SERVICE_OPEN_SESSION 2
#define LOGSEQ_SECRET_SEARCH_ALL 2
#define LOGSEQ_SECRET_SEARCH_UNLOCK 4
#define LOGSEQ_SECRET_SEARCH_LOAD_SECRETS 8
#define LOGSEQ_G_DBUS_ERROR_SERVICE_UNKNOWN 2
#define LOGSEQ_G_DBUS_ERROR_NAME_HAS_NO_OWNER 3
#define LOGSEQ_G_DBUS_ERROR_NO_SERVER 11

static logseq_secret_api logseq_secret;
static pthread_mutex_t logseq_secret_mutex = PTHREAD_MUTEX_INITIALIZER;

static void *logseq_secret_symbol(void *library, const char *name, int *ok) {
  void *symbol = dlsym(library, name);
  if (!symbol) *ok = 0;
  return symbol;
}

static int logseq_secret_init(void) {
  if (logseq_secret.state != LOGSEQ_SECRET_INIT) return logseq_secret.state;
  int ok = 1;
  logseq_secret.glib = dlopen("libglib-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  logseq_secret.gio = dlopen("libgio-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  logseq_secret.gobject = dlopen("libgobject-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  logseq_secret.libsecret = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
  if (!logseq_secret.glib || !logseq_secret.gio || !logseq_secret.gobject ||
      !logseq_secret.libsecret) {
    logseq_secret.state = LOGSEQ_SECRET_UNSUPPORTED;
    return logseq_secret.state;
  }

  uint32_t (*dbus_error_quark)(void) =
    logseq_secret_symbol(logseq_secret.gio, "g_dbus_error_quark", &ok);
  logseq_secret.bus_get_sync =
    logseq_secret_symbol(logseq_secret.gio, "g_bus_get_sync", &ok);
  logseq_secret.hash_table_new_full =
    logseq_secret_symbol(logseq_secret.glib, "g_hash_table_new_full", &ok);
  logseq_secret.hash_table_insert =
    logseq_secret_symbol(logseq_secret.glib, "g_hash_table_insert", &ok);
  logseq_secret.hash_table_unref =
    logseq_secret_symbol(logseq_secret.glib, "g_hash_table_unref", &ok);
  logseq_secret.str_dup = logseq_secret_symbol(logseq_secret.glib, "g_strdup", &ok);
  logseq_secret.free_fn = logseq_secret_symbol(logseq_secret.glib, "g_free", &ok);
  logseq_secret.error_free = logseq_secret_symbol(logseq_secret.glib, "g_error_free", &ok);
  logseq_secret.str_hash = logseq_secret_symbol(logseq_secret.glib, "g_str_hash", &ok);
  logseq_secret.str_equal = logseq_secret_symbol(logseq_secret.glib, "g_str_equal", &ok);
  logseq_secret.list_free = logseq_secret_symbol(logseq_secret.glib, "g_list_free", &ok);
  logseq_secret.object_unref =
    logseq_secret_symbol(logseq_secret.gobject, "g_object_unref", &ok);
  logseq_secret.schema_newv =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_schema_newv", &ok);
  logseq_secret.value_new =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_value_new", &ok);
  logseq_secret.value_get =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_value_get", &ok);
  logseq_secret.value_unref =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_value_unref", &ok);
  logseq_secret.service_get =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_service_get_sync", &ok);
  logseq_secret.service_store =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_service_store_sync", &ok);
  logseq_secret.service_lookup =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_service_lookup_sync", &ok);
  logseq_secret.service_search =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_service_search_sync", &ok);
  logseq_secret.item_get_locked =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_item_get_locked", &ok);
  logseq_secret.item_get_secret =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_item_get_secret", &ok);
  logseq_secret.item_delete =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_item_delete_sync", &ok);
  if (!ok || !dbus_error_quark) {
    logseq_secret.state = LOGSEQ_SECRET_UNSUPPORTED;
    return logseq_secret.state;
  }
  logseq_secret.dbus_error_quark = dbus_error_quark();

  void *types = logseq_secret.hash_table_new_full(
    logseq_secret.str_hash, logseq_secret.str_equal, logseq_secret.free_fn, NULL);
  if (!types) {
    logseq_secret.state = LOGSEQ_SECRET_UNSUPPORTED;
    return logseq_secret.state;
  }
  logseq_secret.hash_table_insert(types, logseq_secret.str_dup("service"),
    (void *)LOGSEQ_SECRET_SCHEMA_ATTRIBUTE_STRING);
  logseq_secret.hash_table_insert(types, logseq_secret.str_dup("account"),
    (void *)LOGSEQ_SECRET_SCHEMA_ATTRIBUTE_STRING);
  logseq_secret.schema = logseq_secret.schema_newv(
    "org.freedesktop.Secret.Generic", LOGSEQ_SECRET_SCHEMA_NONE, types);
  logseq_secret.hash_table_unref(types);
  logseq_secret.state = logseq_secret.schema
    ? LOGSEQ_SECRET_READY : LOGSEQ_SECRET_UNSUPPORTED;
  return logseq_secret.state;
}

static int logseq_secret_error_status(void *error) {
  if (!error) return 3;
  logseq_gerror *gerror = (logseq_gerror *)error;
  uint32_t domain = gerror->domain;
  int32_t code = gerror->code;
  logseq_secret.error_free(error);
  if (domain == logseq_secret.dbus_error_quark &&
      (code == LOGSEQ_G_DBUS_ERROR_SERVICE_UNKNOWN ||
       code == LOGSEQ_G_DBUS_ERROR_NAME_HAS_NO_OWNER ||
       code == LOGSEQ_G_DBUS_ERROR_NO_SERVER))
    return 4;
  return 3;
}

static int logseq_secret_ready(void) {
  int state = logseq_secret_init();
  if (state != LOGSEQ_SECRET_READY) return 4;
  /* GIO would autolaunch a bus through X11. In a headless session that can
     activate a keyring whose prompt has no usable desktop owner. */
  const char *session_bus = getenv("DBUS_SESSION_BUS_ADDRESS");
  if (!session_bus || !*session_bus) return 4;
  if (!logseq_secret.bus) {
    void *error = NULL;
    logseq_secret.bus = logseq_secret.bus_get_sync(
      LOGSEQ_G_BUS_TYPE_SESSION, NULL, &error);
    if (!logseq_secret.bus) {
      if (error) logseq_secret.error_free(error);
      return 4;
    }
  }
  return 0;
}

static void *logseq_secret_attributes(const char *service, const char *account) {
  void *attributes = logseq_secret.hash_table_new_full(
    logseq_secret.str_hash, logseq_secret.str_equal,
    logseq_secret.free_fn, logseq_secret.free_fn);
  if (!attributes) return NULL;
  logseq_secret.hash_table_insert(attributes,
    logseq_secret.str_dup("service"), logseq_secret.str_dup(service));
  logseq_secret.hash_table_insert(attributes,
    logseq_secret.str_dup("account"), logseq_secret.str_dup(account));
  return attributes;
}

static void *logseq_secret_open_service(int *status) {
  *status = 0;
  int ready = logseq_secret_ready();
  if (ready) {
    *status = ready;
    return NULL;
  }
  void *error = NULL;
  void *service = logseq_secret.service_get(
    LOGSEQ_SECRET_SERVICE_OPEN_SESSION, NULL, &error);
  if (!service) *status = error ? logseq_secret_error_status(error) : 3;
  return service;
}

static int logseq_secret_copy_value(void *value,
    unsigned char **output, size_t *output_size, int *found) {
  size_t size = 0;
  const void *bytes = logseq_secret.value_get(value, &size);
  if (size && !bytes) return 3;
  unsigned char *copy = malloc(size ? size : 1);
  if (!copy) return 3;
  if (size) memcpy(copy, bytes, size);
  *output = copy;
  *output_size = size;
  *found = 1;
  return 0;
}

static int logseq_secret_write(const char *service_name, const char *account,
                               const unsigned char *input, size_t input_size) {
  int status = 0;
  void *service = logseq_secret_open_service(&status);
  if (!service) return status;
  void *attributes = logseq_secret_attributes(service_name, account);
  if (!attributes) {
    logseq_secret.object_unref(service);
    return 3;
  }
  size_t label_size = strlen(service_name) + strlen(account) + 2;
  char *label = malloc(label_size);
  if (!label) {
    logseq_secret.hash_table_unref(attributes);
    logseq_secret.object_unref(service);
    return 3;
  }
  snprintf(label, label_size, "%s/%s", service_name, account);
  void *value = logseq_secret.value_new(input, (int64_t)input_size,
    "application/octet-stream");
  int result = 3;
  if (value) {
    void *error = NULL;
    int stored = logseq_secret.service_store(service, logseq_secret.schema,
      attributes, NULL, label, value, NULL, &error);
    result = stored ? 0 : error ? logseq_secret_error_status(error) : 3;
    logseq_secret.value_unref(value);
  }
  free(label);
  logseq_secret.hash_table_unref(attributes);
  logseq_secret.object_unref(service);
  return result;
}

static int logseq_secret_read(const char *service_name, const char *account,
                              unsigned char **output, size_t *output_size,
                              int *found) {
  int status = 0;
  void *service = logseq_secret_open_service(&status);
  if (!service) return status;
  void *attributes = logseq_secret_attributes(service_name, account);
  if (!attributes) {
    logseq_secret.object_unref(service);
    return 3;
  }
  void *error = NULL;
  void *value = logseq_secret.service_lookup(service, logseq_secret.schema,
    attributes, NULL, &error);
  logseq_secret.object_unref(service);
  int result = 3;
  if (error) {
    if (value) logseq_secret.value_unref(value);
    result = logseq_secret_error_status(error);
  } else if (!value) result = 0;
  else {
    result = logseq_secret_copy_value(value, output, output_size, found);
    logseq_secret.value_unref(value);
  }
  logseq_secret.hash_table_unref(attributes);
  return result;
}

static void logseq_secret_free_items(logseq_glist *items) {
  for (logseq_glist *node = items; node; node = node->next) {
    if (node->data) logseq_secret.object_unref(node->data);
  }
  logseq_secret.list_free(items);
}

static int logseq_secret_read_noninteractive(const char *service_name,
    const char *account, unsigned char **output, size_t *output_size,
    int *found) {
  int status = 0;
  void *service = logseq_secret_open_service(&status);
  if (!service) return status;
  void *attributes = logseq_secret_attributes(service_name, account);
  if (!attributes) {
    logseq_secret.object_unref(service);
    return 3;
  }
  void *error = NULL;
  logseq_glist *items = logseq_secret.service_search(service,
    logseq_secret.schema, attributes,
    LOGSEQ_SECRET_SEARCH_ALL | LOGSEQ_SECRET_SEARCH_LOAD_SECRETS,
    NULL, &error);
  logseq_secret.object_unref(service);
  int result = 0;
  if (error) result = logseq_secret_error_status(error);
  else {
    int locked = 0;
    int missing_secret = 0;
    int copied = 0;
    for (logseq_glist *node = items; node; node = node->next) {
      void *item = node->data;
      if (!item) continue;
      if (logseq_secret.item_get_locked(item)) {
        locked = 1;
        continue;
      }
      void *value = logseq_secret.item_get_secret(item);
      if (!value) {
        missing_secret = 1;
        continue;
      }
      if (!copied) {
        result = logseq_secret_copy_value(value, output, output_size, found);
        copied = result == 0;
      }
      logseq_secret.value_unref(value);
    }
    if (!copied && result != 3) {
      if (locked) result = 5;
      else if (missing_secret) result = 3;
    }
  }
  if (items) logseq_secret_free_items(items);
  logseq_secret.hash_table_unref(attributes);
  return result;
}

static int logseq_secret_delete(const char *service_name, const char *account) {
  int status = 0;
  void *service = logseq_secret_open_service(&status);
  if (!service) return status;
  void *attributes = logseq_secret_attributes(service_name, account);
  if (!attributes) {
    logseq_secret.object_unref(service);
    return 3;
  }
  void *error = NULL;
  logseq_glist *items = logseq_secret.service_search(service,
    logseq_secret.schema, attributes,
    LOGSEQ_SECRET_SEARCH_ALL | LOGSEQ_SECRET_SEARCH_UNLOCK,
    NULL, &error);
  logseq_secret.object_unref(service);
  int result = 3;
  if (error) result = logseq_secret_error_status(error);
  else {
    int matched = 0;
    int locked = 0;
    int failed = 0;
    for (logseq_glist *node = items; node; node = node->next) {
      void *item = node->data;
      if (!item) continue;
      matched = 1;
      if (logseq_secret.item_get_locked(item)) {
        locked = 1;
        continue;
      }
      void *delete_error = NULL;
      int deleted = logseq_secret.item_delete(item, NULL, &delete_error);
      if (delete_error) logseq_secret.error_free(delete_error);
      if (!deleted) failed = 1;
    }
    if (!matched) result = 1;
    else if (locked || failed) result = 3;
    else result = 0;
  }
  if (items) logseq_secret_free_items(items);
  logseq_secret.hash_table_unref(attributes);
  return result;
}

static int logseq_linux_credential_operation(int operation,
    const char *service, const char *account,
    const unsigned char *input, size_t input_size, int interactive,
    unsigned char **output, size_t *output_size) {
  pthread_mutex_lock(&logseq_secret_mutex);
  int result = 3;
  if (operation == 0) {
    int found = 0;
    result = interactive
      ? logseq_secret_read(service, account, output, output_size, &found)
      : logseq_secret_read_noninteractive(service, account, output, output_size, &found);
    if (result == 0 && !found) result = 1;
  } else if (operation == 1 || operation == 3) {
    if (operation == 3) {
      unsigned char *existing = NULL;
      size_t existing_size = 0;
      int found = 0;
      result = interactive
        ? logseq_secret_read(service, account, &existing, &existing_size, &found)
        : logseq_secret_read_noninteractive(service, account, &existing, &existing_size, &found);
      if (existing) free(existing);
      if (result == 0 && found) result = 3;
      else if (result == 0) result = logseq_secret_write(service, account, input, input_size);
      else if (!interactive && result == 5) result = 3;
    } else {
      result = logseq_secret_write(service, account, input, input_size);
    }
  } else if (operation == 2) {
    result = logseq_secret_delete(service, account);
  }
  pthread_mutex_unlock(&logseq_secret_mutex);
  return result;
}
#endif

/* Result tags: success, absent, invalid UTF-8, OS error, unsupported,
   access needed for a silent read, cancelled interactive read. */
CAMLprim value logseq_native_credential(value operation_v, value service_v,
                                        value account_v, value input_v,
                                        value interactive_v) {
  CAMLparam5(operation_v, service_v, account_v, input_v, interactive_v);
  CAMLlocal4(result_v, option_v, text_v, some_v);
  int result = 4;
  option_v = Val_none;
#if defined(__APPLE__)
  int operation = Int_val(operation_v);
  bool interactive = Bool_val(interactive_v);
  if (operation < 0 || operation > 3)
    caml_invalid_argument("Unknown native credential operation");
  CFStringRef service = CFStringCreateWithBytes(NULL,
    (const UInt8 *)String_val(service_v), caml_string_length(service_v),
    kCFStringEncodingUTF8, false);
  CFStringRef account = CFStringCreateWithBytes(NULL,
    (const UInt8 *)String_val(account_v), caml_string_length(account_v),
    kCFStringEncodingUTF8, false);
  CFDataRef input = CFDataCreate(NULL, (const UInt8 *)String_val(input_v),
    caml_string_length(input_v));
  if (!service || !account || !input) {
    if (service) CFRelease(service);
    if (account) CFRelease(account);
    if (input) CFRelease(input);
    caml_invalid_argument("Invalid native credential encoding");
  }
  const void *keys[] = {kSecClass, kSecAttrService, kSecAttrAccount};
  const void *values[] = {kSecClassGenericPassword, service, account};
  CFMutableDictionaryRef query = CFDictionaryCreateMutable(NULL, 0,
    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  for (int i = 0; i < 3; i++) CFDictionarySetValue(query, keys[i], values[i]);
  CFTypeRef found = NULL;
  caml_enter_blocking_section();
  pthread_mutex_lock(&credential_mutex);
  OSStatus status = interactive
    ? credential_operation(operation, query, input, &found)
    : credential_without_interaction(operation, query, input, &found);
  pthread_mutex_unlock(&credential_mutex);
  CFRelease(query);
  CFRelease(service);
  CFRelease(account);
  CFRelease(input);
  caml_leave_blocking_section();
  result = status == errSecSuccess ? 0 : status == errSecItemNotFound ? 1 : 3;
  if (operation == 0 && !interactive &&
      (status == errSecInteractionNotAllowed || status == errSecAuthFailed))
    result = 5;
  else if (operation == 0 && interactive && status == errSecUserCanceled)
    result = 6;
  if (result == 0 && operation == 0) {
    if (!found || CFGetTypeID(found) != CFDataGetTypeID()) result = 2;
    else {
      CFDataRef data = (CFDataRef)found;
      CFStringRef validated = CFStringCreateWithBytes(NULL,
        CFDataGetBytePtr(data), CFDataGetLength(data), kCFStringEncodingUTF8, false);
      if (!validated) result = 2;
      else {
        CFRelease(validated);
        text_v = caml_alloc_initialized_string(CFDataGetLength(data),
          (const char *)CFDataGetBytePtr(data));
        some_v = caml_alloc(1, 0);
        Store_field(some_v, 0, text_v);
        option_v = some_v;
      }
    }
  }
  if (found) CFRelease(found);
#elif defined(_WIN32)
  int operation = Int_val(operation_v);
  if (operation < 0 || operation > 3)
    caml_invalid_argument("Unknown native credential operation");
  size_t service_len = caml_string_length(service_v);
  size_t account_len = caml_string_length(account_v);
  if (service_len == 0 || account_len == 0 || service_len + account_len > INT_MAX - 2)
    caml_invalid_argument("Invalid native credential target");
  char *target_text = malloc(service_len + account_len + 2);
  if (!target_text) caml_raise_out_of_memory();
  memcpy(target_text, String_val(service_v), service_len);
  target_text[service_len] = '/';
  memcpy(target_text + service_len + 1, String_val(account_v), account_len + 1);
  WCHAR *target = logseq_wide_from_utf8_bytes(target_text,
    (int)(service_len + account_len + 2));
  free(target_text);
  WCHAR *account = logseq_wide_from_utf8(account_v);
  if (!target || !account) {
    if (target) free(target);
    if (account) free(account);
    result = 3;
  } else {
    PCREDENTIALW existing = NULL;
    BOOL exists = CredReadW(target, CRED_TYPE_GENERIC, 0, &existing);
    DWORD read_error = exists ? ERROR_SUCCESS : GetLastError();
    if (exists) CredFree(existing);
    switch (operation) {
    case 0:
      if (exists) {
        PCREDENTIALW credential = NULL;
        if (CredReadW(target, CRED_TYPE_GENERIC, 0, &credential)) {
          text_v = caml_alloc_initialized_string(credential->CredentialBlobSize,
            (const char *)credential->CredentialBlob);
          some_v = caml_alloc(1, 0);
          Store_field(some_v, 0, text_v);
          option_v = some_v;
          result = 0;
          CredFree(credential);
        } else result = 3;
      } else result = read_error == ERROR_NOT_FOUND ? 1 : 3;
      break;
    case 1:
    case 3: {
      if (operation == 3 && exists) {
        result = 3;
        break;
      }
      size_t input_size = caml_string_length(input_v);
      if (input_size > 0xffffffffu) caml_invalid_argument("Native credential payload is too large");
      CREDENTIALW credential;
      memset(&credential, 0, sizeof(credential));
      credential.Type = CRED_TYPE_GENERIC;
      credential.TargetName = target;
      credential.CredentialBlobSize = (DWORD)input_size;
      credential.CredentialBlob = (LPBYTE)String_val(input_v);
      credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
      credential.UserName = account;
      result = CredWriteW(&credential, 0) ? 0 : 3;
      break;
    }
    case 2:
      if (!exists) result = read_error == ERROR_NOT_FOUND ? 1 : 3;
      else result = CredDeleteW(target, CRED_TYPE_GENERIC, 0) ? 0 : 3;
      break;
    }
    free(target);
    free(account);
  }
  (void)interactive_v;
#elif defined(__linux__)
  int operation = Int_val(operation_v);
  if (operation < 0 || operation > 3)
    caml_invalid_argument("Unknown native credential operation");
  size_t service_len = caml_string_length(service_v);
  size_t account_len = caml_string_length(account_v);
  size_t input_len = caml_string_length(input_v);
  if (service_len == 0 || account_len == 0 ||
      memchr(String_val(service_v), 0, service_len) ||
      memchr(String_val(account_v), 0, account_len))
    caml_invalid_argument("Invalid native credential target");
  char *service = malloc(service_len + 1);
  char *account = malloc(account_len + 1);
  unsigned char *input = malloc(input_len ? input_len : 1);
  if (!service || !account || !input) {
    free(service); free(account); free(input);
    caml_raise_out_of_memory();
  }
  memcpy(service, String_val(service_v), service_len + 1);
  memcpy(account, String_val(account_v), account_len + 1);
  memcpy(input, String_val(input_v), input_len);
  unsigned char *output = NULL;
  size_t output_size = 0;
  caml_enter_blocking_section();
  result = logseq_linux_credential_operation(operation, service, account,
    input, input_len, Bool_val(interactive_v), &output, &output_size);
  caml_leave_blocking_section();
  free(service);
  free(account);
  free(input);
  if (result == 0 && operation == 0 && output) {
    text_v = caml_alloc_initialized_string(output_size, (const char *)output);
    some_v = caml_alloc(1, 0);
    Store_field(some_v, 0, text_v);
    option_v = some_v;
  }
  free(output);
#else
  (void)operation_v; (void)service_v; (void)account_v; (void)input_v; (void)interactive_v;
#endif
  result_v = caml_alloc_tuple(2);
  Store_field(result_v, 0, Val_int(result));
  Store_field(result_v, 1, option_v);
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_performance_time(value unit_v) {
  CAMLparam1(unit_v);
  CAMLreturn(caml_copy_double((double)SDL_GetPerformanceCounter() /
                             (double)SDL_GetPerformanceFrequency()));
}

#if defined(_WIN32)
extern LRESULT lui_axw_return_provider(HWND hwnd, WPARAM wp, LPARAM lp);

static HWND logseq_window_hwnd(int id) {
  SDL_Window *window = SDL_GetWindowFromID(id);
  return window ? SDL_GetPointerProperty(SDL_GetWindowProperties(window),
                                         SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL) : NULL;
}

CAMLprim value logseq_native_window_hwnd(value id_v) {
  CAMLparam1(id_v);
  CAMLreturn(caml_copy_nativeint((intnat)(uintptr_t)logseq_window_hwnd(Int_val(id_v))));
}

static LRESULT CALLBACK logseq_ax_wndproc(HWND hwnd, UINT message, WPARAM wp,
                                        LPARAM lp, UINT_PTR subclass, DWORD_PTR data) {
  (void)data;
  if (message == WM_GETOBJECT) {
    LRESULT result = lui_axw_return_provider(hwnd, wp, lp);
    if (result) return result;
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, logseq_ax_wndproc, subclass);
  }
  return DefSubclassProc(hwnd, message, wp, lp);
}
#endif

CAMLprim value logseq_install_windows_caption(value id_v) {
#if defined(_WIN32)
  HWND hwnd = logseq_window_hwnd(Int_val(id_v));
  if (!hwnd || !install_caption(hwnd))
    caml_failwith("Cannot install Windows caption buttons");
#else
  (void)id_v;
  caml_failwith("Windows caption buttons require Windows");
#endif
  return Val_unit;
}

CAMLprim value logseq_windows_caption_size(value id_v, value dark_v) {
#if defined(_WIN32)
  CAMLparam2(id_v, dark_v);
  CAMLlocal1(pair);
  HWND hwnd = logseq_window_hwnd(Int_val(id_v));
  SIZE size;
  if (!caption_bounds(hwnd, &size)) CAMLreturn(Val_none);
  BOOL dark = Bool_val(dark_v);
  set_caption_theme(hwnd, dark);
  pair = caml_alloc_tuple(2);
  Store_field(pair, 0, Val_long(size.cx));
  Store_field(pair, 1, Val_long(size.cy));
  CAMLreturn(caml_alloc_some(pair));
#else
  (void)id_v;
  (void)dark_v;
  caml_failwith("Windows caption buttons require Windows");
#endif
}

CAMLprim value logseq_native_ax_window(value id_v) {
  CAMLparam1(id_v);
#if defined(_WIN32)
  HWND hwnd = logseq_window_hwnd(Int_val(id_v));
  if (!hwnd || !SetWindowSubclass(hwnd, logseq_ax_wndproc, 0, 0))
    caml_failwith("Cannot install the Windows accessibility window procedure");
  CAMLreturn(caml_copy_nativeint((intnat)(uintptr_t)hwnd));
#else
  CAMLreturn(caml_copy_nativeint(0));
#endif
}

typedef struct {
  double *regions;
  size_t count;
  Uint32 window_id;
  SDL_ThreadID thread;
  int watching;
  int repainting;
  void *titlebar_down;
  double titlebar_down_x, titlebar_down_y;
  double webview_x, webview_y;
#if defined(__APPLE__)
  struct { Uint64 timestamp; bool momentum; } wheel_sources[128];
  unsigned wheel_source_index;
#endif
} LogseqWindowState;

static void *logseq_get_window_data(SDL_Window *window, const char *key) {
  return SDL_GetPointerProperty(SDL_GetWindowProperties(window), key, NULL);
}

static void logseq_set_window_data(SDL_Window *window, const char *key, void *data) {
  if (!SDL_SetPointerProperty(SDL_GetWindowProperties(window), key, data))
    caml_failwith(SDL_GetError());
}

#if defined(__APPLE__)
static void *logseq_cocoa_window(SDL_Window *window) {
  if (!window) return NULL;
  return SDL_GetPointerProperty(SDL_GetWindowProperties(window),
                               SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, NULL);
}
#endif

#if defined(__APPLE__)
/* The native recorder reports the unshifted key at each SDL scancode. */
static int quick_capture_keycode(const char *key) {
  static const int letters[] = {
    kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
    kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
    kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
    kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
    kVK_ANSI_Y, kVK_ANSI_Z
  };
  static const int digits[] = {
    kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
    kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9
  };
  if (key[0] && !key[1]) {
    if (key[0] >= 'a' && key[0] <= 'z') return letters[key[0] - 'a'];
    if (key[0] >= '0' && key[0] <= '9') return digits[key[0] - '0'];
  }
  static const struct { const char *name; int code; } named[] = {
    {"space", kVK_Space}, {"enter", kVK_Return}, {"tab", kVK_Tab},
    {"delete", kVK_ForwardDelete}, {"home", kVK_Home}, {"end", kVK_End},
    {"pageup", kVK_PageUp}, {"pagedown", kVK_PageDown},
    {"up", kVK_UpArrow}, {"down", kVK_DownArrow},
    {"left", kVK_LeftArrow}, {"right", kVK_RightArrow},
    {"f1", kVK_F1}, {"f2", kVK_F2}, {"f3", kVK_F3}, {"f4", kVK_F4},
    {"f5", kVK_F5}, {"f6", kVK_F6}, {"f7", kVK_F7}, {"f8", kVK_F8},
    {"f9", kVK_F9}, {"f10", kVK_F10}, {"f11", kVK_F11}, {"f12", kVK_F12},
    {"f13", kVK_F13}, {"f14", kVK_F14}, {"f15", kVK_F15}, {"f16", kVK_F16},
    {"f17", kVK_F17}, {"f18", kVK_F18}, {"f19", kVK_F19}, {"f20", kVK_F20},
    {"-", kVK_ANSI_Minus}, {"=", kVK_ANSI_Equal}, {"`", kVK_ANSI_Grave},
    {"'", kVK_ANSI_Quote}, {";", kVK_ANSI_Semicolon}, {"/", kVK_ANSI_Slash},
    {",", kVK_ANSI_Comma}, {".", kVK_ANSI_Period}, {"\\", kVK_ANSI_Backslash},
    {"open-square-bracket", kVK_ANSI_LeftBracket},
    {"close-square-bracket", kVK_ANSI_RightBracket}
  };
  for (size_t i = 0; i < sizeof(named) / sizeof(named[0]); ++i)
    if (strcmp(key, named[i].name) == 0) return named[i].code;
  return -1;
}

#endif

CAMLprim value logseq_native_quick_capture_keycode(value key_v) {
#if defined(__APPLE__)
  return Val_int(quick_capture_keycode(String_val(key_v)));
#else
  (void)key_v;
  return Val_int(-1);
#endif
}

/* One launch-session port per profile. The listener accepts only a
   chord, never a path, graph name or command to execute. */
CAMLprim value logseq_native_configure_capture(value name_v, value request_v) {
#if defined(__APPLE__)
  CFStringRef name = CFStringCreateWithCString(NULL, String_val(name_v), kCFStringEncodingUTF8);
  CFMessagePortRef port = CFMessagePortCreateRemote(NULL, name);
  CFRelease(name);
  if (!port) return Val_int(-1);
  CFDataRef result = NULL;
  SInt32 request = Int_val(request_v);
  SInt32 status = CFMessagePortSendRequest(port, request, NULL, 0.1, 0.1,
                                          kCFRunLoopDefaultMode, &result);
  CFRelease(port);
  int reply = 0;
  if (status == kCFMessagePortSuccess && result) {
    CFIndex length = CFDataGetLength(result);
    if (length == 1) reply = *CFDataGetBytePtr(result) != 0;
    else if (length == sizeof(OSStatus)) {
      OSStatus error;
      CFDataGetBytes(result, CFRangeMake(0, length), (UInt8 *)&error);
      if (error == eventHotKeyExistsErr) reply = 2;
    }
  }
  if (result) CFRelease(result);
  return Val_int(reply);
#else
  return Val_int(-1);
#endif
}

CAMLprim value logseq_native_prepare_accessory(value unit_v) {
  (void)unit_v;
#if defined(__APPLE__)
  /* Changing activation policy after showing a window can hand focus
     back to the previous application. Set it before creating the window. */
  id app = ((id (*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  if (!((BOOL (*)(id, SEL, long))objc_msgSend)(
          app, sel_registerName("setActivationPolicy:"), 1L /* Accessory */))
    caml_failwith("Auxiliary windows require accessory activation");
  ((void (*)(id, SEL))objc_msgSend)(app, sel_registerName("finishLaunching"));
#endif
  return Val_unit;
}

CAMLprim value logseq_native_style_quick_capture(value window_v) {
#if defined(__APPLE__)
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(window_v)));
  if (!window) caml_invalid_argument("Quick capture requires a Cocoa window");
  id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  void (*set_flag)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))objc_msgSend;
  set_flag(window, sel_registerName("setOpaque:"), NO);
  ((void (*)(id, SEL, id))objc_msgSend)(
      window, sel_registerName("setBackgroundColor:"),
      send((id)objc_getClass("NSColor"), sel_registerName("clearColor")));
  id content = send(window, sel_registerName("contentView"));
  set_flag(content, sel_registerName("setWantsLayer:"), YES);
  id layer = send(content, sel_registerName("layer"));
  ((void (*)(id, SEL, double))objc_msgSend)(layer, sel_registerName("setCornerRadius:"), 14.);
  set_flag(layer, sel_registerName("setMasksToBounds:"), YES);
  set_flag(window, sel_registerName("setHasShadow:"), YES);
  ((void (*)(id, SEL, long))objc_msgSend)(
      window, sel_registerName("setLevel:"), CGWindowLevelForKey(kCGFloatingWindowLevelKey));
  const unsigned long move_to_active_space = 1UL << 1;
  const unsigned long full_screen_auxiliary = 1UL << 8;
  ((void (*)(id, SEL, unsigned long))objc_msgSend)(
      window, sel_registerName("setCollectionBehavior:"),
      move_to_active_space | full_screen_auxiliary);
#else
  (void)window_v;
#endif
  return Val_unit;
}

CAMLprim value logseq_native_present_accessory(value window_v) {
#if defined(__APPLE__)
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(window_v)));
  if (!window) caml_invalid_argument("Missing auxiliary window");
  id app = ((id (*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  /* The application receiving the global shortcut cannot rely on the
     foreground application yielding activation. */
  ((void (*)(id, SEL, BOOL))objc_msgSend)(
      app, sel_registerName("activateIgnoringOtherApps:"), YES);
  ((void (*)(id, SEL, id))objc_msgSend)(
      window, sel_registerName("makeKeyAndOrderFront:"), nil);
#else
  (void)window_v;
#endif
  return Val_unit;
}

/* The helper can exit between waitpid and the activation request. */
CAMLprim value logseq_native_prepare_capture_pipe(value fd_v) {
#if defined(__APPLE__)
  if (fcntl(Int_val(fd_v), F_SETNOSIGPIPE, 1) == -1)
    caml_failwith("Cannot configure Quick Capture control pipe");
#else
  (void)fd_v;
#endif
  return Val_unit;
}

static const char *logseq_window_key = "logseq-native-window";

static LogseqWindowState *logseq_window_state(SDL_Window *window) {
  LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
  if (!state) {
    state = calloc(1, sizeof(*state));
    if (!state) caml_raise_out_of_memory();
    state->window_id = SDL_GetWindowID(window);
    state->thread = SDL_GetCurrentThreadID();
    logseq_set_window_data(window, logseq_window_key, state);
  }
  return state;
}

static SDL_HitTestResult logseq_hit_test(SDL_Window *window,
                                       const SDL_Point *point, void *userdata) {
  const LogseqWindowState *state = userdata;

  const Uint64 flags = SDL_GetWindowFlags(window);
  if ((flags & SDL_WINDOW_RESIZABLE) && !(flags & SDL_WINDOW_MAXIMIZED) &&
      !(flags & SDL_WINDOW_FULLSCREEN)) {
    int width = 0, height = 0;
    SDL_GetWindowSize(window, &width, &height);
#if defined(_WIN32)
    /* Decorated windows already have a non-client resize frame. */
    const int border = (flags & SDL_WINDOW_BORDERLESS) ? 8 : 0;
#else
    const int border = 8;
#endif
    const bool left = point->x < border;
    const bool right = point->x >= width - border;
    const bool top = point->y < border;
    const bool bottom = point->y >= height - border;
    if (left && top) return SDL_HITTEST_RESIZE_TOPLEFT;
    if (right && top) return SDL_HITTEST_RESIZE_TOPRIGHT;
    if (left && bottom) return SDL_HITTEST_RESIZE_BOTTOMLEFT;
    if (right && bottom) return SDL_HITTEST_RESIZE_BOTTOMRIGHT;
    if (left) return SDL_HITTEST_RESIZE_LEFT;
    if (right) return SDL_HITTEST_RESIZE_RIGHT;
    if (top) return SDL_HITTEST_RESIZE_TOP;
    if (bottom) return SDL_HITTEST_RESIZE_BOTTOM;
  }

  for (size_t i = 0; i < state->count; i += 5) {
    const double *r = state->regions + i;
    if (point->x >= r[1] && point->y >= r[2] &&
        point->x < r[1] + r[3] && point->y < r[2] + r[4])
      return r[0] == 1.0 ? SDL_HITTEST_DRAGGABLE : SDL_HITTEST_NORMAL;
  }
  return SDL_HITTEST_NORMAL;
}

CAMLprim value logseq_native_test_client_hit(value id, value x, value y) {
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  SDL_Point point = {Int_val(x), Int_val(y)};
  return Val_bool(logseq_hit_test(window, &point, logseq_window_state(window)) ==
                  SDL_HITTEST_NORMAL);
}

#if defined(__APPLE__)
static void logseq_install_window_dragging(SDL_Window *window);
static void logseq_cancel_titlebar_drag(LogseqWindowState *state);
#endif

CAMLprim value logseq_native_drag_regions(value id, value regions) {
  CAMLparam2(id, regions);
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  /* Drag regions are window-scoped state: once the window is gone there
     is nothing to configure. Window teardown and frame flushing are not
     strictly ordered in SDL, so a late flush can legitimately race the
     destroy — treat it as a no-op rather than crashing the host. */
  if (!window) CAMLreturn(Val_unit);
  size_t count = Wosize_val(regions) / Double_wosize;
  if (count % 5) caml_invalid_argument("Invalid native drag rectangles");
  LogseqWindowState *state = logseq_window_state(window);
  double *copy = count ? malloc(count * sizeof(double)) : NULL;
  if (count && !copy) caml_raise_out_of_memory();
  for (size_t i = 0; i < count; i++) copy[i] = Double_field(regions, i);
  free(state->regions);
  state->regions = copy;
  state->count = count;
#if defined(__APPLE__)
  /* Cocoa's background-drag flag tracks the previous mouse event. Route
     titlebar presses before AppKit selects a drag responder instead. */
  logseq_install_window_dragging(window);
  if (!SDL_SetWindowHitTest(window, NULL, NULL))
    caml_failwith(SDL_GetError());
#else
  if (SDL_SetWindowHitTest(window, count ? logseq_hit_test : NULL,
                          count ? state : NULL) == false)
    caml_failwith(SDL_GetError());
#endif
  if (!count && !state->watching) {
#if defined(__APPLE__)
    logseq_cancel_titlebar_drag(state);
#endif
    logseq_set_window_data(window, logseq_window_key, NULL);
    free(state);
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_wheel_source(value window_id, value timestamp) {
#if defined(__APPLE__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(window_id));
  LogseqWindowState *state = window ? logseq_get_window_data(window, logseq_window_key) : NULL;
  if (state && Int64_val(timestamp) != 0) {
    for (size_t i = 0; i < SDL_arraysize(state->wheel_sources); ++i)
      if (state->wheel_sources[i].timestamp == (Uint64)Int64_val(timestamp))
        return Val_int(state->wheel_sources[i].momentum ? 2 : 1);
  }
#else
  (void)window_id;
  (void)timestamp;
#endif
  return Val_int(0);
}

static bool logseq_expose_watch(void *userdata, SDL_Event *event) {
  LogseqWindowState *state = userdata;
#if defined(__APPLE__)
  /* SDL drops precision and phase. Capture line and momentum events during
     scrollWheel:, before polling a batch changes NSApp.currentEvent. */
  if (event->type == SDL_EVENT_MOUSE_WHEEL && event->wheel.windowID == state->window_id
      && SDL_GetCurrentThreadID() == state->thread) {
    id app = ((id (*)(Class, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
    id current = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("currentEvent"));
    if (((unsigned long (*)(id, SEL))objc_msgSend)(current, sel_registerName("type")) == 22) {
      bool momentum = ((unsigned long (*)(id, SEL))objc_msgSend)(current, sel_registerName("momentumPhase")) != 0;
      if (momentum || !((BOOL (*)(id, SEL))objc_msgSend)(current, sel_registerName("hasPreciseScrollingDeltas"))) {
        unsigned i = state->wheel_source_index++ % SDL_arraysize(state->wheel_sources);
        state->wheel_sources[i].timestamp = event->wheel.timestamp;
        state->wheel_sources[i].momentum = momentum;
      }
    }
  }
  if (SDL_GetCurrentThreadID() == state->thread && event->type == SDL_EVENT_WINDOW_FOCUS_LOST
      && event->window.windowID == state->window_id) {
    logseq_cancel_titlebar_drag(state);
  }
#endif
  if ((event->type == SDL_EVENT_PINCH_BEGIN ||
       event->type == SDL_EVENT_PINCH_UPDATE ||
       event->type == SDL_EVENT_PINCH_END) &&
      (event->pinch.windowID == state->window_id ||
       event->pinch.windowID == 0)) {
    int phase = event->type == SDL_EVENT_PINCH_BEGIN ? 0 :
      event->type == SDL_EVENT_PINCH_UPDATE ? 1 : 2;
    bool acquire = Caml_state_opt == NULL;
    if (acquire) caml_acquire_runtime_system();
    const value *callback = caml_named_value("logseq_host_pinch");
    if (callback != NULL) {
      value result = caml_callback2_exn(*callback, Val_long(phase),
                                        caml_copy_double(event->pinch.scale));
      if (Is_exception_result(result)) {
        char *message = caml_format_exception(Extract_exception(result));
        fprintf(stderr, "native pinch callback failed: %s\n", message);
        caml_stat_free(message);
      }
    }
    if (acquire) caml_release_runtime_system();
  }
  if (SDL_GetCurrentThreadID() == state->thread && !state->repainting &&
      event->type == SDL_EVENT_WINDOW_EXPOSED && event->window.windowID == state->window_id) {
    /* SDL can invoke this while its blocking event wait releases the runtime. */
    bool acquire = Caml_state_opt == NULL;
    if (acquire) caml_acquire_runtime_system();
    const value *callback = caml_named_value("logseq_native_expose");
    state->repainting = 1;
    value result = caml_callback_exn(*callback, Val_unit);
    state->repainting = 0;
    if (Is_exception_result(result)) caml_fatal_error("Native resize repaint failed");
    if (acquire) caml_release_runtime_system();
  }
  return 0;
}

CAMLprim value logseq_native_watch_expose(value id, value enabled) {
  CAMLparam2(id, enabled);
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  if (!window) caml_invalid_argument("Native expose watch requires a live window");
  LogseqWindowState *state = logseq_window_state(window);
  if (Bool_val(enabled) && !state->watching) {
    state->watching = 1;
    if (!SDL_AddEventWatch(logseq_expose_watch, state)) caml_failwith(SDL_GetError());
  } else if (!Bool_val(enabled) && state->watching) {
    SDL_RemoveEventWatch(logseq_expose_watch, state);
    state->watching = 0;
  }
  CAMLreturn(Val_unit);
}

/* Exercise the event-watch boundary used by SDL_WaitEventTimeout. */
CAMLprim value logseq_native_test_expose_unlocked(value id) {
  CAMLparam1(id);
  SDL_Event event = {0};
  event.type = SDL_EVENT_WINDOW_EXPOSED;
  event.window.windowID = Int_val(id);
  caml_release_runtime_system();
  bool result = SDL_PushEvent(&event);
  caml_acquire_runtime_system();
  if (!result) caml_failwith(SDL_GetError());
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_push_pinch(value id_v, value phase_v, value scale_v) {
  CAMLparam3(id_v, phase_v, scale_v);
  SDL_Event event = {0};
  switch (Int_val(phase_v)) {
  case 0: event.type = SDL_EVENT_PINCH_BEGIN; break;
  case 1: event.type = SDL_EVENT_PINCH_UPDATE; break;
  case 2: event.type = SDL_EVENT_PINCH_END; break;
  default: caml_invalid_argument("Invalid native pinch phase");
  }
  event.pinch.windowID = Int_val(id_v);
  event.pinch.scale = (float)Double_val(scale_v);
  caml_release_runtime_system();
  bool result = SDL_PushEvent(&event);
  caml_acquire_runtime_system();
  if (!result) caml_failwith(SDL_GetError());
  CAMLreturn(Val_unit);
}

/* A notification accompanies the pending flag so a quiet host can block
   without delaying cross-thread mailbox or platform-request delivery. */
CAMLprim value logseq_native_notify_event_loop(value unit_v) {
  CAMLparam1(unit_v);
  bool pushed = false;
  if (SDL_WasInit(SDL_INIT_EVENTS)) {
    SDL_Event event = {0};
    event.type = SDL_EVENT_USER;
    event.user.code = 0x4c53574b;
    /* Event watches can enter OCaml while SDL holds its watcher mutex.
       Never wait for that mutex while retaining the runtime lock. */
    caml_release_runtime_system();
    pushed = SDL_PushEvent(&event);
    caml_acquire_runtime_system();
    if (!pushed) caml_failwith(SDL_GetError());
  }
  CAMLreturn(Val_bool(pushed));
}

/* OCaml-internal: native_embed.ml's `external wakeup` lands here. */
CAMLprim void logseq_lui_wakeup(void) {
  const value *cb = caml_named_value("ocaml_host_wakeup");
  if (cb != NULL) {
    value res = caml_callback_exn(*cb, Val_unit);
    (void)Is_exception_result(res);
  }
}

/* OCaml-internal: native_embed.ml's `external platform_request` lands
   here with a "name\npayload" envelope; Bridge queues it for the main
   loop's per-frame drain. */
CAMLprim void logseq_lui_platform_request(value payload) {
  CAMLparam1(payload);
  const value *cb = caml_named_value("ocaml_host_platform_request");
  if (cb != NULL) {
    value res = caml_callback_exn(*cb, payload);
    (void)Is_exception_result(res);
  }
  CAMLreturn0;
}

static const char b64_alphabet[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static int b64_val(char c) {
  const char *p = b64_alphabet;
  while (*p && *p != c) p++;
  return *p == c ? (int)(p - b64_alphabet) : -1;
}

/* Same base64 decode as the bridge copy — used by transit/img data on
   the native path. */
CAMLprim value atob(value input) {
  CAMLparam1(input);
  CAMLlocal1(out);
  mlsize_t n = caml_string_length(input);
  const char *src = String_val(input);
  char *buf = malloc(n + 1);
  if (buf == NULL) caml_failwith("atob: oom");
  mlsize_t w = 0;
  for (mlsize_t i = 0; i < n;) {
    int vals[4] = {0, 0, 0, 0};
    int pad = 0;
    for (int k = 0; k < 4; k++) {
      if (i >= n) {
        pad = 4 - k;
        vals[k] = 0;
      } else if (src[i] == '=') {
        pad++;
        vals[k] = 0;
        i++;
      } else {
        int v = b64_val(src[i]);
        if (v < 0) {
          free(buf);
          caml_failwith("atob: bad base64");
        }
        vals[k] = v;
        i++;
      }
    }
    buf[w++] = (char)((vals[0] << 2) | (vals[1] >> 4));
    if (pad < 2) buf[w++] = (char)((vals[1] << 4) | (vals[2] >> 2));
    if (pad < 1) buf[w++] = (char)((vals[2] << 6) | vals[3]);
  }
  out = caml_alloc_initialized_string(w, buf);
  free(buf);
  CAMLreturn(out);
}

CAMLprim value require(value arg) {
  caml_failwith("require: lazy-asset chunks are web-only on native");
  return Val_unit;
}

CAMLprim value loadIconNames(value arg) {
  caml_failwith("loadIconNames: icon names are compiled in on native");
  return Val_unit;
}

static void logseq_set_window_always_on_top(SDL_Window *window, bool enabled);

CAMLprim value logseq_native_window_always_on_top(value id_v, value enabled_v) {
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  if (!window) caml_invalid_argument("Always-on-top requires a live window");
  logseq_set_window_always_on_top(window, Bool_val(enabled_v));
  return Val_unit;
}

#if !defined(__APPLE__)
static void logseq_set_window_always_on_top(SDL_Window *window, bool enabled) {
  if (!SDL_SetWindowAlwaysOnTop(window, enabled)) caml_failwith(SDL_GetError());
}

CAMLprim value logseq_native_install_accessibility(value id_v) {
  (void)id_v;
  caml_failwith("Cocoa accessibility requires macOS");
}

CAMLprim value logseq_native_remove_accessibility(value view_v) {
  (void)view_v;
  caml_failwith("Cocoa accessibility requires macOS");
}

CAMLprim value logseq_native_accessibility_publishing(value enabled_v) {
  (void)enabled_v;
  caml_failwith("Cocoa accessibility requires macOS");
}

CAMLprim value logseq_native_set_ime_character_rects(value id_v, value marked_v, value rects_v) {
  (void)id_v;
  (void)marked_v;
  (void)rects_v;
  return Val_unit;
}
#endif

#if defined(__APPLE__)
#include <CoreAudio/CoreAudio.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreMedia/CMTime.h>
#include "host_http_video.h"
#include <math.h>

/* Intel passes a hidden result pointer for CGRect. The Objective-C
   dispatcher must account for it before looking up the receiver. */
#if defined(__x86_64__)
#define LOGSEQ_SEND_RECT objc_msgSend_stret
#else
#define LOGSEQ_SEND_RECT objc_msgSend
#endif

static CGRect logseq_get_rect(id receiver, const char *name) {
  return ((CGRect (*)(id, SEL))LOGSEQ_SEND_RECT)(receiver, sel_registerName(name));
}

static CGRect logseq_rect_to_window(id view, CGRect rect) {
  return ((CGRect (*)(id, SEL, CGRect, id))LOGSEQ_SEND_RECT)(
      view, sel_registerName("convertRect:toView:"), rect, nil);
}

static CGRect logseq_rect_to_screen(id window, CGRect rect) {
  return ((CGRect (*)(id, SEL, CGRect))LOGSEQ_SEND_RECT)(
      window, sel_registerName("convertRectToScreen:"), rect);
}

typedef struct { unsigned long location, length; } LogseqImeRange;
typedef struct { double x, y, h, wrap_edge; } LogseqImeCaret;
static CGRect (*ime_first_rect_parent)(id, SEL, LogseqImeRange, LogseqImeRange *);
static Ivar ime_marked_text;
static const char ime_snapshot_key;

/* Cocoa can ask for the next conversion segment before SDL queues its
   selection event. Answer from the shaped marked-text snapshot, using the
   requested UTF-16 range instead of SDL's last selection rectangle. */
static CGRect logseq_ime_first_rect(id responder, SEL selector, LogseqImeRange range,
                                   LogseqImeRange *actual) {
  CFArrayRef snapshot = (CFArrayRef)objc_getAssociatedObject(responder, &ime_snapshot_key);
  if (!snapshot) return ime_first_rect_parent(responder, selector, range, actual);
  /* SDL exposes the text through an event and returns nil from
     attributedSubstringForProposedRange:. Check the Cocoa responder's
     current text so a replacement or unmark cannot reuse old geometry. */
  id marked = object_getIvar(responder, ime_marked_text);
  if (!marked || !CFEqual((CFTypeRef)marked, CFArrayGetValueAtIndex(snapshot, 0)))
    return ime_first_rect_parent(responder, selector, range, actual);
  CFDataRef data = (CFDataRef)CFArrayGetValueAtIndex(snapshot, 1);
  size_t count = (size_t)CFDataGetLength(data) / sizeof(LogseqImeCaret);
  const LogseqImeCaret *carets = (const LogseqImeCaret *)CFDataGetBytePtr(data);
  size_t first = range.location;
  if (first >= count || carets[first].h <= 0.)
    return ime_first_rect_parent(responder, selector, range, actual);
  size_t max_length = count - first - 1;
  size_t covered = range.length < max_length ? range.length : max_length;
  double left = carets[first].x, right = left;
  const double y = carets[first].y, height = carets[first].h;
  for (size_t i = 1; i <= covered; i++) {
    const LogseqImeCaret caret = carets[first + i];
    if (caret.y != y || caret.h <= 0.) {
      const double edge = carets[first + i - 1].wrap_edge;
      if (edge < left) left = edge;
      if (edge > right) right = edge;
      covered = i;
      break;
    }
    if (caret.x < left) left = caret.x;
    if (caret.x > right) right = caret.x;
  }

  id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  id window = send(responder, sel_registerName("window"));
  id view = send(window, sel_registerName("contentView"));
  CGRect bounds = logseq_get_rect(view, "bounds");
  CGRect rect = CGRectMake(left, bounds.size.height - y - height,
                          right > left ? right - left : 1., height);
  if (actual) *actual = (LogseqImeRange){first, covered};
  return logseq_rect_to_screen(window, rect);
}

CAMLprim value logseq_native_set_ime_character_rects(value id_v, value marked_v, value rects_v) {
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  id responder = send(window, sel_registerName("firstResponder"));
  /* The hook is specific to the SDL Cocoa input view. Other first
     responders and SDL versions without this class use the SDL area. */
  if (!responder || strcmp(object_getClassName(responder), "SDL3TranslatorResponder"))
    return Val_unit;
  size_t count = Wosize_val(rects_v) / (4 * Double_wosize);
  if (!count) {
    objc_setAssociatedObject(responder, &ime_snapshot_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return Val_unit;
  }
  if (!ime_first_rect_parent) {
    Class cls = object_getClass(responder);
    Ivar marked_text = class_getInstanceVariable(cls, "_markedText");
    Method method = class_getInstanceMethod(cls,
        sel_registerName("firstRectForCharacterRange:actualRange:"));
    if (!method || !marked_text || ivar_getTypeEncoding(marked_text)[0] != '@')
      return Val_unit;
    ime_marked_text = marked_text;
    ime_first_rect_parent = (void *)method_setImplementation(method, (IMP)logseq_ime_first_rect);
  }
  CFStringRef marked = CFStringCreateWithBytes(NULL, (const UInt8 *)String_val(marked_v),
    caml_string_length(marked_v), kCFStringEncodingUTF8, false);
  if (!marked) {
    objc_setAssociatedObject(responder, &ime_snapshot_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return Val_unit;
  }
  CFMutableDataRef data = CFDataCreateMutable(NULL, 0);
  if (!data) {
    CFRelease(marked);
    caml_raise_out_of_memory();
  }
  CFDataSetLength(data, (CFIndex)(count * sizeof(LogseqImeCaret)));
  LogseqImeCaret *items = (LogseqImeCaret *)CFDataGetMutableBytePtr(data);
  for (size_t i = 0; i < count; i++) {
    items[i] = (LogseqImeCaret){Double_field(rects_v, 4 * i),
                              Double_field(rects_v, 4 * i + 1),
                              Double_field(rects_v, 4 * i + 2),
                              Double_field(rects_v, 4 * i + 3)};
  }
  const void *pieces[] = {marked, data};
  CFArrayRef snapshot = CFArrayCreate(NULL, pieces, 2, &kCFTypeArrayCallBacks);
  CFRelease(marked);
  CFRelease(data);
  if (!snapshot) caml_raise_out_of_memory();
  objc_setAssociatedObject(responder, &ime_snapshot_key, (id)snapshot, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  CFRelease(snapshot);
  return Val_unit;
}
#include <ImageIO/ImageIO.h>
#include <IOSurface/IOSurface.h>
#include <libproc.h>
#include <math.h>
#include <sys/resource.h>
#include <unistd.h>

/* Host-facing helpers from lui_ax.h. This file uses the Objective-C ABI
   from C; NSPoint is CGPoint on macOS. */
extern id LuiAxTopElements(id view);
extern id LuiAxHitTest(id view, CGPoint point);
extern id LuiAxFocusedElement(id view);

static _Thread_local bool logseq_ax_publishing;
static IMP logseq_ax_value_setter;
static IMP logseq_ax_disclosed_setter;

static bool logseq_ax_secure_field(id element) {
  id subrole = ((id (*)(id, SEL))objc_msgSend)(
    element, sel_registerName("accessibilitySubrole"));
  const char *name = ((const char *(*)(id, SEL))objc_msgSend)(
    subrole, sel_registerName("UTF8String"));
  return name && strcmp(name, "AXSecureTextField") == 0;
}

/* The pinned bridge uses its public action setters when publishing model
   updates. Call AppKit storage directly for those writes to avoid echoing
   them back as user input. The model can use field contents as a label,
   so secure fields must suppress both the value and the computed label. */
static void logseq_ax_set_value(id element, SEL selector, id value) {
  struct objc_super super = {element, class_getSuperclass(objc_getClass("LuiAxElement"))};
  if (logseq_ax_publishing) {
    ((void (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(
      &super, selector, logseq_ax_secure_field(element) ? nil : value);
  } else {
    /* The bridge setter queues the request and also writes AppKit storage.
       Preserve the published value until the host accepts the edit and
       publishes it, including when the control is a non-editable picker. */
    id published = ((id (*)(id, SEL))objc_msgSend)(
      element, sel_registerName("accessibilityValue"));
    ((id (*)(id, SEL))objc_msgSend)(published, sel_registerName("retain"));
    ((void (*)(id, SEL, id))logseq_ax_value_setter)(element, selector, value);
    ((void (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&super, selector, published);
    ((void (*)(id, SEL))objc_msgSend)(published, sel_registerName("release"));
  }
}

static void logseq_ax_set_label(id element, SEL selector, id label) {
  struct objc_super super = {element, class_getSuperclass(objc_getClass("LuiAxElement"))};
  ((void (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(
    &super, selector, logseq_ax_secure_field(element) ? nil : label);
}

static void logseq_ax_set_character_count(id element, SEL selector, long count) {
  struct objc_super super = {element, class_getSuperclass(objc_getClass("LuiAxElement"))};
  ((void (*)(struct objc_super *, SEL, long))objc_msgSendSuper)(
    &super, selector, logseq_ax_secure_field(element) ? 0 : count);
}

static void logseq_ax_set_disclosed(id element, SEL selector, BOOL disclosed) {
  if (logseq_ax_publishing) {
    struct objc_super super = {element, class_getSuperclass(objc_getClass("LuiAxElement"))};
    ((void (*)(struct objc_super *, SEL, BOOL))objc_msgSendSuper)(&super, selector, disclosed);
  } else {
    ((void (*)(id, SEL, BOOL))logseq_ax_disclosed_setter)(element, selector, disclosed);
  }
}

CAMLprim value logseq_native_accessibility_publishing(value enabled_v) {
  logseq_ax_publishing = Bool_val(enabled_v);
  return Val_unit;
}

static BOOL logseq_ax_is_element(id view, SEL selector) {
  (void)view; (void)selector;
  return NO;
}

static id logseq_ax_children(id view, SEL selector) {
  /* Keep native subviews (such as embedded web views) in AppKit's tree. */
  struct objc_super super = {view, class_getSuperclass(object_getClass(view))};
  id native = ((id (*)(struct objc_super *, SEL))objc_msgSendSuper)(&super, selector);
  id children = LuiAxTopElements(view);
  return native ? ((id (*)(id, SEL, id))objc_msgSend)(
    native, sel_registerName("arrayByAddingObjectsFromArray:"), children) : children;
}

static bool logseq_ax_layout_group(id element) {
  id role = ((id (*)(id, SEL))objc_msgSend)(element, sel_registerName("accessibilityRole"));
  const char *name = ((const char *(*)(id, SEL))objc_msgSend)(role, sel_registerName("UTF8String"));
  return name && (strcmp(name, "AXGroup") == 0 || strcmp(name, "AXSplitGroup") == 0);
}

static bool logseq_ax_in_dialog(id element) {
  Class bridge_element = objc_getClass("LuiAxElement");
  SEL is_kind = sel_registerName("isKindOfClass:");
  SEL parent = sel_registerName("accessibilityParent");
  for (; ((BOOL (*)(id, SEL, Class))objc_msgSend)(element, is_kind, bridge_element);
       element = ((id (*)(id, SEL))objc_msgSend)(element, parent)) {
    id subrole = ((id (*)(id, SEL))objc_msgSend)(
      element, sel_registerName("accessibilitySubrole"));
    const char *name = ((const char *(*)(id, SEL))objc_msgSend)(
      subrole, sel_registerName("UTF8String"));
    if (name && strcmp(name, "AXDialog") == 0) return true;
  }
  return false;
}

/* A split pane or overlay wrapper can overlap another branch's titlebar
   controls. When the bridge hits such a group, look for a concrete element
   in the overlapping branches before returning the group itself. */
static id logseq_ax_hit_control(id children, CGPoint point) {
  unsigned long count =
    ((unsigned long (*)(id, SEL))objc_msgSend)(children, sel_registerName("count"));
  while (count > 0) {
    id child = ((id (*)(id, SEL, unsigned long))objc_msgSend)(
      children, sel_registerName("objectAtIndex:"), --count);
    CGRect frame = logseq_get_rect(child, "accessibilityFrame");
    if (!CGRectContainsPoint(frame, point)) continue;
    id descendants = ((id (*)(id, SEL))objc_msgSend)(
      child, sel_registerName("accessibilityChildren"));
    id hit = logseq_ax_hit_control(descendants, point);
    if (hit) return hit;
    if (!logseq_ax_layout_group(child)) return child;
  }
  return nil;
}

static id logseq_ax_hit_test(id view, SEL selector, CGPoint point) {
  struct objc_super super = {view, class_getSuperclass(object_getClass(view))};
  id native = ((id (*)(struct objc_super *, SEL, CGPoint))objc_msgSendSuper)(
    &super, selector, point);
  id hit = LuiAxHitTest(view, point);
  if (native && native != view && native != hit &&
      !((BOOL (*)(id, SEL, Class))objc_msgSend)(
        native, sel_registerName("isKindOfClass:"), objc_getClass("LuiAxElement")))
    return native;
  /* Blank areas in a presented popover belong to its AXDialog subtree. */
  if (hit != view && logseq_ax_layout_group(hit) && !logseq_ax_in_dialog(hit)) {
    id control = logseq_ax_hit_control(LuiAxTopElements(view), point);
    if (control) return control;
  }
  return hit;
}

static id logseq_ax_focused(id view, SEL selector) {
  (void)selector;
  return LuiAxFocusedElement(view);
}

static IMP logseq_ax_window_focused_parent;

static id logseq_ax_window_focused(id window, SEL selector) {
  id view = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  id focused = LuiAxFocusedElement(view);
  if (focused && focused != view) return focused;
  return ((id (*)(id, SEL))logseq_ax_window_focused_parent)(window, selector);
}

CAMLprim value logseq_native_install_accessibility(value id_v) {
  CAMLparam1(id_v);
  CAMLlocal2(result, pointer);
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  id view = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  if (!view) caml_failwith("Accessibility requires a Cocoa content view");

  /* Subclass the existing SDL view instance to keep its rendering,
     responder chain, and SDL input methods intact. */
  Class original = object_getClass(view);
  Class container = objc_getClass("LogseqAccessibilityContentView");
  if (!container) {
    container = objc_allocateClassPair(original, "LogseqAccessibilityContentView", 0);
    if (!container) caml_failwith("Unable to allocate Cocoa accessibility container");
    const struct { const char *selector; IMP implementation; } methods[] = {
      {"isAccessibilityElement", (IMP)logseq_ax_is_element},
      {"accessibilityChildren", (IMP)logseq_ax_children},
      {"accessibilityHitTest:", (IMP)logseq_ax_hit_test},
      {"accessibilityFocusedUIElement", (IMP)logseq_ax_focused}
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
      SEL selector = sel_registerName(methods[i].selector);
      Method method = class_getInstanceMethod(original, selector);
      if (!method || !class_addMethod(container, selector, methods[i].implementation,
                                      method_getTypeEncoding(method))) {
        objc_disposeClassPair(container);
        caml_failwith("Unable to install Cocoa accessibility methods");
      }
    }
    objc_registerClassPair(container);

    /* AppKit's application-level focus query starts at NSWindow. SDL
       observes that window with KVO, so leave its instance class intact. */
    Class window_class = objc_getClass("SDL3Window");
    SEL selector = sel_registerName("accessibilityFocusedUIElement");
    Method method = window_class ? class_getInstanceMethod(window_class, selector) : NULL;
    if (!method) caml_failwith("SDL Cocoa accessibility focus is unavailable");
    logseq_ax_window_focused_parent = method_getImplementation(method);
    class_replaceMethod(window_class, selector, (IMP)logseq_ax_window_focused,
                        method_getTypeEncoding(method));

    Class element = objc_getClass("LuiAxElement");
    SEL set_value = sel_registerName("setAccessibilityValue:");
    SEL set_label = sel_registerName("setAccessibilityLabel:");
    SEL set_character_count = sel_registerName("setAccessibilityNumberOfCharacters:");
    SEL set_disclosed = sel_registerName("setAccessibilityDisclosed:");
    Method value_method = element ? class_getInstanceMethod(element, set_value) : NULL;
    Method label_method = element ? class_getInstanceMethod(element, set_label) : NULL;
    Method count_method = element ? class_getInstanceMethod(element, set_character_count) : NULL;
    Method disclosed_method = element ? class_getInstanceMethod(element, set_disclosed) : NULL;
    if (!value_method || !label_method || !count_method || !disclosed_method)
      caml_failwith("LUI accessibility setters are unavailable");
    class_replaceMethod(element, set_label, (IMP)logseq_ax_set_label,
                        method_getTypeEncoding(label_method));
    class_replaceMethod(element, set_character_count, (IMP)logseq_ax_set_character_count,
                        method_getTypeEncoding(count_method));
    logseq_ax_value_setter = method_setImplementation(value_method, (IMP)logseq_ax_set_value);
    logseq_ax_disclosed_setter =
      method_setImplementation(disclosed_method, (IMP)logseq_ax_set_disclosed);
  }
  if (class_getSuperclass(container) != original)
    caml_failwith("Unexpected SDL Cocoa content view class");
  object_setClass(view, container);
  BOOL flipped = ((BOOL (*)(id, SEL))objc_msgSend)(view, sel_registerName("isFlipped"));
  pointer = caml_copy_nativeint((intnat)view);
  result = caml_alloc_tuple(2);
  Store_field(result, 0, pointer);
  Store_field(result, 1, Val_bool(flipped));
  CAMLreturn(result);
}

CAMLprim value logseq_native_remove_accessibility(value view_v) {
  id view = (id)Nativeint_val(view_v);
  Class container = object_getClass(view);
  if (container == objc_getClass("LogseqAccessibilityContentView"))
    object_setClass(view, class_getSuperclass(container));
  return Val_unit;
}

/* Keep the level change in AppKit: routing the same operation through
   SDL was observed to terminate the host shortly after menu activation. */
static void logseq_set_window_always_on_top(SDL_Window *window, bool enabled) {
  id native_window = (id)logseq_cocoa_window(window);
  if (!native_window) caml_failwith("Always-on-top requires a Cocoa window");
  ((void (*)(id, SEL, long))objc_msgSend)(
      native_window, sel_registerName("setLevel:"), enabled ? 3L : 0L);
}

CAMLprim value logseq_native_memory_usage(value unit_v) {
  CAMLparam1(unit_v);
  CAMLlocal1(out);
  struct rusage_info_v4 usage = {0};
  if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0)
    caml_failwith("Cannot read native process memory usage");
  out = caml_alloc_tuple(3);
  Store_field(out, 0, Val_long(usage.ri_phys_footprint));
  Store_field(out, 1, Val_long(usage.ri_resident_size));
  Store_field(out, 2, Val_long(usage.ri_lifetime_max_phys_footprint));
  CAMLreturn(out);
}

CAMLprim value logseq_native_window_presentable(value id_v) {
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  if (!window) caml_invalid_argument("Presentation requires a live window");
  if (!logseq_cocoa_window(window)) caml_failwith(SDL_GetError());
  id native_window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  unsigned long state = ((unsigned long (*)(id, SEL))objc_msgSend)(native_window,
                                                   sel_registerName("occlusionState"));
  return Val_bool((state & (1UL << 1)) != 0);
}

CAMLprim value logseq_native_set_metal_layer_style(value id_v, value scale_v, value rgba_v) {
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  id native_window = (id)logseq_cocoa_window(window);
  if (!native_window) caml_invalid_argument("Metal layer style requires a Cocoa window");
  SDL_PropertiesID props = SDL_GetWindowProperties(window);
  long tag = SDL_GetNumberProperty(props, SDL_PROP_WINDOW_COCOA_METAL_VIEW_TAG_NUMBER, 0);
  id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  id content = send(native_window, sel_registerName("contentView"));
  id view = tag ? ((id (*)(id, SEL, long))objc_msgSend)(content, sel_registerName("viewWithTag:"), tag) : nil;
  id layer = send(view, sel_registerName("layer"));
  if (!layer) caml_failwith("Cannot find the SDL Metal layer");

  /* SDL's disabled size watcher also set contentsScale. Keep that in step
     with the submitted scene so backing-scale changes still take effect. */
  ((void (*)(id, SEL, double))objc_msgSend)(layer, sel_registerName("setContentsScale:"), Double_val(scale_v));

  /* Keep the last frame at its own scale as AppKit resizes the view.
     Fill any newly exposed area with the same opaque clear as the scene. */
  extern const CFStringRef kCAGravityTopLeft, kCAGravityResize;
  CGColorRef color = NULL;
  if (Int_val(Field(rgba_v, 3)) == 255) {
    color = CGColorCreateSRGB(Int_val(Field(rgba_v, 0)) / 255.,
                              Int_val(Field(rgba_v, 1)) / 255.,
                              Int_val(Field(rgba_v, 2)) / 255., 1.);
  }
  ((void (*)(id, SEL, CGColorRef))objc_msgSend)(
      layer, sel_registerName("setBackgroundColor:"), color);
  ((void (*)(id, SEL, CFStringRef))objc_msgSend)(
      layer, sel_registerName("setContentsGravity:"), color ? kCAGravityTopLeft : kCAGravityResize);
  if (color) CGColorRelease(color);
  return Val_unit;
}

/* A bare binary never goes through LaunchServices so the NSApp can end
   up registered-but-inactive: raise_window reorders the window yet the
   server still routes clicks only after the process activates, which on
   its own can swallow the first click (or all of them). Activating the
   shared application once after window creation restores input
   routing. */
CAMLprim void logseq_native_activate(void) {
  Class cls = objc_getClass("NSApplication");
  if (cls == Nil) return;
  SEL shared = sel_registerName("sharedApplication");
  id app = ((id (*)(Class, SEL))objc_msgSend)(cls, shared);
  if (app == nil) return;
  SEL policy = sel_registerName("setActivationPolicy:");
  ((void (*)(id, SEL, long))objc_msgSend)(
      app, policy, 0L /* NSApplicationActivationPolicyRegular */);
  /* finishLaunching is a no-op once the app has launched; for an
     unbundled binary it completes the registration user events
     require. */
  SEL finish = sel_registerName("finishLaunching");
  ((void (*)(id, SEL))objc_msgSend)(app, finish);
  SEL activate = sel_registerName("activateIgnoringOtherApps:");
  ((void (*)(id, SEL, int))objc_msgSend)(app, activate, 1);
}

/* macOS main menu. SDL only installs its minimal default menu, so the
   host builds a real NSMenu bar: every item carries a command tag and
   fires the single LogseqMenuTarget action, which forwards the tag to
   the "ocaml_host_menu_command" named value registered in
   logseq_native.ml. OCaml owns the dispatch table. Direct Edit actions
   are injected as SDL key events so they behave
   identically to the keyboard, app commands reuse the app's menu-*
   platform_event contract, and OS verbs go back out through
   logseq_native_app_op below. */

/* Command tags — keep in sync with menu_command in logseq_native.ml. */
enum {
  kMenuAbout = 1,
  kMenuHide,
  kMenuHideOthers,
  kMenuShowAll,
  kMenuQuit,
  kMenuUndo,
  kMenuRedo,
  kMenuCut,
  kMenuCopy,
  kMenuPaste,
  kMenuSelectAll,
  kMenuFullScreen,
  kMenuToggleSidebar,
  kMenuReload,
  kMenuMinimize,
  kMenuZoom,
  kMenuClose,
  kMenuHelp,
  kMenuNewWindow,
  kMenuAlwaysOnTop,
  kMenuSettings,
  kMenuToggleWideMode,
  kMenuKeyboardShortcuts,
  kMenuZoomIn,
  kMenuZoomOut,
  kMenuResetZoom,
  kMenuCloseTab,
  kMenuCloseWindow
};

static id logseq_menu_target = nil;

static bool logseq_menu_key_equivalent(id sender, id event) {
  if (event == nil || ((unsigned long(*)(id, SEL))objc_msgSend)(
          event, sel_registerName("type")) != 10) return false;
  id key = ((id(*)(id, SEL))objc_msgSend)(sender, sel_registerName("keyEquivalent"));
  id chars = ((id(*)(id, SEL))objc_msgSend)(event, sel_registerName("charactersIgnoringModifiers"));
  if (key == nil || chars == nil || ((unsigned long(*)(id, SEL))objc_msgSend)(
          key, sel_registerName("length")) == 0) return false;
  const unsigned long modifiers = (1UL << 17) | (1UL << 18) | (1UL << 19) | (1UL << 20);
  unsigned long actual = ((unsigned long(*)(id, SEL))objc_msgSend)(event, sel_registerName("modifierFlags"));
  unsigned long expected = ((unsigned long(*)(id, SEL))objc_msgSend)(sender, sel_registerName("keyEquivalentModifierMask"));
  if ((actual & modifiers) != (expected & modifiers)) return false;
  key = ((id(*)(id, SEL))objc_msgSend)(key, sel_registerName("lowercaseString"));
  chars = ((id(*)(id, SEL))objc_msgSend)(chars, sel_registerName("lowercaseString"));
  return ((bool(*)(id, SEL, id))objc_msgSend)(key, sel_registerName("isEqualToString:"), chars);
}

static void logseq_menu_dispatch(id sender, id event) {
  long tag = ((long (*)(id, SEL))objc_msgSend)(sender,
                                               sel_registerName("tag"));
  /* SDL already receives these shortcuts. Only dispatch direct menu actions. */
  if (((tag >= kMenuUndo && tag <= kMenuSelectAll) ||
       tag == kMenuCloseTab || tag == kMenuCloseWindow) &&
      logseq_menu_key_equivalent(sender, event)) return;
  /* AppKit also dispatches menus inside SDL's unlocked event wait. */
  bool acquire = Caml_state_opt == NULL;
  if (acquire) caml_acquire_runtime_system();
  const value *cb = caml_named_value("ocaml_host_menu_command");
  if (cb != NULL) {
    value res = caml_callback_exn(*cb, Val_long(tag));
    (void)Is_exception_result(res);
  }
  if (acquire) caml_release_runtime_system();
  if (tag == kMenuAlwaysOnTop) {
    long state = ((long (*)(id, SEL))objc_msgSend)(
        sender, sel_registerName("state"));
    ((void (*)(id, SEL, long))objc_msgSend)(
        sender, sel_registerName("setState:"), state == 0 ? 1 : 0);
  }
}

static void logseq_menu_action(id self, SEL _cmd, id sender) {
  (void)self;
  (void)_cmd;
  id app = ((id(*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  id event = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("currentEvent"));
  logseq_menu_dispatch(sender, event);
}

static id menu_nsstr(const char *s) {
  return ((id(*)(id, SEL, const char *))objc_msgSend)(
      (id)objc_getClass("NSString"),
      sel_registerName("stringWithUTF8String:"), s);
}

static id menu_alloc(Class cls) {
  return ((id(*)(Class, SEL))objc_msgSend)(cls, sel_registerName("alloc"));
}

static id new_menu(id title) {
  return ((id(*)(id, SEL, id))objc_msgSend)(
      menu_alloc(objc_getClass("NSMenu")),
      sel_registerName("initWithTitle:"), title);
}

static void menu_add_sep(id menu) {
  id sep = ((id(*)(id, SEL))objc_msgSend)(
      (id)objc_getClass("NSMenuItem"), sel_registerName("separatorItem"));
  ((void (*)(id, SEL, id))objc_msgSend)(
      menu, sel_registerName("addItem:"), sep);
}

static id menu_add_item(id menu, const char *title, const char *key,
                        unsigned long mods, long tag) {
  id item = ((id(*)(id, SEL, id, SEL, id))objc_msgSend)(
      menu_alloc(objc_getClass("NSMenuItem")),
      sel_registerName("initWithTitle:action:keyEquivalent:"),
      menu_nsstr(title), sel_registerName("logseqMenuAction:"),
      menu_nsstr(key));
  ((void (*)(id, SEL, unsigned long))objc_msgSend)(
      item, sel_registerName("setKeyEquivalentModifierMask:"), mods);
  ((void (*)(id, SEL, id))objc_msgSend)(
      item, sel_registerName("setTarget:"), logseq_menu_target);
  ((void (*)(id, SEL, long))objc_msgSend)(
      item, sel_registerName("setTag:"), tag);
  ((void (*)(id, SEL, id))objc_msgSend)(
      menu, sel_registerName("addItem:"), item);
  ((void (*)(id, SEL))objc_msgSend)(item, sel_registerName("release"));
  return item;
}

static id menu_add_submenu(id main, const char *title) {
  id item = ((id(*)(id, SEL, id, SEL, id))objc_msgSend)(
      menu_alloc(objc_getClass("NSMenuItem")),
      sel_registerName("initWithTitle:action:keyEquivalent:"),
      menu_nsstr(title), (SEL)NULL, menu_nsstr(""));
  id sub = new_menu(menu_nsstr(title));
  ((void (*)(id, SEL, id))objc_msgSend)(
      item, sel_registerName("setSubmenu:"), sub);
  ((void (*)(id, SEL, id))objc_msgSend)(
      main, sel_registerName("addItem:"), item);
  ((void (*)(id, SEL))objc_msgSend)(item, sel_registerName("release"));
  ((void (*)(id, SEL))objc_msgSend)(sub, sel_registerName("release"));
  return sub;
}

static void ensure_menu_target(void) {
  if (logseq_menu_target == nil) {
    Class t = objc_allocateClassPair(objc_getClass("NSObject"),
                                     "LogseqMenuTarget", 0);
    class_addMethod(t, sel_registerName("logseqMenuAction:"),
                    (IMP)logseq_menu_action, "v@:@");
    objc_registerClassPair(t);
    logseq_menu_target =
        ((id(*)(Class, SEL))objc_msgSend)(t, sel_registerName("new"));
  }
}

static void menu_add_edit_items(id edit, bool include_copy) {
  const unsigned long modCmd = 1UL << 20;
  menu_add_item(edit, "Cut", "x", modCmd, kMenuCut);
  if (include_copy) menu_add_item(edit, "Copy", "c", modCmd, kMenuCopy);
  menu_add_item(edit, "Paste", "v", modCmd, kMenuPaste);
  menu_add_item(edit, "Select All", "a", modCmd, kMenuSelectAll);
}

CAMLprim value logseq_native_install_menus(value workspace) {
  id pool = ((id(*)(id, SEL))objc_msgSend)(
      menu_alloc(objc_getClass("NSAutoreleasePool")),
      sel_registerName("init"));
  Class appcls = objc_getClass("NSApplication");
  id app = appcls == Nil
               ? nil
               : ((id(*)(Class, SEL))objc_msgSend)(
                     appcls, sel_registerName("sharedApplication"));
  if (app != nil) {
    ensure_menu_target();
    const unsigned long modShift = 1UL << 17, modOpt = 1UL << 19,
                        modCmd = 1UL << 20;

    id main = new_menu(menu_nsstr(""));

    id appm = menu_add_submenu(main, "Logseq");
    menu_add_item(appm, "About Logseq", "", 0, kMenuAbout);
    menu_add_sep(appm);
    menu_add_item(appm, "Settings\xE2\x80\xA6", ",", modCmd, kMenuSettings);
    menu_add_sep(appm);
    menu_add_item(appm, "Hide Logseq", "h", modCmd, kMenuHide);
    menu_add_item(appm, "Hide Others", "h", modCmd | modOpt,
                  kMenuHideOthers);
    menu_add_item(appm, "Show All", "", 0, kMenuShowAll);
    menu_add_sep(appm);
    menu_add_item(appm, "Quit Logseq", "q", modCmd, kMenuQuit);

    id edit = menu_add_submenu(main, "Edit");
    menu_add_item(edit, "Undo", "z", modCmd, kMenuUndo);
    menu_add_item(edit, "Redo", "z", modCmd | modShift, kMenuRedo);
    menu_add_sep(edit);
    menu_add_edit_items(edit, true);

    id view = menu_add_submenu(main, "View");
    /* AppKit injects its own stateful fullscreen item for fullscreen-capable
       windows. Adding another static item duplicates it and never changes to
       Exit Full Screen. */
    menu_add_item(view, "Toggle Left Sidebar", "", 0, kMenuToggleSidebar);
    menu_add_item(view, "Toggle Wide Mode", "", 0, kMenuToggleWideMode);
    menu_add_sep(view);
    menu_add_item(view, "Zoom In", "=", modCmd, kMenuZoomIn);
    menu_add_item(view, "Zoom Out", "-", modCmd, kMenuZoomOut);
    menu_add_item(view, "Reset Zoom", "0", modCmd, kMenuResetZoom);
    menu_add_sep(view);
    menu_add_item(view, "Reload Page", "r", modCmd, kMenuReload);

    id winm = menu_add_submenu(main, "Window");
    menu_add_item(winm, "New Window", "n", modCmd, kMenuNewWindow);
    menu_add_sep(winm);
    menu_add_item(winm, "Minimize", "m", modCmd, kMenuMinimize);
    menu_add_item(winm, "Zoom", "", 0, kMenuZoom);
    menu_add_sep(winm);
    if (Bool_val(workspace)) {
      menu_add_item(winm, "Close Tab", "w", modCmd, kMenuCloseTab);
      menu_add_item(winm, "Close Window", "w", modCmd | modShift, kMenuCloseWindow);
    } else {
      menu_add_item(winm, "Close", "w", modCmd, kMenuClose);
    }
    menu_add_sep(winm);
    menu_add_item(winm, "Always on Top", "", 0, kMenuAlwaysOnTop);
    ((void (*)(id, SEL, id))objc_msgSend)(
        app, sel_registerName("setWindowsMenu:"), winm);

    id help = menu_add_submenu(main, "Help");
    menu_add_item(help, "Keyboard Shortcuts", "", 0,
                  kMenuKeyboardShortcuts);
    menu_add_item(help, "Logseq Documentation", "", 0, kMenuHelp);
    ((void (*)(id, SEL, id))objc_msgSend)(
        app, sel_registerName("setHelpMenu:"), help);

    ((void (*)(id, SEL, id))objc_msgSend)(
        app, sel_registerName("setMainMenu:"), main);
    ((void (*)(id, SEL))objc_msgSend)(main, sel_registerName("release"));
  }
  ((void (*)(id, SEL))objc_msgSend)(pool, sel_registerName("drain"));
  return Val_unit;
}

/* A customized shortcut belongs to the application keymap. Remove any
   stale default from the menu without disturbing direct menu actions. */
CAMLprim value logseq_native_close_menu_keys(value tab, value window) {
  id app = ((id(*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  id menu = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("windowsMenu"));
  for (long tag = kMenuCloseTab; tag <= kMenuCloseWindow; ++tag) {
    id item = ((id(*)(id, SEL, long))objc_msgSend)(menu, sel_registerName("itemWithTag:"), tag);
    bool bound = Bool_val(tag == kMenuCloseTab ? tab : window);
    ((void(*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setKeyEquivalent:"),
                                        menu_nsstr(bound ? "w" : ""));
  }
  return Val_unit;
}

/* AppKit verbs the menu routes back out of the OCaml dispatch — they
   act on NSApp (hide/about) or the key window (miniaturize/zoom/
   close/fullscreen), addressed by small op ids so one stub covers
   them all. */
CAMLprim void logseq_native_app_op(value tag) {
  Class appcls = objc_getClass("NSApplication");
  if (appcls == Nil) return;
  id app = ((id(*)(Class, SEL))objc_msgSend)(
      appcls, sel_registerName("sharedApplication"));
  if (app == nil) return;
  id win = ((id(*)(id, SEL))objc_msgSend)(app,
                                         sel_registerName("keyWindow"));
  if (win == nil)
    win = ((id(*)(id, SEL))objc_msgSend)(app,
                                        sel_registerName("mainWindow"));
  id target = nil;
  SEL op = NULL;
  switch (Long_val(tag)) {
  case 0: target = app; op = sel_registerName("orderFrontStandardAboutPanel:"); break;
  case 1: target = app; op = sel_registerName("hide:"); break;
  case 2: target = app; op = sel_registerName("hideOtherApplications:"); break;
  case 3: target = app; op = sel_registerName("unhideAllApplications:"); break;
  case 4: target = win; op = sel_registerName("performMiniaturize:"); break;
  case 5: target = win; op = sel_registerName("performZoom:"); break;
  case 6: target = win; op = sel_registerName("performClose:"); break;
  case 7: target = win; op = sel_registerName("toggleFullScreen:"); break;
  default: return;
  }
  if (target == nil) return;
  ((void (*)(id, SEL, id))objc_msgSend)(target, op, nil);
}

/* A titlebar gesture belongs to the region at mouse-down, regardless of
   the pointer's previous hover position or movement after the press. */
static bool logseq_titlebar_press(SDL_Window *window, id event) {
  id cocoa = (id)logseq_cocoa_window(window);
  ((void (*)(id, SEL, int))objc_msgSend)(
      cocoa, sel_registerName("setMovableByWindowBackground:"), 0);
  LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
  if (!state || !state->count) return false;
  typedef struct { double x, y; } point_t;
  point_t location = ((point_t (*)(id, SEL))objc_msgSend)(
      event, sel_registerName("locationInWindow"));
  for (long index = 0; index < 3; index++) {
    id button = ((id (*)(id, SEL, long))objc_msgSend)(
        cocoa, sel_registerName("standardWindowButton:"), index);
    if (button && !((bool (*)(id, SEL))objc_msgSend)(button, sel_registerName("isHidden"))) {
      CGRect bounds = logseq_get_rect(button, "bounds");
      CGRect frame = logseq_rect_to_window(button, bounds);
      if (location.x >= CGRectGetMinX(frame) && location.y >= CGRectGetMinY(frame) &&
          location.x < CGRectGetMaxX(frame) && location.y < CGRectGetMaxY(frame))
        return false;
    }
  }
  int height;
  SDL_GetWindowSize(window, NULL, &height);
  const SDL_Point point = {(int)floor(location.x), (int)floor(height - location.y)};
  return logseq_hit_test(window, &point, state) == SDL_HITTEST_DRAGGABLE;
}

static void logseq_cancel_titlebar_drag(LogseqWindowState *state) {
  if (state->titlebar_down) {
    ((void (*)(id, SEL))objc_msgSend)((id)state->titlebar_down, sel_registerName("release"));
    state->titlebar_down = NULL;
  }
}

static bool logseq_titlebar_drag_ready(LogseqWindowState *state, id event) {
  typedef struct { double x, y; } point_t;
  point_t location = ((point_t (*)(id, SEL))objc_msgSend)(event, sel_registerName("locationInWindow"));
  const double threshold = 4.0;
  double dx = location.x - state->titlebar_down_x;
  double dy = location.y - state->titlebar_down_y;
  return dx*dx + dy*dy >= threshold*threshold;
}

static void logseq_note_webview_press(SDL_Window *window, id cocoa, id event) {
  Class webview = objc_getClass("WKWebView");
  if (!webview) return;
  id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  id content = send(cocoa, sel_registerName("contentView"));
  CGPoint point = ((CGPoint (*)(id, SEL))objc_msgSend)(
      event, sel_registerName("locationInWindow"));
  id parent = send(content, sel_registerName("superview"));
  if (parent) {
    point = ((CGPoint (*)(id, SEL, CGPoint, id))objc_msgSend)(
        parent, sel_registerName("convertPoint:fromView:"), point, nil);
  }
  id hit = ((id (*)(id, SEL, CGPoint))objc_msgSend)(
      content, sel_registerName("hitTest:"), point);
  for (id view = hit; view; view = send(view, sel_registerName("superview"))) {
    if (((BOOL (*)(id, SEL, Class))objc_msgSend)(
        view, sel_registerName("isKindOfClass:"), webview)) {
      LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
      int height;
      SDL_GetWindowSize(window, NULL, &height);
      state->webview_x = point.x;
      state->webview_y = height - point.y;
      /* AppKit owns this press. Queue only a notification, in order
         with any title keystrokes SDL has already received. */
      SDL_Event notice = {0};
      notice.type = SDL_EVENT_USER;
      notice.user.windowID = SDL_GetWindowID(window);
      notice.user.code = 0x4c535750; /* LSWP: webview press */
      SDL_PushEvent(&notice);
      return;
    }
  }
}

void *logseq_pane_window(int window_id) {
  return logseq_cocoa_window(SDL_GetWindowFromID(window_id));
}

extern void logseq_install_pane_drop(void *window, int window_id, Class cls);
static IMP logseq_window_send_event_parent;
static void logseq_window_send_event(id self, SEL selector, id event) {
  long type = ((long (*)(id, SEL))objc_msgSend)(event, sel_registerName("type"));
  if (type == 1 || type == 2 || type == 6 /* left mouse down/up/drag */) {
    int count = 0;
    SDL_Window **windows = SDL_GetWindows(&count);
    SDL_Window *window = NULL;
    for (int i = 0; i < count; i++) {
      if ((id)logseq_cocoa_window(windows[i]) == self) {
        window = windows[i];
        break;
      }
    }
    SDL_free(windows);
    if (window) {
      if (type == 1) {
        LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
        if (state) logseq_cancel_titlebar_drag(state);
        if (state && logseq_titlebar_press(window, event)) {
          typedef struct { double x, y; } point_t;
          point_t location = ((point_t (*)(id, SEL))objc_msgSend)(event, sel_registerName("locationInWindow"));
          state->titlebar_down = ((id (*)(id, SEL))objc_msgSend)(event, sel_registerName("retain"));
          state->titlebar_down_x = location.x;
          state->titlebar_down_y = location.y;
          return;
        }
        if (state) logseq_note_webview_press(window, self, event);
      } else {
        LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
        if (state && state->titlebar_down) {
          if (type == 2) logseq_cancel_titlebar_drag(state);
          else if (logseq_titlebar_drag_ready(state, event)) {
            /* Hand the original press to the Window Server only after real
               motion. A stationary press must not initiate a native drag. */
            id down = (id)state->titlebar_down;
            state->titlebar_down = NULL;
            ((void (*)(id, SEL, id))objc_msgSend)(
                self, sel_registerName("performWindowDragWithEvent:"), down);
            ((void (*)(id, SEL))objc_msgSend)(down, sel_registerName("release"));
          }
          return;
        }
      }
    }
  }
  ((void (*)(id, SEL, id))logseq_window_send_event_parent)(self, selector, event);
}

static void logseq_install_window_dragging(SDL_Window *window) {
  id cocoa = (id)logseq_cocoa_window(window);
  if (!cocoa) caml_failwith("Native titlebar requires a Cocoa window");
  if (!logseq_window_send_event_parent) {
    /* SDL registers KVO observers on its window. Preserve that instance's
       runtime class and observer bookkeeping when installing the route. */
    Class cls = objc_getClass("SDL3Window");
    SEL selector = sel_registerName("sendEvent:");
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) caml_failwith("SDL Cocoa window event routing is unavailable");
    logseq_window_send_event_parent = method_getImplementation(method);
    class_replaceMethod(cls, selector, (IMP)logseq_window_send_event,
                        method_getTypeEncoding(method));
  }
  ((void (*)(id, SEL, int))objc_msgSend)(
      cocoa, sel_registerName("setMovableByWindowBackground:"), 0);
  logseq_install_pane_drop(cocoa, SDL_GetWindowID(window), objc_getClass("SDL3Window"));
  /* Window Server can begin native titlebar tracking before sendEvent:.
     Opt out before the gesture; only our explicit drag handoff may move it. */
  ((void (*)(id, SEL, int))objc_msgSend)(cocoa, sel_registerName("setMovable:"), 0);
}

static id logseq_test_mouse_event(SDL_Window *window, unsigned long type, double x, double y) {
  id cocoa = (id)logseq_cocoa_window(window);
  int height;
  SDL_GetWindowSize(window, NULL, &height);
  typedef struct { double x, y; } point_t;
  point_t point = {x, height - y};
  long number = ((long (*)(id, SEL))objc_msgSend)(cocoa, sel_registerName("windowNumber"));
  id event = ((id (*)(Class, SEL, unsigned long, point_t, unsigned long,
      double, long, id, long, long, float))objc_msgSend)(objc_getClass("NSEvent"),
      sel_registerName("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
      type, point, 0UL, 0., number, nil, 1L, 1L, 1.f);
  return event;
}

CAMLprim value logseq_native_test_titlebar_press(value id_v, value x_v, value y_v) {
  CAMLparam3(id_v, x_v, y_v);
  CAMLlocal1(result);
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  id cocoa = (id)logseq_cocoa_window(window);
  if (!cocoa) caml_invalid_argument("Titlebar test requires a Cocoa window");
  id event = logseq_test_mouse_event(window, 1UL, Double_val(x_v), Double_val(y_v));
  ((void (*)(id, SEL, int))objc_msgSend)(
      cocoa, sel_registerName("setMovableByWindowBackground:"), 1);
  bool draggable = logseq_titlebar_press(window, event);
  bool background = ((bool (*)(id, SEL))objc_msgSend)(
      cocoa, sel_registerName("isMovableByWindowBackground"));
  result = caml_alloc_tuple(2);
  Store_field(result, 0, Val_bool(draggable));
  Store_field(result, 1, Val_bool(background));
  CAMLreturn(result);
}

CAMLprim value logseq_native_test_control_gesture(value id_v, value x_v, value y_v) {
  CAMLparam3(id_v, x_v, y_v);
  CAMLlocal1(result);
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  id cocoa = (id)logseq_cocoa_window(window);
  if (!cocoa) caml_invalid_argument("Control gesture test requires a Cocoa window");
  bool before = ((bool (*)(id, SEL))objc_msgSend)(cocoa, sel_registerName("isMovable"));
  id down = logseq_test_mouse_event(window, 1UL, Double_val(x_v), Double_val(y_v));
  id up = logseq_test_mouse_event(window, 2UL, Double_val(x_v), Double_val(y_v));
  ((void (*)(id, SEL, id))objc_msgSend)(cocoa, sel_registerName("sendEvent:"), down);
  bool during = ((bool (*)(id, SEL))objc_msgSend)(cocoa, sel_registerName("isMovable"));
  ((void (*)(id, SEL, id))objc_msgSend)(cocoa, sel_registerName("sendEvent:"), up);
  bool after = ((bool (*)(id, SEL))objc_msgSend)(cocoa, sel_registerName("isMovable"));
  result = caml_alloc_tuple(2);
  Store_field(result, 0, Val_bool(!during));
  Store_field(result, 1, Val_bool(after == before));
  CAMLreturn(result);
}

CAMLprim value logseq_native_test_titlebar_click(value id_v) {
  CAMLparam1(id_v); CAMLlocal1(result);
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  id cocoa = (id)logseq_cocoa_window(window);
  if (!cocoa) caml_invalid_argument("Titlebar click test requires a Cocoa window");
  CGRect before = logseq_get_rect(cocoa, "frame");
  bool automatic_drag_disabled = !((bool (*)(id, SEL))objc_msgSend)(cocoa, sel_registerName("isMovable"));
  SEL send = sel_registerName("sendEvent:");
  ((void (*)(id, SEL, id))objc_msgSend)(cocoa, send, logseq_test_mouse_event(window, 1UL, 200., 20.));
  LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
  CGRect pressed = logseq_get_rect(cocoa, "frame");
  bool waiting = automatic_drag_disabled && state->titlebar_down != NULL;
  ((void (*)(id, SEL, id))objc_msgSend)(cocoa, send, logseq_test_mouse_event(window, 6UL, 201., 21.));
  CGRect moved = logseq_get_rect(cocoa, "frame");
  bool small_motion = state->titlebar_down != NULL;
  bool ready = logseq_titlebar_drag_ready(state, logseq_test_mouse_event(window, 6UL, 204., 20.));
  ((void (*)(id, SEL, id))objc_msgSend)(cocoa, send, logseq_test_mouse_event(window, 2UL, 201., 21.));
  result = caml_alloc_tuple(3);
  Store_field(result, 0, Val_bool(waiting && CGPointEqualToPoint(pressed.origin, before.origin)));
  Store_field(result, 1, Val_bool(small_motion && CGPointEqualToPoint(moved.origin, before.origin)));
  Store_field(result, 2, Val_bool(ready && state->titlebar_down == NULL));
  CAMLreturn(result);
}

enum {
  logseq_window_titled = 1UL << 0,
  logseq_window_full_size_content = 1UL << 15,
};

static char logseq_titlebar_key;
static char logseq_windowed_frame_key;
static IMP logseq_set_style_mask_parent;

static void logseq_remember_windowed_frame(id window, SEL selector, id note) {
  (void)selector;
  (void)note;
  CGRect frame = logseq_get_rect(window, "frame");
  id saved = ((id (*)(Class, SEL, CGRect))objc_msgSend)(
      objc_getClass("NSValue"), sel_registerName("valueWithRect:"), frame);
  objc_setAssociatedObject(window, &logseq_windowed_frame_key, saved, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void logseq_restore_windowed_frame(id window, SEL selector, id saved) {
  (void)selector;
  if (saved != objc_getAssociatedObject(window, &logseq_windowed_frame_key)) return;
  objc_setAssociatedObject(window, &logseq_windowed_frame_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  CGRect before = logseq_get_rect(saved, "rectValue");
  CGRect current = logseq_get_rect(window, "frame");
  CGRect layout = logseq_get_rect(window, "contentLayoutRect");
  double titlebar = current.size.height - CGRectGetMaxY(layout);
  /* AppKit can add or subtract a titlebar from the restored frame
     while leaving its origin and width intact. Preserve other
     geometry changes such as a pending SDL move or resize. */
  if (CGPointEqualToPoint(before.origin, current.origin)
      && before.size.width == current.size.width
      && titlebar > 0.0
      && fabs(fabs(before.size.height - current.size.height) - titlebar) < 1.0) {
    ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(
        window, sel_registerName("setFrame:display:"), before, YES);
  }
}

static void logseq_schedule_windowed_frame_restore(id window, SEL selector, id note) {
  (void)selector;
  (void)note;
  id saved = objc_getAssociatedObject(window, &logseq_windowed_frame_key);
  if (saved == nil) return;
  /* Let SDL finish applying its windowed style and pending frame first. */
  ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(
      window, sel_registerName("performSelector:withObject:afterDelay:"),
      sel_registerName("logseqRestoreWindowedFrame:"), saved, 0.0);
}

static void logseq_set_style_mask(id window, SEL selector, unsigned long mask) {
  /* SDL replaces the entire mask on fullscreen entry and exit. Keep
     full-size content in the same style change so AppKit converts the
     restored window frame using the correct titlebar geometry. */
  if ((mask & logseq_window_titled) && objc_getAssociatedObject(window, &logseq_titlebar_key))
    mask |= logseq_window_full_size_content;
  ((void (*)(id, SEL, unsigned long))logseq_set_style_mask_parent)(window, selector, mask);
}

/* Blend the app header into the title bar: content covers the full
   window and the title bar becomes transparent and untitled, like
   Electron's `titleBarStyle: hiddenInset`. The app's .cp__header row
   renders where the title bar sits; the traffic-light buttons overlay
   its left edge (the view reserves ~76px for them). */
CAMLprim void logseq_native_titlebar_blend(void) {
  Class nswin = objc_getClass("SDL3Window");
  Class cls = objc_getClass("NSApplication");
  if (nswin == Nil || cls == Nil) return;
  SEL set_style_mask = sel_registerName("setStyleMask:");
  if (!logseq_set_style_mask_parent) {
    Method method = class_getInstanceMethod(nswin, set_style_mask);
    if (!method) caml_failwith("SDL Cocoa window style is unavailable");
    logseq_set_style_mask_parent = method_getImplementation(method);
    class_replaceMethod(nswin, set_style_mask, (IMP)logseq_set_style_mask,
                        method_getTypeEncoding(method));
    class_addMethod(nswin, sel_registerName("logseqRememberWindowedFrame:"),
                    (IMP)logseq_remember_windowed_frame, "v@:@");
    class_addMethod(nswin, sel_registerName("logseqScheduleWindowedFrameRestore:"),
                    (IMP)logseq_schedule_windowed_frame_restore, "v@:@");
    class_addMethod(nswin, sel_registerName("logseqRestoreWindowedFrame:"),
                    (IMP)logseq_restore_windowed_frame, "v@:@");
  }
  SEL shared = sel_registerName("sharedApplication");
  id app = ((id (*)(Class, SEL))objc_msgSend)(cls, shared);
  if (app == nil) return;
  id windows =
      ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
  if (windows == nil) return;
  unsigned long count =
      ((unsigned long (*)(id, SEL))objc_msgSend)(
          windows, sel_registerName("count"));
  for (unsigned long i = 0; i < count; i++) {
    id w = ((id (*)(id, SEL, unsigned long))objc_msgSend)(
        windows, sel_registerName("objectAtIndex:"), i);
    if (!((BOOL (*)(id, SEL, Class))objc_msgSend)(
            w, sel_registerName("isKindOfClass:"), nswin)) continue;
    unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(
        w, sel_registerName("styleMask"));
    if (!(mask & logseq_window_titled)) continue;
    if (!objc_getAssociatedObject(w, &logseq_titlebar_key)) {
      objc_setAssociatedObject(w, &logseq_titlebar_key, w, OBJC_ASSOCIATION_ASSIGN);
      id center = ((id (*)(Class, SEL))objc_msgSend)(
          objc_getClass("NSNotificationCenter"), sel_registerName("defaultCenter"));
      void (*observe)(id, SEL, id, SEL, id, id) =
          (void (*)(id, SEL, id, SEL, id, id))objc_msgSend;
      SEL add = sel_registerName("addObserver:selector:name:object:");
      observe(center, add, w, sel_registerName("logseqRememberWindowedFrame:"),
              (id)CFSTR("NSWindowWillEnterFullScreenNotification"), w);
      observe(center, add, w, sel_registerName("logseqScheduleWindowedFrameRestore:"),
              (id)CFSTR("NSWindowDidExitFullScreenNotification"), w);
    }
    if (!(mask & logseq_window_full_size_content)) {
      id content = ((id (*)(id, SEL))objc_msgSend)(w, sel_registerName("contentView"));
      id responder = ((id (*)(id, SEL))objc_msgSend)(content, sel_registerName("nextResponder"));
      ((void (*)(id, SEL, unsigned long))objc_msgSend)(
          w, set_style_mask, mask | logseq_window_full_size_content);
      /* AppKit rewrites the responder chain when the style mask changes. */
      ((void (*)(id, SEL, id))objc_msgSend)(
          content, sel_registerName("setNextResponder:"), responder);
    }
    ((void (*)(id, SEL, int))objc_msgSend)(
        w, sel_registerName("setTitlebarAppearsTransparent:"), 1);
    ((void (*)(id, SEL, long))objc_msgSend)(
        w, sel_registerName("setTitleVisibility:"),
        1L /* NSWindowTitleHidden */);
    ((void (*)(id, SEL, int))objc_msgSend)(
        w, sel_registerName("setMovableByWindowBackground:"), 0);
    ((void (*)(id, SEL, int))objc_msgSend)(w, sel_registerName("setMovable:"), 0);
  }
}

/* Live-resize paints swap the metal layer's drawable every frame;
   Core Animation's implicit crossfade/geometry animations then blend
   consecutive sizes into a doubled ghost. Disable implicit actions on
   every CAMetalLayer under the content view so frames swap atomically. */
CAMLprim void logseq_native_metal_noanim(value id_v) {
  if (!logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)))) return;
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  id content = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  if (content == nil) return;
  Class metal = objc_getClass("CAMetalLayer");
  Class dict_cls = objc_getClass("NSDictionary");
  Class null_cls = objc_getClass("NSNull");
  if (metal == Nil || dict_cls == Nil || null_cls == Nil) return;
  id nul = ((id (*)(Class, SEL))objc_msgSend)(null_cls, sel_registerName("null"));
  id keys[5] = {NULL}, vals[5] = {NULL};
  const char *names[5] = {"contents", "drawableSize", "frame", "bounds", "position"};
  for (int i = 0; i < 5; i++) {
    keys[i] = ((id (*)(id, SEL, const char *))objc_msgSend)(
        (id)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), names[i]);
    vals[i] = nul;
  }
  typedef struct { id *isa; } *objs;
  id actions = ((id (*)(Class, SEL, objs, objs, unsigned long))objc_msgSend)(
      dict_cls, sel_registerName("dictionaryWithObjects:forKeys:count:"),
      (objs)vals, (objs)keys, 5UL);
  id subviews = ((id (*)(id, SEL))objc_msgSend)(content, sel_registerName("subviews"));
  unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(subviews, sel_registerName("count"));
  for (unsigned long i = 0; i < n; i++) {
    id v = ((id (*)(id, SEL, unsigned long))objc_msgSend)(
        subviews, sel_registerName("objectAtIndex:"), i);
    id layer = ((id (*)(id, SEL))objc_msgSend)(v, sel_registerName("layer"));
    if (layer == nil) continue;
    int is_metal = ((int (*)(id, SEL, Class))objc_msgSend)(
        layer, sel_registerName("isKindOfClass:"), metal);
    if (is_metal)
      ((void (*)(id, SEL, id))objc_msgSend)(layer, sel_registerName("setActions:"), actions);
  }
}

/* Match the header center and use the same inset above and left of Close. */
static double logseq_window_buttons_right(id window, id content,
                                          double header_height, bool align) {
  CGRect bounds = logseq_get_rect(content, "bounds");
  bool flipped = ((bool (*)(id, SEL))objc_msgSend)(
      content, sel_registerName("isFlipped"));
  CGPoint header_center =
      CGPointMake(CGRectGetMinX(bounds),
                  flipped ? CGRectGetMinY(bounds) + header_height / 2.
                          : CGRectGetMaxY(bounds) - header_height / 2.);
  CGPoint (*convert)(id, SEL, CGPoint, id) =
      (CGPoint (*)(id, SEL, CGPoint, id))objc_msgSend;
  double dx = 0., right = 0.;
  for (long index = 0; index < 3; index++) {
    id button = ((id (*)(id, SEL, long))objc_msgSend)(
        window, sel_registerName("standardWindowButton:"), index);
    id parent = ((id (*)(id, SEL))objc_msgSend)(
        button, sel_registerName("superview"));
    if (parent == nil || ((bool (*)(id, SEL))objc_msgSend)(
                            button, sel_registerName("isHidden"))) continue;
    CGRect frame = logseq_get_rect(button, "frame");
    if (align) {
      CGPoint center = convert(parent, sel_registerName("convertPoint:fromView:"),
                               header_center, content);
      if (index == 0)
        dx = center.x + (header_height - CGRectGetHeight(frame)) / 2.
             - CGRectGetMinX(frame);
      double dy = center.y - CGRectGetMidY(frame);
      if (fabs(dx) > 0.01 || fabs(dy) > 0.01) {
        frame.origin.x += dx;
        frame.origin.y += dy;
        ((void (*)(id, SEL, CGPoint))objc_msgSend)(
            button, sel_registerName("setFrameOrigin:"), frame.origin);
      }
    }
    CGPoint edge = convert(content, sel_registerName("convertPoint:fromView:"),
                           CGPointMake(CGRectGetMaxX(frame), CGRectGetMidY(frame)),
                           parent);
    right = fmax(right, edge.x - CGRectGetMinX(bounds));
  }
  return right;
}

CAMLprim value logseq_native_titlebar_insets(value id_v, value header_height_v) {
  CAMLparam2(id_v, header_height_v);
  CAMLlocal1(out);
  const double header_h = Int_val(header_height_v);
  const double button_size = 14.0;
  const double button_gap = 6.0;
  const double after_gap = 8.0;
  double height = header_h, left = (header_h - button_size) / 2.
                                   + 3.0 * button_size + 2.0 * button_gap + after_gap,
         right = 0.0;
  SDL_Window *sdl = SDL_GetWindowFromID(Int_val(id_v));
  if (logseq_cocoa_window(sdl)) {
    id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
    id content = ((id (*)(id, SEL))objc_msgSend)(
        window, sel_registerName("contentView"));
    if (content != nil) {
      unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(
          window, sel_registerName("styleMask"));
      bool fullscreen = mask & (1L << 14) /* NSWindowStyleMaskFullScreen */;
      double edge = logseq_window_buttons_right(window, content, header_h, !fullscreen);
      if (edge > 20.0 && edge < 200.0)
        left = floor(edge + after_gap + 0.5);
      else if (fullscreen)
        left = 0.;
      CGRect window_frame = logseq_get_rect(window, "frame");
      /* SDL3View lacks -[NSView contentLayoutRect]; the window-level
         accessor answers the same rect. Values read mid-layout are
         transient — clamp and quantize so the emitted inset never
         oscillates during live-resize. */
      CGRect layout = logseq_get_rect(window, "contentLayoutRect");
      double chrome = window_frame.size.height - CGRectGetMaxY(layout);
      if (chrome > 20.0 && chrome < 200.0)
        height = floor(chrome + 0.5);
    }
  }
  out = caml_alloc_tuple(3);
  Store_field(out, 0, caml_copy_double(height));
  Store_field(out, 1, caml_copy_double(left));
  Store_field(out, 2, caml_copy_double(right));
  CAMLreturn(out);
}

CAMLprim value logseq_native_input_chain(value id_v) {
  if (!logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v))))
    caml_failwith(SDL_GetError());
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  id listener = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("delegate"));
  id content = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  id next = ((id (*)(id, SEL))objc_msgSend)(content, sel_registerName("nextResponder"));
  id window_next = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("nextResponder"));
  return Val_bool(next == listener && window_next == listener);
}
CAMLprim value logseq_native_window_opaque(value id_v) {
  if (!logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)))) caml_failwith(SDL_GetError());
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  return Val_bool(((int (*)(id, SEL))objc_msgSend)(window, sel_registerName("isOpaque")));
}

CAMLprim value logseq_native_has_sidebar_material(value id_v) {
  if (!logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)))) caml_failwith(SDL_GetError());
  Class material = objc_getClass("LogseqSidebarMaterial");
  if (material == Nil) return Val_false;
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
  id content = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  id frame = ((id (*)(id, SEL))objc_msgSend)(content, sel_registerName("superview"));
  id children = ((id (*)(id, SEL))objc_msgSend)(frame, sel_registerName("subviews"));
  unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(children, sel_registerName("count"));
  for (unsigned long index = 0; index < count; index++) {
    id view = ((id (*)(id, SEL, unsigned long))objc_msgSend)(children, sel_registerName("objectAtIndex:"), index);
    if (((int (*)(id, SEL, Class))objc_msgSend)(view, sel_registerName("isKindOfClass:"), material)) return Val_true;
  }
  return Val_false;
}
/* Register every font file in a directory with CoreText so Lui_text's
   named-family lookup (CTFontDescriptorCreateMatchingFontDescriptor)
   resolves them. The app ships Inter as TTFs; without registration the
   system has no "Inter" family and every glyph falls back to the system
   font, breaking parity with the web build.

   CoreText/CoreFoundation are already loaded into the process (lui_text
   links them), so resolve the entry points lazily instead of growing
   the link surface. */
#include <dlfcn.h>
#include <dirent.h>
#include <string.h>

CAMLprim void logseq_native_register_fonts(value dir_v) {
  CAMLparam1(dir_v);
  const char *dir = String_val(dir_v);
  /* CFURLCreateFromFileSystemRepresentation(allocator, buffer,
     bufLen, isDirectory) */
  typedef void *(*url_create_fn)(const void *, const unsigned char *,
                                 long, int);
  typedef unsigned char (*register_fn)(void *, long, void **);
  static url_create_fn url_create = NULL;
  static register_fn reg = NULL;
  static int looked_up = 0;
  if (!looked_up) {
    looked_up = 1;
    url_create = (url_create_fn)dlsym(
        RTLD_DEFAULT, "CFURLCreateFromFileSystemRepresentation");
    reg = (register_fn)dlsym(RTLD_DEFAULT,
                             "CTFontManagerRegisterFontsForURL");
  }
  if (url_create == NULL || reg == NULL) CAMLreturn0;
  DIR *d = opendir(dir);
  if (d == NULL) CAMLreturn0;
  struct dirent *ent;
  char path[4096];
  while ((ent = readdir(d)) != NULL) {
    const char *name = ent->d_name;
    size_t n = strlen(name);
    int ok_ext = n > 4 && (strcmp(name + n - 4, ".ttf") == 0 ||
                           strcmp(name + n - 4, ".otf") == 0 ||
                           strcmp(name + n - 4, ".ttc") == 0);
    if (!ok_ext) continue;
    int len = snprintf(path, sizeof path, "%s/%s", dir, name);
    if (len <= 0 || (size_t)len >= sizeof path) continue;
    void *url = url_create(NULL /* kCFAllocatorDefault */,
                           (const unsigned char *)path,
                           (long)strlen(path), 0 /* not a directory */);
    if (url == NULL) continue;
    reg(url, 1L /* kCTFontManagerScopeProcess */, NULL);
    typedef void (*release_fn)(void *);
    release_fn release = (release_fn)dlsym(RTLD_DEFAULT, "CFRelease");
    if (release != NULL) release(url);
  }
  closedir(d);
  CAMLreturn0;
}

/* Per-file registration for portable theme packages. Unlike the built-in
   font directory these files come and go with the active theme
   generation, so the unregister entry point is part of the contract:
   switching themes must not leave the previous generation's families
   resolvable. Registration is process-scoped on both sides; already
   shaped CTFonts stay valid through their own references. */
typedef void *(*ls_url_create_fn)(const void *, const unsigned char *, long, int);
typedef unsigned char (*ls_font_op_fn)(void *, long, void **);

static int ls_font_url(const char *path, void **out) {
  static ls_url_create_fn url_create = NULL;
  static int looked_up = 0;
  if (!looked_up) {
    looked_up = 1;
    url_create = (ls_url_create_fn)dlsym(
        RTLD_DEFAULT, "CFURLCreateFromFileSystemRepresentation");
  }
  if (url_create == NULL) return 0;
  void *url = url_create(NULL, (const unsigned char *)path,
                         (long)strlen(path), 0);
  if (url == NULL) return 0;
  *out = url;
  return 1;
}

static void ls_font_file_op(value path_v, const char *symbol) {
  const char *path = String_val(path_v);
  ls_font_op_fn op = (ls_font_op_fn)dlsym(RTLD_DEFAULT, symbol);
  if (op == NULL) return;
  void *url = NULL;
  if (!ls_font_url(path, &url)) return;
  op(url, 1L /* kCTFontManagerScopeProcess */, NULL);
  typedef void (*release_fn)(void *);
  release_fn release = (release_fn)dlsym(RTLD_DEFAULT, "CFRelease");
  if (release != NULL) release(url);
}

CAMLprim void logseq_native_register_font_file(value path_v) {
  CAMLparam1(path_v);
  ls_font_file_op(path_v, "CTFontManagerRegisterFontsForURL");
  CAMLreturn0;
}

CAMLprim void logseq_native_unregister_font_file(value path_v) {
  CAMLparam1(path_v);
  ls_font_file_op(path_v, "CTFontManagerUnregisterFontsForURL");
  CAMLreturn0;
}

/* AppKit rects are passed/returned by value; the ABI shape is two
   point/size structs of doubles. Declared locally so this file stays
   plain C — Foundation headers require an Objective-C translation
   unit. */
typedef struct {
  double x, y, w, h;
} ls_nsrect;

typedef struct { double x,y; } LogseqPoint;
static id logseq_software_hit_test(id view, SEL selector, LogseqPoint point) {
  (void)view; (void)selector; (void)point;
  return nil;
}

static int menu_dark = 0;
CAMLprim value logseq_native_menu_theme(value dark) {
  menu_dark = Bool_val(dark);
  return Val_unit;
}

/* Immutable IOSurface bands go directly to the window compositor. The
   renderer can reuse its staging pixels as soon as the copy completes. */
typedef struct {
  IOSurfaceRef images[2];
  CGColorRef backgrounds[3];
  id layers[5];
  int edges[6];
  uint32_t pixels[3], image_pixels[2];
  bool ready, changed;
} LogseqSoftwareBand;

typedef struct {
  id view;
  LogseqSoftwareBand *bands;
  id overlays[2]; /* drag sheet, folded tab */
  intnat overlay_keys[2];
  IOSurfaceRef overlay_images[2];
  int w, h, rows, count, phase, first;
  bool moved;
  double scale_x, scale_y;
  size_t owned_bytes;
} LogseqSoftwareSurface;

static const char *logseq_software_key = "logseq-native-software-surface";

static SDL_Window *logseq_software_window(value id_v) {
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  if (!window) caml_invalid_argument("Software presentation requires a live window");
  return window;
}

static int logseq_software_flipped(id view, SEL selector) {
  (void)view; (void)selector;
  return 1;
}

static int logseq_software_opaque(id view, SEL selector) {
  (void)selector;
  id window = ((id (*)(id, SEL))objc_msgSend)(view, sel_registerName("window"));
  return ((int (*)(id, SEL))objc_msgSend)(window, sel_registerName("isOpaque"));
}

static void logseq_software_update(id view, SEL selector) {
  (void)view; (void)selector;
}

static Class logseq_software_class(void) {
  Class cls = objc_getClass("LogseqSoftwareView");
  if (!cls) {
    cls = objc_allocateClassPair(objc_getClass("NSView"), "LogseqSoftwareView", 0);
    class_addMethod(cls, sel_registerName("isFlipped"), (IMP)logseq_software_flipped, "B@:");
    class_addMethod(cls, sel_registerName("wantsUpdateLayer"), (IMP)logseq_software_flipped, "B@:");
    class_addMethod(cls, sel_registerName("updateLayer"), (IMP)logseq_software_update, "v@:");
    class_addMethod(cls, sel_registerName("isOpaque"), (IMP)logseq_software_opaque, "B@:");
    class_addMethod(cls, sel_registerName("hitTest:"), (IMP)logseq_software_hit_test,
                    "@@:{CGPoint=dd}");
    objc_registerClassPair(cls);
  }
  return cls;
}

static void logseq_software_drop_images(LogseqSoftwareSurface *surface, LogseqSoftwareBand *band) {
  for (int i=0; i<2; i++) if (band->images[i]) {
    surface->owned_bytes -= IOSurfaceGetAllocSize(band->images[i]);
    CFRelease(band->images[i]);
  }
  for (int i=0; i<3; i++) if (band->backgrounds[i])
    CGColorRelease(band->backgrounds[i]);
}

static void logseq_software_remove_overlay(LogseqSoftwareSurface *surface, int i) {
  if (surface->overlays[i]) {
    ((void (*)(id, SEL))objc_msgSend)(surface->overlays[i], sel_registerName("removeFromSuperlayer"));
    surface->overlays[i] = nil;
  }
  if (surface->overlay_images[i]) {
    surface->owned_bytes -= IOSurfaceGetAllocSize(surface->overlay_images[i]);
    CFRelease(surface->overlay_images[i]);
    surface->overlay_images[i] = NULL;
  }
}

static void logseq_software_clear(LogseqSoftwareSurface *surface) {
  for (int i = 0; i < 2; i++) logseq_software_remove_overlay(surface, i);
  for (int i=0; i<surface->count; i++) {
    LogseqSoftwareBand *band = &surface->bands[i];
    for (int part=0; part<5; part++)
      ((void (*)(id, SEL))objc_msgSend)(band->layers[part], sel_registerName("removeFromSuperlayer"));
    logseq_software_drop_images(surface, band);
  }
  free(surface->bands);
  surface->bands = NULL;
  surface->count = 0; surface->owned_bytes = 0;
}

static IOSurfaceRef logseq_software_band(int w, int h) {
  CFMutableDictionaryRef properties = CFDictionaryCreateMutable(NULL, 0,
      &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFStringRef keys[] = {kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement,
                       kIOSurfaceBytesPerRow, kIOSurfacePixelFormat};
  int64_t values[] = {w, h, 4, IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)w*4),
                     0x42475241};
  for (int i=0; i<5; i++) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &values[i]);
    CFDictionarySetValue(properties, keys[i], number);
    CFRelease(number);
  }
  IOSurfaceRef image = IOSurfaceCreate(properties);
  CFRelease(properties);
  if (!image) caml_failwith("Cannot create software IOSurface band");
  return image;
}

static uint32_t logseq_software_pixel(const unsigned char *source) {
  uint32_t pixel;
  memcpy(&pixel, source, sizeof(pixel));
  return pixel;
}

static bool logseq_software_image_matches(IOSurfaceRef image, uint32_t first_pixel, int w, int h,
                                          const unsigned char *source, size_t stride) {
  if (!image || first_pixel != logseq_software_pixel(source)
      || IOSurfaceGetWidth(image) != (size_t)w || IOSurfaceGetHeight(image) != (size_t)h)
    return false;
  if (IOSurfaceLock(image, kIOSurfaceLockReadOnly, NULL))
    caml_failwith("Cannot compare software IOSurface band");
  const unsigned char *pixels = IOSurfaceGetBaseAddress(image);
  size_t row_bytes = IOSurfaceGetBytesPerRow(image);
  bool equal = true;
  for (int y=0; y<h && equal; y++)
    equal = memcmp(source + stride*y, pixels + row_bytes*y, (size_t)w*4) == 0;
  if (IOSurfaceUnlock(image, kIOSurfaceLockReadOnly, NULL))
    caml_failwith("Cannot finish comparing software IOSurface band");
  return equal;
}

static IOSurfaceRef logseq_software_image(IOSurfaceRef previous, uint32_t first_pixel, int w, int h,
                                         const unsigned char *source, size_t stride) {
  /* A dirty band can still contain an unchanged immutable image span. */
  if (logseq_software_image_matches(previous, first_pixel, w, h, source, stride)) {
    CFRetain(previous);
    return previous;
  }
  IOSurfaceRef image = logseq_software_band(w, h);
  if (IOSurfaceLock(image, 0, NULL)) {
    CFRelease(image);
    caml_failwith("Cannot lock software IOSurface band");
  }
  unsigned char *destination = IOSurfaceGetBaseAddress(image);
  size_t row_bytes = IOSurfaceGetBytesPerRow(image);
  for (int y=0; y<h; y++)
    memcpy(destination + row_bytes*y, source + stride*y, (size_t)w*4);
  if (IOSurfaceUnlock(image, 0, NULL)) {
    CFRelease(image);
    caml_failwith("Cannot unlock software IOSurface band");
  }
  return image;
}

static size_t logseq_software_image_size(int w, int h) {
  if (!w) return 0;
  size_t row_bytes = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)w*4);
  size_t bytes = IOSurfaceAlignProperty(kIOSurfaceAllocSize, row_bytes*h);
  size_t page = (size_t)getpagesize();
  return (bytes+page-1)/page*page;
}

/* Raster pixels are premultiplied BGRA; layer colors use straight RGBA. */
static CGColorRef logseq_software_color(uint32_t pixel) {
  const unsigned char *channels = (const unsigned char *)&pixel;
  double alpha = channels[3];
  CGFloat values[] = {alpha ? channels[2]/alpha : 0., alpha ? channels[1]/alpha : 0.,
                      alpha ? channels[0]/alpha : 0., alpha/255.};
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  if (!space) caml_failwith("Cannot create software band color space");
  CGColorRef color = CGColorCreate(space, values);
  CGColorSpaceRelease(space);
  if (!color) caml_failwith("Cannot create software band color");
  return color;
}

static bool logseq_software_matches(LogseqSoftwareBand *band,
                                   const unsigned char *source, size_t stride, int h) {
  if (!band->ready) return false;
  /* Inspect images first: changed content usually rejects the band before
     its larger uniform margins need comparison. Existing surfaces stay immutable. */
  for (int part=0; part<2; part++) if (band->images[part]) {
    int left = band->edges[part*2+1], right = band->edges[part*2+2];
    if (!logseq_software_image_matches(band->images[part], band->image_pixels[part], right-left, h,
                                       source + (size_t)left*4, stride)) return false;
  }
  for (int part=0; part<5; part+=2) {
    int left = band->edges[part], right = band->edges[part+1];
    for (int x=left; x<right; x++)
      if (logseq_software_pixel(source + (size_t)x*4) != band->pixels[part/2]) return false;
    for (int y=1; y<h; y++)
      if (memcmp(source + stride*y + (size_t)left*4,
                 source + (size_t)left*4, (size_t)(right-left)*4)) return false;
  }
  return true;
}

CAMLprim value logseq_native_software_begin(value id_v, value dimensions) {
  CAMLparam2(id_v, dimensions);
  SDL_Window *window = logseq_software_window(id_v);
  int w = Int_val(Field(dimensions,0)), h = Int_val(Field(dimensions,1));
  int rows = Int_val(Field(dimensions,2));
  if (w <= 0 || h <= 0 || rows <= 0) caml_invalid_argument("Invalid software surface size");
  extern void *objc_autoreleasePoolPush(void);
  extern void objc_autoreleasePoolPop(void *);
  void *pool = objc_autoreleasePoolPush();
  LogseqSoftwareSurface *surface = logseq_get_window_data(window, logseq_software_key);
  if (!surface) {
      if (!logseq_cocoa_window(window)) caml_failwith(SDL_GetError());
    surface = calloc(1, sizeof(*surface));
    if (!surface) caml_raise_out_of_memory();
    id native_window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(id_v)));
    /* AppKit scales each IOSurface span independently during orderFront.
       Fractional edges expose seams between adjacent raster bands. */
    ((void (*)(id, SEL, long))objc_msgSend)(
        native_window, sel_registerName("setAnimationBehavior:"), 2L /* NSWindowAnimationBehaviorNone */);
    id content = ((id (*)(id, SEL))objc_msgSend)(native_window, sel_registerName("contentView"));
    CGRect bounds = logseq_get_rect(content, "bounds");
    id view = ((id (*)(Class, SEL))objc_msgSend)(logseq_software_class(), sel_registerName("alloc"));
    view = ((id (*)(id, SEL, CGRect))objc_msgSend)(view, sel_registerName("initWithFrame:"), bounds);
    ((void (*)(id, SEL, unsigned long))objc_msgSend)(view, sel_registerName("setAutoresizingMask:"), 2 | 16);
    id layer = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("CALayer"), sel_registerName("layer"));
    ((void (*)(id, SEL, id))objc_msgSend)(view, sel_registerName("setLayer:"), layer);
    ((void (*)(id, SEL, int))objc_msgSend)(view, sel_registerName("setWantsLayer:"), 1);
    ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("addSubview:"), view);
    surface->view = view;
    logseq_set_window_data(window, logseq_software_key, surface);
  }
  if (surface->w != w || surface->h != h || surface->rows != rows) {
    int count = (h + rows - 1) / rows;
    LogseqSoftwareBand *bands = calloc(count, sizeof(*bands));
    if (!bands) caml_raise_out_of_memory();
    /* Layer ordering during resize must also be free of implicit actions. */
    Class transaction = objc_getClass("CATransaction");
    ((void (*)(Class, SEL))objc_msgSend)(transaction, sel_registerName("begin"));
    ((void (*)(Class, SEL, int))objc_msgSend)(transaction, sel_registerName("setDisableActions:"), 1);
    logseq_software_clear(surface);
    surface->w = w; surface->h = h; surface->rows = rows;
    surface->count = count;
    surface->phase = surface->first = 0;
    surface->bands = bands;
    id root = ((id (*)(id, SEL))objc_msgSend)(surface->view, sel_registerName("layer"));
    for (int i=0; i<surface->count; i++) {
      for (int part=0; part<5; part++) {
        id layer = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("CALayer"), sel_registerName("layer"));
        ((void (*)(id, SEL, id))objc_msgSend)(root, sel_registerName("addSublayer:"), layer);
        surface->bands[i].layers[part] = layer;
      }
    }
    ((void (*)(Class, SEL))objc_msgSend)(transaction, sel_registerName("commit"));
  }
  objc_autoreleasePoolPop(pool);
  CAMLreturn(Val_unit);
}

/* Keep the interior bands aligned with the document. The two boundary
   bands absorb the fractional-band displacement without extra layers. */
static int logseq_band_top(const LogseqSoftwareSurface *surface, int index) {
  if (index == 0) return 0;
  if (index == surface->count) return surface->h;
  return index * surface->rows - surface->phase;
}

static LogseqSoftwareBand *logseq_band_at(LogseqSoftwareSurface *surface, int index) {
  return &surface->bands[(surface->first + index) % surface->count];
}

CAMLprim value logseq_native_software_shift(value id_v, value delta_v) {
  CAMLparam2(id_v, delta_v);
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  int delta = Int_val(delta_v);
  /* Window maintenance can repaint between wheel events. Keep the
     document-aligned band origins until the next shift or resize. */
  if (!delta) CAMLreturn(Val_int(surface->phase));
  int offset = delta > -surface->h && delta < surface->h
    ? surface->phase + delta : 0;
  int rows = surface->rows, count = surface->count;
  int phase = (offset % rows + rows) % rows;
  int shift = (offset - phase) / rows;
  surface->first = (surface->first + shift + count) % count;
  surface->phase = phase;
  surface->moved = true;
  CAMLreturn(Val_int(phase));
}

CAMLprim value logseq_native_software_tile(value id_v, value band_v) {
  CAMLparam2(id_v, band_v);
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  int y0 = Int_val(Field(band_v,0)), h = Int_val(Field(band_v,1));
  int stride = Int_val(Field(band_v,2));
  value payload = Field(band_v,3);
  if (y0 < 0 || y0 >= surface->h) caml_invalid_argument("Invalid software image origin");
  int index = (y0 + surface->phase) / surface->rows;
  if (index >= surface->count || y0 != logseq_band_top(surface, index) ||
      h != logseq_band_top(surface, index+1) - y0 ||
      stride != surface->w * 4 || caml_string_length(payload) < (size_t)stride * h)
    caml_invalid_argument("Invalid software image band");
  const unsigned char *source = (const unsigned char *)Bytes_val(payload);
  LogseqSoftwareBand *band = logseq_band_at(surface, index);
  if (logseq_software_matches(band, source, stride, h)) CAMLreturn(Val_unit);
  /* Each solid span has its own color. A modal's flat interior must not
     become an image just because its surrounding backdrop is different. */
  uint32_t pixels[3] = {logseq_software_pixel(source), 0,
    logseq_software_pixel(source + (size_t)(surface->w-1)*4)};
  /* Compare contiguous rows once. A zero difference identifies a solid
     column without repeatedly walking the image at a full-row stride. */
  const int width = surface->w;
  uint32_t differences[width];
  memset(differences, 0, sizeof differences);
  for (int y=1; y<h; y++) {
    const unsigned char *row = source + (size_t)stride*y;
    for (int x=0; x<width; x++)
      differences[x] |= logseq_software_pixel(row + (size_t)x*4)
        ^ logseq_software_pixel(source + (size_t)x*4);
    if (y == 1) {
      int x = 0;
      while (x<width && differences[x] != 0) x++;
      /* Further rows cannot make a varying column solid again. */
      if (x == width) break;
    }
  }
  int left = 0, right = surface->w;
  while (left < right && differences[left] == 0
         && logseq_software_pixel(source + (size_t)left*4) == pixels[0])
    left++;
  while (right > left && differences[right-1] == 0
         && logseq_software_pixel(source + (size_t)(right-1)*4) == pixels[2])
    right--;
  /* Retain two image spans around the largest internal solid-color run
     only when splitting reduces aligned surface storage. */
  int gap_left = right, gap_right = right, start = left;
  uint32_t run_pixel = 0;
  for (int x=left; x<right; x++) {
    uint32_t pixel = logseq_software_pixel(source + (size_t)x*4);
    bool solid = differences[x] == 0;
    if (!solid || (x>start && pixel!=run_pixel)) {
      if (x-start > gap_right-gap_left) {
        gap_left = start; gap_right = x; pixels[1] = run_pixel;
      }
      start = solid ? x : x+1;
    }
    run_pixel = pixel;
  }
  if (right-start > gap_right-gap_left) {
    gap_left = start; gap_right = right; pixels[1] = run_pixel;
  }
  size_t split_size = logseq_software_image_size(gap_left-left, h)
    + logseq_software_image_size(right-gap_right, h);
  if (gap_left == gap_right || split_size >= logseq_software_image_size(right-left, h))
    gap_left = gap_right = right;
  IOSurfaceRef images[2] = {NULL, NULL};
  if (gap_left > left)
    images[0] = logseq_software_image(band->images[0], band->image_pixels[0], gap_left-left, h,
                                      source + (size_t)left*4, stride);
  if (right > gap_right)
    images[1] = logseq_software_image(band->images[1], band->image_pixels[1], right-gap_right, h,
                                      source + (size_t)gap_right*4, stride);
  int edges[] = {0, left, gap_left, gap_right, right, surface->w};
  CGColorRef backgrounds[3] = {NULL, NULL, NULL};
  for (int i=0; i<3; i++) if (edges[i*2] < edges[i*2+1]) {
    if (band->backgrounds[i] && band->pixels[i] == pixels[i]) {
      backgrounds[i] = band->backgrounds[i];
      CFRetain(backgrounds[i]);
    } else backgrounds[i] = logseq_software_color(pixels[i]);
  }
  logseq_software_drop_images(surface, band);
  memcpy(band->backgrounds, backgrounds, sizeof backgrounds);
  memcpy(band->edges, edges, sizeof edges);
  memcpy(band->pixels, pixels, sizeof pixels);
  band->ready = true; band->changed = true;
  for (int i=0; i<2; i++) {
    band->images[i] = images[i];
    band->image_pixels[i] = images[i] ? logseq_software_pixel(source + (size_t)edges[i*2+1]*4) : 0;
    if (images[i]) surface->owned_bytes += IOSurfaceGetAllocSize(images[i]);
  }
  CAMLreturn(Val_unit);
}

/* Native_window.overlay positions are in pixels. The root layer uses
   flipped view coordinates. Only a new snapshot needs an IOSurface. */
static void logseq_software_overlays(LogseqSoftwareSurface *surface, value overlays,
                                     double sx, double sy) {
  for (int i = 0; i < 2; i++) {
    id layer = surface->overlays[i];
    if ((mlsize_t)i >= Wosize_val(overlays)) {
      logseq_software_remove_overlay(surface, i);
      continue;
    }
    value item = Field(overlays, i);
    intnat key = Long_val(Field(item, 0));
    if (!layer || surface->overlay_keys[i] != key) {
      if (!layer) {
        id root = ((id (*)(id, SEL))objc_msgSend)(surface->view, sel_registerName("layer"));
        layer = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("CALayer"), sel_registerName("layer"));
        ((void (*)(id, SEL, double))objc_msgSend)(layer, sel_registerName("setZPosition:"), 1. + i);
        ((void (*)(id, SEL, id))objc_msgSend)(root, sel_registerName("addSublayer:"), layer);
        surface->overlays[i] = layer;
      }
      ((void (*)(id, SEL, id))objc_msgSend)(layer, sel_registerName("setContents:"), (id)surface->overlay_images[i]);
      surface->overlay_keys[i] = key;
    }
    double x = Double_val(Field(item, 4)), y = Double_val(Field(item, 5));
    double w = Double_val(Field(item, 6)), h = Double_val(Field(item, 7));
    double ax = Double_val(Field(item, 8)), ay = Double_val(Field(item, 9));
    double angle = Double_val(Field(item, 10)), opacity = Double_val(Field(item, 11));
    ((void (*)(id, SEL, CGRect))objc_msgSend)(layer, sel_registerName("setBounds:"),
        CGRectMake(0, 0, w * sx, h * sy));
    ((void (*)(id, SEL, CGPoint))objc_msgSend)(layer, sel_registerName("setAnchorPoint:"),
        CGPointMake(ax, ay));
    ((void (*)(id, SEL, CGPoint))objc_msgSend)(layer, sel_registerName("setPosition:"),
        CGPointMake((x + ax * w) * sx, (y + ay * h) * sy));
    ((void (*)(id, SEL, CGAffineTransform))objc_msgSend)(layer, sel_registerName("setAffineTransform:"),
        CGAffineTransformMakeRotation(angle));
    ((void (*)(id, SEL, float))objc_msgSend)(layer, sel_registerName("setOpacity:"), (float)opacity);
  }
}

CAMLprim value logseq_native_software_present(value id_v, value overlays) {
  CAMLparam2(id_v, overlays);
  if (Wosize_val(overlays) > 2) caml_invalid_argument("Too many pane overlays");
  for (mlsize_t i = 0; i < Wosize_val(overlays); i++) {
    value item = Field(overlays, i);
    intnat w = Long_val(Field(item, 1)), h = Long_val(Field(item, 2));
    if (w <= 0 || h <= 0 || w > INT_MAX || h > INT_MAX
        || (uintnat)w * 4 * (uintnat)h != caml_string_length(Field(item, 3)))
      caml_invalid_argument("Invalid pane overlay dimensions");
  }
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  for (int i=0; i<surface->count; i++)
    if (!surface->bands[i].ready) caml_invalid_argument("Software frame is incomplete");
  /* Upload before opening the transaction. Allocation can raise. */
  for (mlsize_t i = 0; i < Wosize_val(overlays); i++) {
    value item = Field(overlays, i);
    if (!surface->overlays[i] || surface->overlay_keys[i] != Long_val(Field(item, 0))) {
      int w = Int_val(Field(item, 1)), h = Int_val(Field(item, 2));
      IOSurfaceRef image = logseq_software_image(NULL, 0, w, h, Bytes_val(Field(item, 3)), (size_t)w * 4);
      if (surface->overlay_images[i]) {
        surface->owned_bytes -= IOSurfaceGetAllocSize(surface->overlay_images[i]);
        CFRelease(surface->overlay_images[i]);
      }
      surface->overlay_images[i] = image;
      surface->owned_bytes += IOSurfaceGetAllocSize(image);
    }
  }
  extern void *objc_autoreleasePoolPush(void);
  extern void objc_autoreleasePoolPop(void *);
  void *pool = objc_autoreleasePoolPush();
  Class transaction = objc_getClass("CATransaction");
  ((void (*)(Class, SEL))objc_msgSend)(transaction, sel_registerName("begin"));
  ((void (*)(Class, SEL, int))objc_msgSend)(transaction, sel_registerName("setDisableActions:"), 1);
  CGRect bounds = logseq_get_rect(surface->view, "bounds");
  double scale_y = bounds.size.height / surface->h;
  double scale_x = bounds.size.width / surface->w;
  /* Move retained layers in the same transaction that replaces dirty spans. */
  bool resized = surface->scale_x != scale_x || surface->scale_y != scale_y;
  for (int i=0; i<surface->count; i++) {
    LogseqSoftwareBand *band = logseq_band_at(surface, i);
    if (!resized && !surface->moved && !band->changed) continue;
    int top = logseq_band_top(surface, i);
    int height = logseq_band_top(surface, i+1) - top;
    for (int part=0; part<5; part++) {
      ls_nsrect rect = {band->edges[part]*scale_x, top*scale_y,
                       (band->edges[part+1]-band->edges[part])*scale_x, height*scale_y};
      id layer = band->layers[part];
      ((void (*)(id, SEL, ls_nsrect))objc_msgSend)(layer, sel_registerName("setFrame:"), rect);
      if (resized || band->changed)
        ((void (*)(id, SEL, double))objc_msgSend)(layer, sel_registerName("setContentsScale:"), 1./scale_x);
      if (band->changed) {
        if (part % 2)
          ((void (*)(id, SEL, id))objc_msgSend)(layer, sel_registerName("setContents:"),
              (id)band->images[part/2]);
        else
          ((void (*)(id, SEL, CGColorRef))objc_msgSend)(layer, sel_registerName("setBackgroundColor:"),
              band->backgrounds[part/2]);
      }
    }
    band->changed = false;
  }
  logseq_software_overlays(surface, overlays, scale_x, scale_y);
  surface->moved = false;
  surface->scale_x = scale_x;
  surface->scale_y = scale_y;
  ((void (*)(Class, SEL))objc_msgSend)(transaction, sel_registerName("commit"));
  ((void (*)(Class, SEL))objc_msgSend)(transaction, sel_registerName("flush"));
  objc_autoreleasePoolPop(pool);
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_software_owned_bytes(value id_v) {
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  return Val_long(surface ? surface->owned_bytes : 0);
}

/* Resource identities for presentation ownership regressions. */
CAMLprim value logseq_native_software_image_ids(value id_v) {
  CAMLparam1(id_v); CAMLlocal1(ids);
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  ids = caml_alloc(surface->count * 5, 0);
  for (int i=0; i<surface->count; i++) {
    LogseqSoftwareBand *band = logseq_band_at(surface, i);
    for (int part=0; part<3; part++)
      Store_field(ids, i*5+part, Val_long((intnat)band->backgrounds[part]));
    for (int part=0; part<2; part++)
      Store_field(ids, i*5+part+3, Val_long(band->images[part] ? IOSurfaceGetID(band->images[part]) : 0));
  }
  CAMLreturn(ids);
}

CAMLprim value logseq_native_software_read(value id_v) {
  CAMLparam1(id_v); CAMLlocal1(out);
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  for (int i=0; i<surface->count; i++)
    if (!surface->bands[i].ready) caml_invalid_argument("Software frame is incomplete");
  out = caml_alloc_string((size_t)surface->w * surface->h * 4);
  for (int index=0; index<surface->count; index++) {
    LogseqSoftwareBand *band = logseq_band_at(surface, index);
    int top = logseq_band_top(surface, index);
    int height = logseq_band_top(surface, index+1) - top;
    for (int y=0; y<height; y++) {
      unsigned char *row = (unsigned char *)Bytes_val(out)
        + ((size_t)top+y)*surface->w*4;
      for (int part=0; part<5; part+=2)
        for (int x=band->edges[part]; x<band->edges[part+1]; x++)
          memcpy(row+(size_t)x*4, &band->pixels[part/2], 4);
    }
    for (int part=0; part<2; part++) if (band->images[part]) {
      IOSurfaceRef image = band->images[part];
      if (IOSurfaceLock(image, kIOSurfaceLockReadOnly, NULL))
        caml_failwith("Cannot read software IOSurface band");
      const unsigned char *source = IOSurfaceGetBaseAddress(image);
      size_t row_bytes = IOSurfaceGetBytesPerRow(image);
      int left = band->edges[part*2+1], right = band->edges[part*2+2];
      for (int y=0; y<height; y++) {
        unsigned char *row = (unsigned char *)Bytes_val(out)
          + ((size_t)top+y)*surface->w*4;
        memcpy(row+(size_t)left*4, source+row_bytes*y, (size_t)(right-left)*4);
      }
      if (IOSurfaceUnlock(image, kIOSurfaceLockReadOnly, NULL))
        caml_failwith("Cannot finish reading software IOSurface band");
    }
  }
  CAMLreturn(out);
}

/* Diagnostic readback through Core Animation's actual layer composition. */
CAMLprim value logseq_native_software_composite(value id_v) {
  CAMLparam1(id_v); CAMLlocal1(out);
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  out = caml_alloc_string((size_t)surface->w * surface->h * 4);
  memset(Bytes_val(out), 0, caml_string_length(out));
  CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
  CGContextRef context = CGBitmapContextCreate(Bytes_val(out), surface->w, surface->h, 8,
      (size_t)surface->w * 4, color, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGColorSpaceRelease(color);
  if (!context) caml_failwith("Cannot create software composition readback");
  id layer = ((id (*)(id, SEL))objc_msgSend)(surface->view, sel_registerName("layer"));
  CGRect bounds = logseq_get_rect(layer, "bounds");
  CGContextTranslateCTM(context, 0, surface->h);
  CGContextScaleCTM(context, surface->w / bounds.size.width, -surface->h / bounds.size.height);
  ((void (*)(id, SEL, CGContextRef))objc_msgSend)(layer, sel_registerName("renderInContext:"), context);
  CGContextRelease(context);
  CAMLreturn(out);
}

CAMLprim value logseq_native_software_hit(value id_v) {
  LogseqSoftwareSurface *surface = logseq_get_window_data(logseq_software_window(id_v), logseq_software_key);
  if (!surface) caml_invalid_argument("Software surface is not initialized");
  LogseqPoint point = {2.,2.};
  id hit = ((id (*)(id, SEL, LogseqPoint))objc_msgSend)(surface->view, sel_registerName("hitTest:"), point);
  return Val_bool(hit != nil);
}

CAMLprim value logseq_native_software_dispose(value id_v) {
  SDL_Window *window = logseq_software_window(id_v);
  LogseqSoftwareSurface *surface = logseq_get_window_data(window, logseq_software_key);
  if (surface) {
    logseq_software_clear(surface);
    ((void (*)(id, SEL))objc_msgSend)(surface->view, sel_registerName("removeFromSuperview"));
    ((void (*)(id, SEL))objc_msgSend)(surface->view, sel_registerName("release"));
    logseq_set_window_data(window, logseq_software_key, NULL);
    free(surface);
  }
  return Val_unit;
}

/* ============ in-app native NSMenu popup (experiment) ============

   Host_requests converts both Host_interaction.native_menu_spec and
   "native-menu-popup" requests to a menu_value. We build an NSMenu
   with standard items or custom views drawing the Logseq chrome (18px tabler icons,
   color dots, right-aligned kbd keycaps, group headers, composite
   swatch/heading rows) and run it modally through
   +[NSMenu popUpContextMenu:withEvent:forView:]. The picked
   tag (or -1 on dismiss) is returned to OCaml, which emits
   "native-menu-select" — the same host→app event channel the menubar
   uses.

   Items with custom views lose key equivalents (AppKit ignores them);
   the LUI overlay didn't have any either. A menu taller than the
   spec's max_h falls into the single-scroll-item layout: one
   NSMenuItem whose view is an NSScrollView holding every row — clicks
   land on the row views themselves (each keeps its own spec tag) and
   a "sub" row re-pops a fresh NSMenu where the row sat. */

#include <caml/signals.h>
#include <math.h>
#include <string.h>

extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);

/* ---- copy the host-generated menu before releasing the OCaml runtime ---- */

typedef struct {
  double x, y;
} mp_pt;

typedef struct jsv jsv;
struct jsv {
  int t; /* object, array, string, display text, number, bool, null */
  CFStringRef text;
  char *s;
  double n;
  jsv **k;
  int nk;
};

static jsv *js_new(int t) {
  jsv *v = calloc(1, sizeof(jsv));
  v->t = t;
  return v;
}

static void js_push(jsv *o, jsv *kid) {
  o->k = realloc(o->k, sizeof(jsv *) * (o->nk + 1));
  o->k[o->nk++] = kid;
}

static jsv *js_string(value s) {
  jsv *v = js_new('s');
  v->s = strdup(String_val(s));
  return v;
}

/* Mirrors Host_requests.menu_value. No OCaml allocations or callbacks
   while walking the spec; the modal popup must not retain OCaml pointers. */
static jsv *menu_value(value spec) {
  if (Is_long(spec)) return js_new('0');
  value arg = Field(spec, 0);
  switch (Tag_val(spec)) {
  case 0: { /* Menu_object */
    jsv *obj = js_new('o');
    for (; arg != Val_emptylist; arg = Field(arg, 1)) {
      value pair = Field(arg, 0);
      js_push(obj, js_string(Field(pair, 0)));
      js_push(obj, menu_value(Field(pair, 1)));
    }
    return obj;
  }
  case 1: { /* Menu_array */
    jsv *array = js_new('a');
    for (; arg != Val_emptylist; arg = Field(arg, 1))
      js_push(array, menu_value(Field(arg, 0)));
    return array;
  }
  case 2: return js_string(arg); /* Menu_string */
  case 3: { /* Menu_text */
    jsv *v = js_new('t');
    mlsize_t n = Wosize_val(arg);
    if (!n) {
      v->text = CFSTR("");
      return v;
    }
    UniChar *units = malloc(n * sizeof(*units));
    if (!units) caml_raise_out_of_memory();
    for (mlsize_t i = 0; i < n; i++) units[i] = Int_val(Field(arg, i));
    v->text = CFStringCreateWithCharacters(NULL, units, n);
    free(units);
    return v;
  }
  case 4: { /* Menu_number */
    jsv *v = js_new('n');
    v->n = Double_val(arg);
    return v;
  }
  case 5: { /* Menu_bool */
    jsv *v = js_new('b');
    v->n = Bool_val(arg);
    return v;
  }
  default: caml_invalid_argument("Invalid native menu value");
  }
}

static void js_free(jsv *v) {
  if (!v) return;
  for (int i = 0; i < v->nk; i++) js_free(v->k[i]);
  free(v->k);
  if (v->text) CFRelease(v->text);
  free(v->s);
  free(v);
}

static jsv *js_get(jsv *o, const char *key) {
  if (!o || o->t != 'o') return NULL;
  for (int i = 0; i + 1 < o->nk; i += 2)
    if (o->k[i]->t == 's' && o->k[i]->s && !strcmp(o->k[i]->s, key))
      return o->k[i + 1];
  return NULL;
}

static const char *js_str(jsv *o, const char *key) {
  jsv *v = js_get(o, key);
  return (v && v->t == 's') ? v->s : NULL;
}

static id js_label(jsv *o) {
  jsv *label = js_get(o, "label");
  return label && label->text ? (id)label->text : menu_nsstr("");
}

static double js_num(jsv *o, const char *key, double d) {
  jsv *v = js_get(o, key);
  return (v && (v->t == 'n' || v->t == 'b')) ? v->n : d;
}

static int js_bool(jsv *o, const char *key, int d) {
  jsv *v = js_get(o, key);
  return (v && v->t == 'b') ? (int)v->n : d;
}

/* ---- ObjC runtime conveniences ---- */

static id mp_alloc(const char *cls) {
  return menu_alloc(objc_getClass(cls));
}

static id mp_new(const char *cls) {
  /* +new lives on the class object, not an instance */
  return ((id(*)(id, SEL))objc_msgSend)((id)objc_getClass(cls),
                                       sel_registerName("new"));
}

static id mp_str(const char *s) { return menu_nsstr(s ? s : ""); }

static void mp_set(id v, const void *key, id val) {
  objc_setAssociatedObject(v, key, val, 1 /* retain nonatomic */);
}

static id mp_get(id v, const void *key) {
  return objc_getAssociatedObject(v, key);
}

static char k_mp_kind, k_mp_label, k_mp_caps, k_mp_icon, k_mp_dot,
    k_mp_cells, k_mp_tag, k_mp_subspec, k_mp_hover, k_mp_hotcell,
    k_mp_ta;

static id mp_num(long v) {
  return ((id(*)(id, SEL, long))objc_msgSend)(
      (id)objc_getClass("NSNumber"), sel_registerName("numberWithLong:"),
      v);
}

static id mp_font(double sz) {
  id f = ((id(*)(id, SEL, id, double))objc_msgSend)(
      (id)objc_getClass("NSFont"), sel_registerName("fontWithName:size:"),
      mp_str("Inter"), sz);
  if (f == nil)
    f = ((id(*)(id, SEL, double))objc_msgSend)(
        (id)objc_getClass("NSFont"), sel_registerName("menuFontOfSize:"),
        sz);
  return f;
}

static id mp_attr(id font, id color) {
  static id attr_font = NULL, attr_color = NULL;
  if (attr_font == NULL) {
    attr_font = *(id *)dlsym(RTLD_DEFAULT, "NSFontAttributeName");
    attr_color =
        *(id *)dlsym(RTLD_DEFAULT, "NSForegroundColorAttributeName");
  }
  id objs[2] = {font, color};
  id keys[2] = {attr_font, attr_color};
  return ((id(*)(id, SEL, id *, id *, unsigned long))objc_msgSend)(
      (id)objc_getClass("NSDictionary"),
      sel_registerName("dictionaryWithObjects:forKeys:count:"), objs,
      keys, 2UL);
}

static id mp_label_color(void) {
  return ((id(*)(id, SEL))objc_msgSend)(
      (id)objc_getClass("NSColor"), sel_registerName("labelColor"));
}

static id mp_dim_color(void) {
  return ((id(*)(id, SEL))objc_msgSend)(
      (id)objc_getClass("NSColor"),
      sel_registerName("secondaryLabelColor"));
}

static id mp_alpha(id color, double a) {
  return ((id(*)(id, SEL, double))objc_msgSend)(
      color, sel_registerName("colorWithAlphaComponent:"), a);
}

static id mp_white(double w, double a) {
  return ((id(*)(id, SEL, double, double))objc_msgSend)(
      (id)objc_getClass("NSColor"),
      sel_registerName("colorWithWhite:alpha:"), w, a);
}

static id mp_hex_color(const char *hex) {
  if (hex == NULL || hex[0] != '#') return nil;
  unsigned v = (unsigned)strtoul(hex + 1, NULL, 16);
  return ((id(*)(id, SEL, double, double, double, double))objc_msgSend)(
      (id)objc_getClass("NSColor"),
      sel_registerName("colorWithSRGBRed:green:blue:alpha:"),
      ((v >> 16) & 255) / 255.0, ((v >> 8) & 255) / 255.0,
      (v & 255) / 255.0, 1.0);
}

static double mp_text_w(id s, id attrs) {
  typedef struct {
    double w, h;
  } sz;
  sz r = ((sz(*)(id, SEL, id))objc_msgSend)(
      s, sel_registerName("sizeWithAttributes:"), attrs);
  return r.w;
}

static void mp_draw(id s, double x, double y, id attrs) {
  struct {
    double x, y;
  } pt = {x, y};
  ((void (*)(id, SEL, typeof(pt), id))objc_msgSend)(
      s, sel_registerName("drawAtPoint:withAttributes:"), pt, attrs);
}

static id mp_icon(jsv *o) {
  const char *b64 = js_str(o, "icon_rgba");
  int w = (int)js_num(o, "icon_w", 0), h = (int)js_num(o, "icon_h", 0);
  if (b64 == NULL || w <= 0 || h <= 0) return nil;
  mlsize_t n = strlen(b64);
  unsigned char *px = malloc(w * h * 4);
  int pad = 0;
  unsigned acc = 0, bits = 0;
  mlsize_t oi = 0;
  for (mlsize_t i = 0; i < n && oi < (mlsize_t)(w * h * 4); i++) {
    char c = b64[i];
    if (c == '=') {
      pad++;
      continue;
    }
    int v = b64_val(c);
    if (v < 0) continue;
    acc = (acc << 6) | (unsigned)v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      px[oi++] = (unsigned char)((acc >> bits) & 0xff);
    }
  }
  (void)pad;
  if (oi < (mlsize_t)(w * h * 4)) {
    free(px);
    return nil;
  }
  id rep = ((id(*)(id, SEL, unsigned char **, long, long, long, long,
                   int, int, id, long, long))objc_msgSend)(
      mp_alloc("NSBitmapImageRep"),
      sel_registerName("initWithBitmapDataPlanes:pixelsWide:pixelsHigh:"
                       "bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:"
                       "colorSpaceName:bytesPerRow:bitsPerPixel:"),
      NULL, (long)w, (long)h, 8L, 4L, 1, 0,
      mp_str("NSDeviceRGBColorSpace"), (long)(w * 4), 32L);
  if (rep == nil) {
    free(px);
    return nil;
  }
  unsigned char *dst = ((unsigned char *(*)(id, SEL))objc_msgSend)(
      rep, sel_registerName("bitmapData"));
  memcpy(dst, px, (size_t)(w * h * 4));
  free(px);
  typedef struct {
    double w, h;
  } sz;
  sz s = {w / 2.0, h / 2.0};
  id img = ((id(*)(id, SEL, sz))objc_msgSend)(
      mp_alloc("NSImage"), sel_registerName("initWithSize:"), s);
  ((void (*)(id, SEL, id))objc_msgSend)(
      img, sel_registerName("addRepresentation:"), rep);
  ((void (*)(id, SEL))objc_msgSend)(rep, sel_registerName("release"));
  return img;
}

/* ---- the row view ----

   One NSView subclass renders every spec row kind: "i" selectable
   item, "s" submenu parent (chevron), "h" group header, "r" composite
   cell row, "l" separator line. Highlight comes from a tracking area
   (uniform across standalone items and scroll-item rows) OR'd with
   the enclosing item's highlighted state for standalone items. */

static long mp_sel = -1;
static int mp_selected_modifiers;
static jsv *mp_repop = NULL;
static double mp_repop_x = 0, mp_repop_y = 0;
static id mp_current_menu = NULL;

static int mp_responds(id o, const char *sel) {
  return o != nil &&
         ((int (*)(id, SEL, SEL))objc_msgSend)(
             o, sel_registerName("respondsToSelector:"),
             sel_registerName(sel));
}

static void mp_cancel(id self) {
  (void)self;
  id menu = mp_current_menu;
  if (menu == nil) return;
  ((void (*)(id, SEL))objc_msgSend)(
      menu, sel_registerName("cancelTracking"));
  ((void (*)(id, SEL))objc_msgSend)(
      menu, sel_registerName("cancelTrackingWithoutAnimation"));
}

static int mp_flag(id v, const void *key) {
  id n = mp_get(v, key);
  return n != nil &&
         ((int (*)(id, SEL))objc_msgSend)(n, sel_registerName("intValue"));
}

static void mp_set_flag(id v, const void *key, int b) {
  mp_set(v, key, b ? mp_num(1) : nil);
}

static long mp_cell_tag(id self, double x) {
  id cells = mp_get(self, &k_mp_cells);
  if (cells == nil) return -1;
  unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(
      cells, sel_registerName("count"));
  if (n == 0) return -1;
  CGRect b = logseq_get_rect(self, "bounds");
  double pad = 14.0, cw = 30.0;
  double gap = 8.0;
  if (n > 1)
    gap = fmax(4.0, (b.size.width - 2 * pad - n * cw) / (double)(n - 1));
  double cx = pad;
  for (unsigned long i = 0; i < n; i++) {
    if (x >= cx - 2 && x <= cx + cw + 2) {
      id cell = ((id(*)(id, SEL, unsigned long))objc_msgSend)(
          cells, sel_registerName("objectAtIndex:"), i);
      id t = ((id(*)(id, SEL, id))objc_msgSend)(
          cell, sel_registerName("objectForKey:"), mp_str("tag"));
      return t != nil ? ((long (*)(id, SEL))objc_msgSend)(
                 t, sel_registerName("longValue"))
                      : -1;
    }
    cx += cw + gap;
  }
  return -1;
}

static void row_mouseUp(id self, SEL _cmd, id ev) {
  (void)_cmd;
  const char *kind = "";
  id ks = mp_get(self, &k_mp_kind);
  if (ks != nil)
    kind = ((const char *(*)(id, SEL))objc_msgSend)(
        ks, sel_registerName("UTF8String"));
  struct {
    double x, y;
  } pw = {0, 0}, pl = {0, 0};
  pw = ((typeof(pw) (*)(id, SEL))objc_msgSend)(
      ev, sel_registerName("locationInWindow"));
  pl = ((typeof(pl) (*)(id, SEL, typeof(pw), id))objc_msgSend)(
      self, sel_registerName("convertPoint:fromView:"), pw, nil);

  long tag = -1;
  id sub = NULL;
  if (!strcmp(kind, "r")) {
    tag = mp_cell_tag(self, pl.x);
  } else if (!strcmp(kind, "i") || !strcmp(kind, "s")) {
    id t = mp_get(self, &k_mp_tag);
    if (t != nil)
      tag = ((long (*)(id, SEL))objc_msgSend)(
          t, sel_registerName("longValue"));
    if (!strcmp(kind, "s"))
      sub = mp_get(self, &k_mp_subspec);
  }
  if (tag < 0 && sub == NULL) return; /* disabled/header/sep: keep menu */

  /* for a scroll-mode "sub" row, capture its screen rect so the
     replacement popup can open where the row sat */
  if (sub != NULL) {
    CGRect b = logseq_get_rect(self, "bounds");
    CGRect ws = logseq_rect_to_window(self, b);
    id win = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("window"));
    CGRect sc = logseq_rect_to_screen(win, ws);
    mp_repop_x = CGRectGetMaxX(sc) - 4;
    mp_repop_y = CGRectGetMaxY(sc) + 4;
    mp_repop = ((jsv *(*)(id, SEL))objc_msgSend)(
        sub, sel_registerName("pointerValue"));
  } else {
    mp_sel = tag;
  }
  mp_cancel(self);
}

static void row_track(id self, SEL _cmd, id ev, int inside) {
  (void)_cmd;
  (void)ev;
  mp_set_flag(self, &k_mp_hover, inside);
  if (!inside) mp_set(self, &k_mp_hotcell, nil);
  ((void (*)(id, SEL, int))objc_msgSend)(
      self, sel_registerName("setNeedsDisplay:"), 1);
}

static void row_mouseEntered(id self, SEL _cmd, id ev) {
  row_track(self, _cmd, ev, 1);
}
static void row_mouseExited(id self, SEL _cmd, id ev) {
  row_track(self, _cmd, ev, 0);
}

static void row_mouseMoved(id self, SEL _cmd, id ev) {
  (void)_cmd;
  struct {
    double x, y;
  } pw = {0, 0}, pl = {0, 0};
  pw = ((typeof(pw) (*)(id, SEL))objc_msgSend)(
      ev, sel_registerName("locationInWindow"));
  pl = ((typeof(pl) (*)(id, SEL, typeof(pw), id))objc_msgSend)(
      self, sel_registerName("convertPoint:fromView:"), pw, nil);
  const char *kind = "";
  id ks = mp_get(self, &k_mp_kind);
  if (ks != nil)
    kind = ((const char *(*)(id, SEL))objc_msgSend)(
        ks, sel_registerName("UTF8String"));
  if (!strcmp(kind, "r")) {
    /* mark the hovered cell index via tag scan */
    id cells = mp_get(self, &k_mp_cells);
    long hot = -1;
    if (cells != nil) {
      unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(
          cells, sel_registerName("count"));
      CGRect b = logseq_get_rect(self, "bounds");
      double pad = 14.0, cw = 30.0, gap = 8.0;
      if (n > 1) gap = fmax(4.0, (b.size.width - 2 * pad - n * cw) / (n - 1));
      double cx = pad;
      for (unsigned long i = 0; i < n; i++) {
        if (pl.x >= cx - 2 && pl.x <= cx + cw + 2) hot = (long)i;
        cx += cw + gap;
      }
    }
    id old = mp_get(self, &k_mp_hotcell);
    long ov = old != nil ? ((long (*)(id, SEL))objc_msgSend)(
                      old, sel_registerName("longValue"))
                         : -1;
    if (ov != hot) {
      mp_set(self, &k_mp_hotcell, hot >= 0 ? mp_num(hot) : nil);
      ((void (*)(id, SEL, int))objc_msgSend)(
          self, sel_registerName("setNeedsDisplay:"), 1);
    }
  } else {
    row_track(self, _cmd, ev, 1);
  }
}

static void row_didMove(id self, SEL _cmd) {
  (void)_cmd;
  id ta = mp_get(self, &k_mp_ta);
  if (ta != nil) {
    ((void (*)(id, SEL, id))objc_msgSend)(
        self, sel_registerName("removeTrackingArea:"), ta);
    mp_set(self, &k_mp_ta, nil);
  }
  CGRect b = logseq_get_rect(self, "bounds");
  ta = ((id(*)(id, SEL, CGRect, unsigned long, id, id))objc_msgSend)(
      mp_alloc("NSTrackingArea"),
      sel_registerName("initWithRect:options:owner:userInfo:"), b,
      0x01UL | 0x04UL | 0x80UL | 0x200UL
      /* EnteredAndExited|Moved|ActiveAlways|InVisibleRect */,
      self, nil);
  ((void (*)(id, SEL, id))objc_msgSend)(
      self, sel_registerName("addTrackingArea:"), ta);
  ((void (*)(id, SEL))objc_msgSend)(ta, sel_registerName("release"));
  mp_set(self, &k_mp_ta, ta);
}

static void mp_fill_round(id color, double x, double y, double w,
                          double h, double r) {
  typedef struct {
    double x, y, w, h;
  } R;
  R rr = {x, y, w, h};
  id bp = ((id(*)(id, SEL, R, double, double))objc_msgSend)(
      (id)objc_getClass("NSBezierPath"),
      sel_registerName("bezierPathWithRoundedRect:xRadius:yRadius:"),
      rr, r, r);
  ((void (*)(id, SEL))objc_msgSend)(color, sel_registerName("set"));
  ((void (*)(id, SEL))objc_msgSend)(bp, sel_registerName("fill"));
}

static void mp_oval(id color, double x, double y, double w, double h,
                    int fill) {
  typedef struct {
    double x, y, w, h;
  } R;
  R rr = {x, y, w, h};
  id bp = ((id(*)(id, SEL, R))objc_msgSend)(
      (id)objc_getClass("NSBezierPath"),
      sel_registerName("bezierPathWithOvalInRect:"), rr);
  ((void (*)(id, SEL))objc_msgSend)(color, sel_registerName("set"));
  ((void (*)(id, SEL))objc_msgSend)(
      bp, sel_registerName(fill ? "fill" : "stroke"));
}

static void row_drawRect(id self, SEL _cmd, ls_nsrect dirty) {
  (void)_cmd;
  (void)dirty;
  CGRect b = logseq_get_rect(self, "bounds");
  const char *kind = "i";
  id ks = mp_get(self, &k_mp_kind);
  if (ks != nil)
    kind = ((const char *(*)(id, SEL))objc_msgSend)(
        ks, sel_registerName("UTF8String"));

  int hl = mp_flag(self, &k_mp_hover);
  if (!hl) {
    id item = ((id(*)(id, SEL))objc_msgSend)(
        self, sel_registerName("enclosingMenuItem"));
    if (item != nil)
      hl = ((int (*)(id, SEL))objc_msgSend)(
          item, sel_registerName("isHighlighted"));
  }
  id dark_bg = mp_white(menu_dark ? 1.0 : 0.0, menu_dark ? 0.10 : 0.06);

  if (!strcmp(kind, "h")) {
    /* group header: dimmed 11pt label at left inset */
    id label = mp_get(self, &k_mp_label);
    if (label != nil)
      mp_draw(label, 12.0, (b.size.height - 14.0) / 2.0 - 1.0,
              mp_attr(mp_font(11.0), mp_dim_color()));
    return;
  }
  if (!strcmp(kind, "l")) {
    /* separator line */
    id c = mp_white(menu_dark ? 1.0 : 0.0, menu_dark ? 0.14 : 0.10);
    mp_fill_round(c, 12.0, b.size.height / 2.0 - 0.5, b.size.width - 24.0, 1.0, 0);
    return;
  }
  if (!strcmp(kind, "r")) {
    /* composite cell row — swatches / heading icons evenly spread */
    id cells = mp_get(self, &k_mp_cells);
    if (cells == nil) return;
    unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(
        cells, sel_registerName("count"));
    double pad = 14.0, cw = 30.0, gap = 8.0;
    if (n > 1) gap = fmax(4.0, (b.size.width - 2 * pad - n * cw) / (n - 1));
    id hot = mp_get(self, &k_mp_hotcell);
    long hv = hot != nil ? ((long (*)(id, SEL))objc_msgSend)(
                      hot, sel_registerName("longValue"))
                         : -1;
    double cx = pad;
    for (unsigned long i = 0; i < n; i++) {
      id cell = ((id(*)(id, SEL, unsigned long))objc_msgSend)(
          cells, sel_registerName("objectAtIndex:"), i);
      const char *ck = "swatch";
      id cks = ((id(*)(id, SEL, id))objc_msgSend)(
          cell, sel_registerName("objectForKey:"), mp_str("k"));
      if (cks != nil)
        ck = ((const char *(*)(id, SEL))objc_msgSend)(
            cks, sel_registerName("UTF8String"));
      if ((long)i == hv)
        mp_fill_round(dark_bg, cx - 3.0, (b.size.height - 24.0) / 2.0 - 3.0,
                      cw + 6.0, 24.0 + 6.0, 6.0);
      double cy = (b.size.height - 18.0) / 2.0;
      if (!strcmp(ck, "swatch")) {
        id col = ((id(*)(id, SEL, id))objc_msgSend)(
            cell, sel_registerName("objectForKey:"), mp_str("color"));
        if (col != nil) mp_oval(col, cx + 6.0, cy, 18.0, 18.0, 1);
      } else if (!strcmp(ck, "x")) {
        mp_oval(mp_dim_color(), cx + 6.0, cy, 18.0, 18.0, 0);
        /* minus glyph */
        mp_draw(mp_str("-"), cx + 12.0, cy + 3.0,
                mp_attr(mp_font(11.0), mp_dim_color()));
      } else if (!strcmp(ck, "icon")) {
        id img = ((id(*)(id, SEL, id))objc_msgSend)(
            cell, sel_registerName("objectForKey:"), mp_str("icon"));
        if (img != nil) {
          ls_nsrect dr = {cx + 6.0, cy, 18.0, 18.0}, fr = {0, 0, 0, 0};
          ((void (*)(id, SEL, ls_nsrect, ls_nsrect, unsigned long, double))objc_msgSend)(
              img,
              sel_registerName("drawInRect:fromRect:operation:fraction:"),
              dr, fr, 2UL /* source-over */, 1.0);
        }
      }
      cx += cw + gap;
    }
    return;
  }

  /* "i" / "s": selectable row — 18px icon at x+8, label at x+30, kbd
     keycaps right-aligned, optional chevron */
  if (hl)
    mp_fill_round(dark_bg, 4.0, 2.0, b.size.width - 8.0, b.size.height - 4.0, 6.0);

  int enabled = 1;
  {
    id en = objc_getAssociatedObject(self, (const void *)"mp_enabled");
    if (en != nil)
      enabled = ((int (*)(id, SEL))objc_msgSend)(
          en, sel_registerName("intValue"));
  }
  id label_col = mp_label_color();
  if (!enabled) label_col = mp_alpha(label_col, 0.35);

  id img = mp_get(self, &k_mp_icon);
  if (img != nil) {
    ls_nsrect dr = {8.0, (b.size.height - 18.0) / 2.0, 18.0, 18.0}, fr = {0, 0, 0, 0};
    ((void (*)(id, SEL, ls_nsrect, ls_nsrect, unsigned long, double))objc_msgSend)(
        img,
        sel_registerName("drawInRect:fromRect:operation:fraction:"), dr,
        fr, 2UL, enabled ? 1.0 : 0.5);
  }
  id dot = mp_get(self, &k_mp_dot);
  if (dot != nil) mp_oval(dot, 12.0, (b.size.height - 10.0) / 2.0, 10.0, 10.0, 1);

  id label = mp_get(self, &k_mp_label);
  if (label != nil)
    mp_draw(label, 30.0, (b.size.height - 17.0) / 2.0 - 1.0,
            mp_attr(mp_font(13.0), label_col));

  /* right edge: chevron for sub rows, else kbd keycaps */
  if (!strcmp(kind, "s")) {
    id c = mp_dim_color();
    ((void (*)(id, SEL))objc_msgSend)(c, sel_registerName("set"));
    typedef struct { double x, y; } PT;
    id bp = mp_new("NSBezierPath");
    ((void (*)(id, SEL, PT))objc_msgSend)(
        bp, sel_registerName("moveToPoint:"),
        (PT){b.size.width - 14.0, b.size.height / 2.0 - 5.0});
    ((void (*)(id, SEL, PT))objc_msgSend)(
        bp, sel_registerName("lineToPoint:"),
        (PT){b.size.width - 8.0, b.size.height / 2.0});
    ((void (*)(id, SEL, PT))objc_msgSend)(
        bp, sel_registerName("lineToPoint:"),
        (PT){b.size.width - 14.0, b.size.height / 2.0 + 5.0});
    ((void (*)(id, SEL))objc_msgSend)(bp, sel_registerName("closePath"));
    ((void (*)(id, SEL))objc_msgSend)(bp, sel_registerName("fill"));
  } else {
    id caps = mp_get(self, &k_mp_caps);
    if (caps != nil) {
      unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(
          caps, sel_registerName("count"));
      id kf = mp_font(11.0);
      id kc = mp_dim_color();
      id attrs = mp_attr(kf, kc);
      /* measure right-to-left */
      double widths[16];
      double total = 0;
      for (unsigned long i = 0; i < n && i < 16; i++) {
        id cap = ((id(*)(id, SEL, unsigned long))objc_msgSend)(
            caps, sel_registerName("objectAtIndex:"), i);
        widths[i] = mp_text_w(cap, attrs) + 8.0;
        total += widths[i] + 3.0;
      }
      double x = b.size.width - 10.0 - (total > 0 ? total - 3.0 : 0);
      for (unsigned long i = 0; i < n && i < 16; i++) {
        id cap = ((id(*)(id, SEL, unsigned long))objc_msgSend)(
            caps, sel_registerName("objectAtIndex:"), i);
        double ch = 18.0, cy = (b.size.height - ch) / 2.0;
        mp_fill_round(mp_white(menu_dark ? 1.0 : 0.0,
                               menu_dark ? 0.10 : 0.04),
                      x, cy, widths[i], ch, 3.0);
        mp_draw(cap, x + 4.0, cy + 2.5, attrs);
        x += widths[i] + 3.0;
      }
    }
  }
}

static void mp_ensure_rowclass(void) {
  static int done = 0;
  if (done) return;
  done = 1;
  Class t = objc_allocateClassPair(objc_getClass("NSView"),
                                   "LogseqMenuRowView", 0);
  class_addMethod(t, sel_registerName("drawRect:"), (IMP)row_drawRect,
                  "v@:{_NSRect={_NSPoint=dd}{_NSSize=dd}}");
  class_addMethod(t, sel_registerName("mouseUp:"), (IMP)row_mouseUp,
                  "v@:@");
  class_addMethod(t, sel_registerName("mouseMoved:"),
                  (IMP)row_mouseMoved, "v@:@");
  class_addMethod(t, sel_registerName("mouseEntered:"),
                  (IMP)row_mouseEntered, "v@:@");
  class_addMethod(t, sel_registerName("mouseExited:"),
                  (IMP)row_mouseExited, "v@:@");
  class_addMethod(t, sel_registerName("viewDidMoveToWindow"),
                  (IMP)row_didMove, "v@:");
  objc_registerClassPair(t);
}

static id mp_row_view(jsv *it, double w, double h, int scroll_mode) {
  mp_ensure_rowclass();
  ls_nsrect fr = {0, 0, w, h};
  id v = ((id(*)(id, SEL, ls_nsrect))objc_msgSend)(
      mp_alloc("LogseqMenuRowView"), sel_registerName("initWithFrame:"),
      fr);
  const char *t = js_str(it, "t");
  const char *kind = "i";
  if (t != NULL) {
    if (!strcmp(t, "header")) kind = "h";
    else if (!strcmp(t, "row")) kind = "r";
    else if (!strcmp(t, "sub")) kind = "s";
    else if (!strcmp(t, "sep")) kind = "l";
    else kind = "i";
  }
  mp_set(v, &k_mp_kind, mp_str(kind));
  mp_set(v, &k_mp_label, js_label(it));
  jsv *caps = js_get(it, "kbd");
  if (caps != NULL && caps->t == 'a' && caps->nk > 0) {
    id arr = mp_new("NSMutableArray");
    for (int i = 0; i < caps->nk; i++)
      if (caps->k[i]->text)
        ((void (*)(id, SEL, id))objc_msgSend)(
            arr, sel_registerName("addObject:"), (id)caps->k[i]->text);
    mp_set(v, &k_mp_caps, arr);
  }
  id img = mp_icon(it);
  if (img != nil) mp_set(v, &k_mp_icon, img);
  const char *dot = js_str(it, "dot");
  if (dot != NULL) {
    id c = mp_hex_color(dot);
    if (c != nil) mp_set(v, &k_mp_dot, c);
  }
  if (js_bool(it, "chev", 0)) mp_set(v, &k_mp_kind, mp_str("s"));
  if (!strcmp(kind, "s")) {
    jsv *items = js_get(it, "items");
    if (items != NULL) {
      id pv = ((id(*)(id, SEL, void *))objc_msgSend)(
          (id)objc_getClass("NSValue"),
          sel_registerName("valueWithPointer:"), items);
      mp_set(v, &k_mp_subspec, pv);
    }
    /* a submenu parent is still selectable-visual; a leaf tag only
       when it isn't a real submenu (scroll mode re-pops instead) */
    mp_set(v, &k_mp_tag, mp_num((long)js_num(it, "tag", -1)));
  }
  if (!strcmp(kind, "i"))
    mp_set(v, &k_mp_tag, mp_num((long)js_num(it, "tag", -1)));
  {
    id en = mp_num(js_bool(it, "enabled", 1));
    objc_setAssociatedObject(v, (const void *)"mp_enabled", en, 1);
  }
  jsv *cells = js_get(it, "cells");
  if (cells != NULL && cells->t == 'a') {
    id arr = mp_new("NSMutableArray");
    for (int i = 0; i < cells->nk; i++) {
      jsv *c = cells->k[i];
      id dict = mp_new("NSMutableDictionary");
      const char *ck = js_str(c, "k");
      if (ck == NULL) ck = "swatch";
      ((void (*)(id, SEL, id, id))objc_msgSend)(
          dict, sel_registerName("setObject:forKey:"), mp_str(ck),
          mp_str("k"));
      ((void (*)(id, SEL, id, id))objc_msgSend)(
          dict, sel_registerName("setObject:forKey:"),
          mp_num((long)js_num(c, "tag", -1)), mp_str("tag"));
      const char *col = js_str(c, "color");
      if (col != NULL) {
        id cc = mp_hex_color(col);
        if (cc != nil)
          ((void (*)(id, SEL, id, id))objc_msgSend)(
              dict, sel_registerName("setObject:forKey:"), cc,
              mp_str("color"));
      }
      id ci = mp_icon(c);
      if (ci != nil)
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            dict, sel_registerName("setObject:forKey:"), ci,
            mp_str("icon"));
      ((void (*)(id, SEL, id))objc_msgSend)(
          arr, sel_registerName("addObject:"), dict);
      ((void (*)(id, SEL))objc_msgSend)(dict,
                                       sel_registerName("release"));
    }
    mp_set(v, &k_mp_cells, arr);
  }
  (void)scroll_mode;
  return v;
}

/* ---- measure + build ---- */

static double mp_item_h(jsv *it) {
  const char *t = js_str(it, "t");
  if (t != NULL) {
    if (!strcmp(t, "header")) return 20.0;
    if (!strcmp(t, "sep")) return 10.0;
    if (!strcmp(t, "row")) return js_num(it, "h", 38.0);
  }
  return 32.0;
}

static double mp_item_w(jsv *it, id attrs, id kattrs) {
  const char *t = js_str(it, "t");
  if (t == NULL) return 200.0;
  if (!strcmp(t, "sep")) return 200.0;
  if (!strcmp(t, "header")) {
    id l = js_label(it);
    return 12.0 + mp_text_w(l, kattrs) + 12.0;
  }
  if (!strcmp(t, "row")) {
    jsv *cells = js_get(it, "cells");
    int n = cells != NULL && cells->t == 'a' ? cells->nk : 1;
    return 28.0 + n * 30.0 + (n - 1) * 8.0;
  }
  id l = js_label(it);
  double w = 30.0 + mp_text_w(l, attrs) + 18.0;
  jsv *caps = js_get(it, "kbd");
  if (caps != NULL && caps->t == 'a' && caps->nk > 0) {
    w += 10.0;
    for (int i = 0; i < caps->nk; i++)
      if (caps->k[i]->text)
        w += mp_text_w((id)caps->k[i]->text, kattrs) + 11.0;
  }
  if (!strcmp(t, "sub")) w += 14.0;
  return w;
}

static void mp_fill_item(id menu, jsv *it, double w, int scroll_ok);

/* submenu parents: real NSMenu submenus in the standard layout, a
   chevron row that re-pops a fresh menu in scroll mode */
static void mp_add_item(id menu, jsv *it, double w, int scroll_mode) {
  const char *t = js_str(it, "t");
  if (t != NULL && !strcmp(t, "sep") && !scroll_mode) {
    menu_add_sep(menu);
    return;
  }
  double h = mp_item_h(it);
  id v = mp_row_view(it, w, h, scroll_mode);
  /* a native submenu needs the label on the item itself for
     accessibility; views still paint the row */
  id item = ((id(*)(id, SEL, id, SEL, id))objc_msgSend)(
      mp_alloc("NSMenuItem"),
      sel_registerName("initWithTitle:action:keyEquivalent:"),
      js_label(it), (SEL)NULL, mp_str(""));
  long tag = (long)js_num(it, "tag", -1);
  ((void (*)(id, SEL, long))objc_msgSend)(
      item, sel_registerName("setTag:"), tag);
  if (!js_bool(it, "enabled", 1))
    ((void (*)(id, SEL, int))objc_msgSend)(
        item, sel_registerName("setEnabled:"), 0);
  ((void (*)(id, SEL, id))objc_msgSend)(
      item, sel_registerName("setView:"), v);
  if (t != NULL && !strcmp(t, "sub") && !scroll_mode) {
    id sub = new_menu(js_label(it));
    jsv *items = js_get(it, "items");
    if (items != NULL && items->t == 'a')
      for (int i = 0; i < items->nk; i++)
        mp_fill_item(sub, items->k[i], w, 0);
    ((void (*)(id, SEL, id))objc_msgSend)(
        item, sel_registerName("setSubmenu:"), sub);
    ((void (*)(id, SEL))objc_msgSend)(sub, sel_registerName("release"));
  }
  ((void (*)(id, SEL, id))objc_msgSend)(
      menu, sel_registerName("addItem:"), item);
  ((void (*)(id, SEL))objc_msgSend)(item, sel_registerName("release"));
  ((void (*)(id, SEL))objc_msgSend)(v, sel_registerName("release"));
}

static void mp_fill_item(id menu, jsv *it, double w, int scroll_ok) {
  mp_add_item(menu, it, w, 0);
  (void)scroll_ok;
}

/* scroll layout: every spec row becomes a LogseqMenuRowView inside one
   NSScrollView item — the tracker forwards events to them like any
   custom view */
static id mp_scroll_item(jsv *items, double w, double maxh) {
  mp_ensure_rowclass();
  double total = 0;
  for (int i = 0; i < items->nk; i++) total += mp_item_h(items->k[i]);
  if (total < 1) total = 1;
  ls_nsrect fr = {0, 0, w, total};
  id doc = ((id(*)(id, SEL, ls_nsrect))objc_msgSend)(
      mp_alloc("NSView"), sel_registerName("initWithFrame:"), fr);
  double y = total;
  for (int i = 0; i < items->nk; i++) {
    jsv *it = items->k[i];
    double h = mp_item_h(it);
    y -= h;
    const char *t = js_str(it, "t");
    id v;
    if (t != NULL && !strcmp(t, "sep")) {
      ls_nsrect lf = {12, y + h / 2.0 - 0.5, w - 24, 1.0};
      v = mp_row_view(it, w, h, 1);
      (void)lf;
    } else {
      v = mp_row_view(it, w, h, 1);
    }
    ls_nsrect rf = {0, y, w, h};
    ((void (*)(id, SEL, ls_nsrect))objc_msgSend)(
        v, sel_registerName("setFrame:"), rf);
    ((void (*)(id, SEL, id))objc_msgSend)(
        doc, sel_registerName("addSubview:"), v);
    ((void (*)(id, SEL))objc_msgSend)(v, sel_registerName("release"));
  }
  ls_nsrect sf = {0, 0, w, maxh};
  id scroll = ((id(*)(id, SEL, ls_nsrect))objc_msgSend)(
      mp_alloc("NSScrollView"), sel_registerName("initWithFrame:"), sf);
  ((void (*)(id, SEL, id))objc_msgSend)(
      scroll, sel_registerName("setDocumentView:"), doc);
  /* non-flipped documentView starts scrolled to its bottom */
  {
    mp_pt top = {0, total};
    ((void (*)(id, SEL, mp_pt))objc_msgSend)(
        doc, sel_registerName("scrollPoint:"), top);
  }
  ((void (*)(id, SEL, int))objc_msgSend)(
      scroll, sel_registerName("setHasVerticalScroller:"), 1);
  ((void (*)(id, SEL, int))objc_msgSend)(
      scroll, sel_registerName("setDrawsBackground:"), 0);
  ((void (*)(id, SEL))objc_msgSend)(doc, sel_registerName("release"));
  id item = ((id(*)(id, SEL, id, SEL, id))objc_msgSend)(
      mp_alloc("NSMenuItem"),
      sel_registerName("initWithTitle:action:keyEquivalent:"),
      mp_str(""), (SEL)NULL, mp_str(""));
  ((void (*)(id, SEL, id))objc_msgSend)(
      item, sel_registerName("setView:"), scroll);
  ((void (*)(id, SEL))objc_msgSend)(scroll, sel_registerName("release"));
  return item;
}

static void mp_pin_appearance(id view) {
  if (!mp_responds(view, "setAppearance:")) return;
  Class appcls = objc_getClass("NSAppearance");
  if (appcls == Nil) return;
  id ap = ((id(*)(Class, SEL, id))objc_msgSend)(
      appcls, sel_registerName("appearanceNamed:"),
      mp_str(menu_dark ? "NSAppearanceNameDarkAqua"
                      : "NSAppearanceNameAqua"));
  if (ap != nil)
    ((void (*)(id, SEL, id))objc_msgSend)(
        view, sel_registerName("setAppearance:"), ap);
}

static void mp_pin_appearance_deep(id view) {
  if (view == nil) return;
  mp_pin_appearance(view);
  if (!mp_responds(view, "subviews")) return;
  id subs = ((id(*)(id, SEL))objc_msgSend)(
      view, sel_registerName("subviews"));
  if (subs == nil) return;
  unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(
      subs, sel_registerName("count"));
  for (unsigned long i = 0; i < n; i++)
    mp_pin_appearance_deep(((id(*)(id, SEL, unsigned long))objc_msgSend)(
        subs, sel_registerName("objectAtIndex:"), i));
}

/* NSMenu isn't an NSView — pin the appearance on every item's view so
   semantic colors (labelColor etc.) follow the app theme */
static void mp_pin_menu_appearance(id menu) {
  mp_pin_appearance(menu); /* NSMenu has setAppearance: on recent SDKs;
                              the respondsToSelector check keeps it
                              safe everywhere */
  if (!mp_responds(menu, "itemArray")) return;
  id items = ((id(*)(id, SEL))objc_msgSend)(
      menu, sel_registerName("itemArray"));
  if (items == nil) return;
  unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(
      items, sel_registerName("count"));
  for (unsigned long i = 0; i < n; i++) {
    id item = ((id(*)(id, SEL, unsigned long))objc_msgSend)(
        items, sel_registerName("objectAtIndex:"), i);
    id v = ((id(*)(id, SEL))objc_msgSend)(
        item, sel_registerName("view"));
    if (v != nil) mp_pin_appearance_deep(v);
    id sub = ((id(*)(id, SEL))objc_msgSend)(
        item, sel_registerName("submenu"));
    if (sub != nil) mp_pin_menu_appearance(sub);
  }
}

/* build an NSMenu for a spec items array; scroll_mode forces the
   single-scroll-item layout */
static id mp_build(jsv *items, double w, int scroll_mode, double maxh) {
  id menu = new_menu(menu_nsstr(""));
  ((void (*)(id, SEL, double))objc_msgSend)(
      menu, sel_registerName("setMinimumWidth:"), w);
  if (scroll_mode) {
    id item = mp_scroll_item(items, w, maxh);
    ((void (*)(id, SEL, id))objc_msgSend)(
        menu, sel_registerName("addItem:"), item);
    ((void (*)(id, SEL))objc_msgSend)(item,
                                     sel_registerName("release"));
    return menu;
  }
  for (int i = 0; i < items->nk; i++)
    mp_fill_item(menu, items->k[i], w, 1);
  /* NSMenu appearance drives the window chrome (padding around the
     items); label/secondary colors inside views follow the per-view
     appearance pin applied by mp_pin_appearance_deep below */
  return menu;
}

static double mp_measure_w(jsv *items, id attrs, id kattrs) {
  double w = 200.0;
  for (int i = 0; i < items->nk; i++) {
    double iw = mp_item_w(items->k[i], attrs, kattrs);
    if (iw > w) w = iw;
  }
  if (w > 340.0) w = 340.0;
  return w;
}

static id mp_key_win(void) {
  id app = ((id(*)(id, SEL))objc_msgSend)(
      (id)objc_getClass("NSApplication"),
      sel_registerName("sharedApplication"));
  id win = ((id(*)(id, SEL))objc_msgSend)(app,
                                         sel_registerName("keyWindow"));
  if (win == nil)
    win = ((id(*)(id, SEL))objc_msgSend)(
        app, sel_registerName("mainWindow"));
  return win;
}

static mp_pt mp_view_pt(id view, CGRect bounds, double x, double y) {
  bool flipped = ((bool (*)(id, SEL))objc_msgSend)(
      view, sel_registerName("isFlipped"));
  return (mp_pt){bounds.origin.x + x,
                 bounds.origin.y + (flipped ? y : bounds.size.height - y)};
}

/* Convert an app top-left-origin point into a window point. */
static mp_pt mp_win_pt(id cv, double app_x, double app_top_y) {
  mp_pt pv = mp_view_pt(cv, logseq_get_rect(cv, "bounds"), app_x, app_top_y);
  return ((mp_pt(*)(id, SEL, mp_pt, id))objc_msgSend)(
      cv, sel_registerName("convertPoint:toView:"), pv, nil);
}

/* run the menu synchronously at a window point; synthesizes a
   right-mouse event for popUpContextMenu:withEvent:forView: */
static void mp_show_popup(id menu, mp_pt wpt, id win, id cv) {
  long wnum = win ? (long)((long(*)(id, SEL))objc_msgSend)(
                        win, sel_registerName("windowNumber"))
                  : 0;
  id ev = ((id(*)(id, SEL, unsigned long, mp_pt, unsigned long, double,
                  long, id, long, long, float))objc_msgSend)(
      (id)objc_getClass("NSEvent"),
      sel_registerName("mouseEventWithType:location:modifierFlags:"
                       "timestamp:windowNumber:context:eventNumber:"
                       "clickCount:pressure:"),
      3ul /* NSRightMouseDown */, wpt, 0ul, 0.0, wnum, nil, 0l, 1l,
      1.0f);
  ((int (*)(id, SEL, id, id, id))objc_msgSend)(
      (id)objc_getClass("NSMenu"),
      sel_registerName("popUpContextMenu:withEvent:forView:"), menu,
      ev, cv);
}

static void mp_select_native_item(id self, SEL cmd, id item) {
  (void)self;
  (void)cmd;
  mp_sel = ((long (*)(id, SEL))objc_msgSend)(item, sel_registerName("tag"));
  unsigned long flags = ((unsigned long (*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSEvent"), sel_registerName("modifierFlags"));
  mp_selected_modifiers = ((flags & (1ul << 18)) ? 1 : 0)  /* Control */
                        | ((flags & (1ul << 17)) ? 2 : 0)  /* Shift */
                        | ((flags & (1ul << 20)) ? 4 : 0); /* Command */
}

static id mp_native_items(jsv *items, id title, id target) {
  id menu = new_menu(title);
  ((void (*)(id, SEL, int))objc_msgSend)(menu, sel_registerName("setAutoenablesItems:"), 0);
  if (items == NULL || items->t != 'a') return menu;
  for (int i = 0; i < items->nk; i++) {
    jsv *entry = items->k[i];
    const char *kind = js_str(entry, "t");
    if (kind == NULL) continue;
    if (!strcmp(kind, "sep")) {
      menu_add_sep(menu);
      continue;
    }
    id label = js_label(entry);
    int submenu = !strcmp(kind, "sub");
    id item = ((id (*)(id, SEL, id, SEL, id))objc_msgSend)(
        mp_alloc("NSMenuItem"), sel_registerName("initWithTitle:action:keyEquivalent:"),
        label, submenu ? NULL : sel_registerName("choose:"), mp_str(""));
    ((void (*)(id, SEL, int))objc_msgSend)(item, sel_registerName("setEnabled:"),
        js_bool(entry, "enabled", 1));
    ((void (*)(id, SEL, long))objc_msgSend)(item, sel_registerName("setState:"),
        js_bool(entry, "checked", 0) ? 1l : 0l);
    id icon = mp_icon(entry);
    if (icon != nil)
      ((void (*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setImage:"), icon);
    if (submenu) {
      id nested = mp_native_items(js_get(entry, "items"), label, target);
      ((void (*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setSubmenu:"), nested);
      ((void (*)(id, SEL))objc_msgSend)(nested, sel_registerName("release"));
    } else {
      ((void (*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setTarget:"), target);
      ((void (*)(id, SEL, long))objc_msgSend)(item, sel_registerName("setTag:"),
          (long)js_num(entry, "tag", -1));
    }
    ((void (*)(id, SEL, id))objc_msgSend)(menu, sel_registerName("addItem:"), item);
    ((void (*)(id, SEL))objc_msgSend)(item, sel_registerName("release"));
  }
  return menu;
}

static void mp_show_anchored(id menu, id view, jsv *anchor) {
  CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(menu, sel_registerName("size"));
  CGRect bounds = logseq_get_rect(view, "bounds");
  double x = js_num(anchor, "x", 0), y = js_num(anchor, "y", 0);
  double w = js_num(anchor, "width", 0), h = js_num(anchor, "height", 0);
  double offset = js_num(anchor, "offset", 0);
  double align_offset = js_num(anchor, "align_offset", 0);
  const char *side = js_str(anchor, "side"), *align = js_str(anchor, "align");
  bool left = side && !strcmp(side, "left");
  bool horizontal = left || (side && !strcmp(side, "right"));
  bool place_before = left || (side && !strcmp(side, "above"));
  double start = horizontal ? x : y;
  double finish = start + (horizontal ? w : h);
  double extent = horizontal ? size.width : size.height;
  double before = start - offset;
  double after = (horizontal ? bounds.size.width : bounds.size.height) - finish - offset;
  double preferred = place_before ? before : after;
  double opposite = place_before ? after : before;
  if (extent > preferred && opposite > preferred) place_before = !place_before;
  double main = place_before ? before - extent : finish + offset;
  double cross_start = horizontal ? y : x;
  double cross_slack = horizontal ? h - size.height : w - size.width;
  double cross = cross_start + align_offset;
  if (align && (!strcmp(align, "center") || !strcmp(align, "middle")))
    cross += cross_slack / 2.0;
  else if (align && !strcmp(align, "end"))
    cross = cross_start + cross_slack - align_offset;

  x = fmax(0, fmin(horizontal ? main : cross, bounds.size.width - size.width));
  y = fmax(0, fmin(horizontal ? cross : main, bounds.size.height - size.height));
  /* AppKit places the content frame's top-right corner in RTL views. */
  if (((long (*)(id, SEL))objc_msgSend)(view, sel_registerName("userInterfaceLayoutDirection")) == 1)
    x += size.width;
  mp_pt point = mp_view_pt(view, bounds, x, y);
  ((bool (*)(id, SEL, id, mp_pt, id))objc_msgSend)(
      menu, sel_registerName("popUpMenuPositioningItem:atLocation:inView:"), nil, point, view);
}

static int mp_show_native_items(jsv *items, double x, double y, jsv *anchor) {
  id window = mp_key_win();
  if (window == nil) return -1;
  id view = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  if (view == nil) return -1;
  static Class target_class;
  if (target_class == Nil) {
    target_class = objc_allocateClassPair(objc_getClass("NSObject"), "LogseqNativePopupTarget", 0);
    class_addMethod(target_class, sel_registerName("choose:"), (IMP)mp_select_native_item, "v@:@");
    objc_registerClassPair(target_class);
  }
  id target = ((id (*)(Class, SEL))objc_msgSend)(target_class, sel_registerName("new"));
  id menu = mp_native_items(items, mp_str(""), target);
  mp_pin_menu_appearance(menu);
  mp_sel = -1;
  mp_selected_modifiers = 0;
  if (anchor != NULL && anchor->t == 'o') mp_show_anchored(menu, view, anchor);
  else mp_show_popup(menu, mp_win_pt(view, x, y), window, view);
  ((void (*)(id, SEL))objc_msgSend)(menu, sel_registerName("release"));
  ((void (*)(id, SEL))objc_msgSend)(target, sel_registerName("release"));
  return (int)mp_sel;
}

static int mp_popup(jsv *root) {
  jsv *items = js_get(root, "items");
  if (items == NULL || items->t != 'a' || items->nk == 0) return -1;
  double cx = js_num(root, "cx", 0);
  double cy = js_num(root, "cy", 0);
  if (js_bool(root, "standard", 0))
    return mp_show_native_items(items, cx, cy, js_get(root, "anchor"));
  double atop = js_num(root, "atop", cy);
  int flip = js_bool(root, "flip", 0);
  double maxh = js_num(root, "max_h", 400.0);

  id attrs = mp_attr(mp_font(13.0), mp_label_color());
  id kattrs = mp_attr(mp_font(11.0), mp_dim_color());
  double w = mp_measure_w(items, attrs, kattrs);

  double total = 0;
  for (int i = 0; i < items->nk; i++) total += mp_item_h(items->k[i]);
  int scroll_mode = total > maxh;

  mp_sel = -1;
  mp_repop = NULL;
  for (;;) {
    id menu = mp_build(items, w, scroll_mode, maxh);
    if (menu == nil) return -1;
    mp_pin_menu_appearance(menu);
    ((void (*)(id, SEL))objc_msgSend)(menu,
                                     sel_registerName("sizeToFit"));
    typedef struct {
      double w, h;
    } SZ;
    SZ ms = ((SZ(*)(id, SEL))objc_msgSend)(menu,
                                          sel_registerName("size"));
    double menu_h = scroll_mode ? maxh + 10.0 : ms.h;
    double top_y = flip ? atop - menu_h : cy;
    id win = mp_key_win();
    id cv = win ? ((id(*)(id, SEL))objc_msgSend)(
                      win, sel_registerName("contentView"))
                : nil;
    mp_repop = NULL;
    mp_current_menu = menu;
    if (cv != nil) {
      mp_pt pw = mp_win_pt(cv, cx - w / 2.0, top_y);
      mp_show_popup(menu, pw, win, cv);
    }
    mp_current_menu = NULL;
    ((void (*)(id, SEL))objc_msgSend)(menu,
                                     sel_registerName("release"));
    if (mp_sel >= 0 || mp_repop == NULL) break;
    /* a scroll-mode "sub" row asked for a fresh popup where it sat */
    items = mp_repop;
    id menu2 = mp_build(items, mp_measure_w(items, attrs, kattrs), 0,
                        maxh);
    mp_pin_menu_appearance(menu2);
    ((void (*)(id, SEL))objc_msgSend)(menu2,
                                     sel_registerName("sizeToFit"));
    mp_pt rsp = {mp_repop_x, mp_repop_y};
    mp_pt rwp = ((mp_pt(*)(id, SEL, mp_pt))objc_msgSend)(
        win, sel_registerName("convertPointFromScreen:"), rsp);
    mp_current_menu = menu2;
    mp_show_popup(menu2, rwp, win, cv);
    mp_current_menu = NULL;
    ((void (*)(id, SEL))objc_msgSend)(menu2,
                                     sel_registerName("release"));
    break;
  }
  return (int)mp_sel;
}

extern int logseq_popup_text_menu(void *, double, double, CFStringRef, void *);

CAMLprim value logseq_native_text_menu(value window_v, value x, value y, value text, value editing) {
  CAMLparam5(window_v, x, y, text, editing);
  id window = (id)logseq_cocoa_window(SDL_GetWindowFromID(Int_val(window_v)));
  if (!window) caml_invalid_argument("Text menu requires a live window");
  id view = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
  mp_pt point = mp_win_pt(view, Double_val(x), Double_val(y));
  CFStringRef selection = CFStringCreateWithBytes(NULL, Bytes_val(text),
      caml_string_length(text), kCFStringEncodingUTF8, false);
  if (!selection) caml_invalid_argument("Invalid UTF-8 in text selection");
  /* Quick Capture has no application menu bar. Build its commands using
     the same dispatcher as the main window, without installing a bar. */
  id edit = nil;
  if (Bool_val(editing)) {
    ensure_menu_target();
    edit = new_menu(menu_nsstr(""));
    menu_add_edit_items(edit, false);
  }
  caml_enter_blocking_section();
  int copy = logseq_popup_text_menu(window, point.x, point.y, selection, edit);
  if (edit) ((void (*)(id, SEL))objc_msgSend)(edit, sel_registerName("release"));
  CFRelease(selection);
  caml_leave_blocking_section();
  CAMLreturn(Val_bool(copy));
}

/* OCaml entry: menu spec -> selected tag (or -1) */
CAMLprim value logseq_native_menu_popup(value spec_v) {
  CAMLparam1(spec_v);
  jsv *root = menu_value(spec_v);
  caml_enter_blocking_section();
  void *pool = objc_autoreleasePoolPush();
  int sel = mp_popup(root);
  objc_autoreleasePoolPop(pool);
  js_free(root);
  caml_leave_blocking_section();
  CAMLreturn(Val_int(sel));
}

CAMLprim value logseq_native_menu_selected_modifiers(value unit) {
  (void)unit;
  return Val_int(mp_selected_modifiers);
}

#elif defined(__linux__) || defined(_WIN32)

CAMLprim value logseq_native_memory_usage(value unit_v) {
  (void)unit_v;
  caml_failwith("Physical footprint inspection requires macOS");
}

CAMLprim value logseq_native_window_presentable(value id_v) {
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  if (!window) caml_invalid_argument("Presentation requires a live window");
  SDL_WindowFlags flags = SDL_GetWindowFlags(window);
  return Val_bool(!(flags & (SDL_WINDOW_HIDDEN | SDL_WINDOW_MINIMIZED)));
}

CAMLprim value logseq_native_set_metal_layer_style(value id_v, value scale_v, value rgba_v) {
  (void)id_v; (void)scale_v; (void)rgba_v;
  caml_failwith("Metal layer style requires macOS");
}

CAMLprim value logseq_native_input_chain(value id_v) {
  (void)id_v;
  caml_failwith("logseq_native: AppKit responder inspection requires macOS");
}


CAMLprim value logseq_native_software_begin(value id, value dimensions) {
  (void)id; (void)dimensions; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_shift(value id, value delta) {
  (void)id; (void)delta; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_tile(value id, value tile) {
  (void)id; (void)tile; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_present(value id, value overlays) {
  (void)overlays;
  (void)id; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_owned_bytes(value id) {
  (void)id; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_image_ids(value id) {
  (void)id;
  caml_invalid_argument("Software presentation requires macOS");
}
CAMLprim value logseq_native_software_read(value id) {
  (void)id; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_composite(value id) {
  (void)id; caml_failwith("Software composition readback requires macOS");
}
CAMLprim value logseq_native_software_hit(value id) {
  (void)id; caml_failwith("CoreGraphics presentation requires macOS");
}
CAMLprim value logseq_native_software_dispose(value id) {
  (void)id; return Val_unit;
}

#if defined(__linux__)
#include <fontconfig/fontconfig.h>
#endif

/* SDL and the window manager own activation and decorations on Linux and Windows.
   AppKit-only chrome has no corresponding work on this host. */
CAMLprim value logseq_native_activate(value unit) {
  (void)unit;
  return Val_unit;
}

CAMLprim value logseq_native_test_titlebar_click(value id_v) {
  (void)id_v;
  caml_failwith("Cocoa titlebar click tests require macOS");
}

CAMLprim value logseq_native_test_control_gesture(value id_v, value x_v, value y_v) {
  (void)id_v; (void)x_v; (void)y_v;
  caml_failwith("Cocoa control gesture tests require macOS");
}

CAMLprim value logseq_native_test_titlebar_press(value id_v, value x_v, value y_v) {
  (void)id_v; (void)x_v; (void)y_v;
  caml_failwith("Cocoa titlebar press tests require macOS");
}

CAMLprim value logseq_native_titlebar_blend(value unit) {
  (void)unit;
  return Val_unit;
}

CAMLprim value logseq_native_titlebar_insets(value id_v, value header_height_v) {
  CAMLparam2(id_v, header_height_v);
  CAMLlocal1(out);
  (void)id_v; (void)header_height_v;
  out = caml_alloc_tuple(3);
  Store_field(out, 0, caml_copy_double(0.));
  Store_field(out, 1, caml_copy_double(0.));
  Store_field(out, 2, caml_copy_double(0.));
  CAMLreturn(out);
}

CAMLprim void logseq_native_metal_noanim(value id_v) {
  (void)id_v;
}

#if defined(__linux__)
CAMLprim value logseq_native_register_fonts(value directory) {
  CAMLparam1(directory);
  FcConfig *config = FcConfigGetCurrent();
  if (config == NULL ||
      !FcConfigAppFontAddDir(config, (const FcChar8 *)String_val(directory))) {
    caml_failwith("logseq_native: unable to register bundled fonts");
  }
  CAMLreturn(Val_unit);
}

/* Per-file registration for portable theme packages. fontconfig offers
   no removal API, so a file stays resolvable for the process lifetime;
   the OCaml layer documents that degradation. Registration itself is
   best-effort: an unreadable or malformed file must not fail the theme
   activation it rides on. */
CAMLprim value logseq_native_register_font_file(value path_v) {
  CAMLparam1(path_v);
  FcConfig *config = FcConfigGetCurrent();
  if (config != NULL)
    FcConfigAppFontAddFile(config, (const FcChar8 *)String_val(path_v));
  CAMLreturn(Val_unit);
}
#endif

CAMLprim value logseq_native_window_opaque(value window) {
  (void)window;
  caml_failwith("logseq_native: AppKit window inspection requires macOS");
}

CAMLprim value logseq_native_has_sidebar_material(value window) {
  (void)window;
  caml_failwith("logseq_native: AppKit material inspection requires macOS");
}

CAMLprim value logseq_native_menu_theme(value dark) {
  (void)dark;
  return Val_unit;
}

/* Linux and Windows render menus through LUI. */
CAMLprim value logseq_native_install_menus(value unit) {
  (void)unit;
  caml_failwith("logseq_native: AppKit menus require macOS");
}

CAMLprim value logseq_native_close_menu_keys(value tab, value window) {
  (void)tab;
  (void)window;
  caml_failwith("logseq_native: AppKit menus require macOS");
}

CAMLprim value logseq_native_app_op(value tag) {
  (void)tag;
  caml_failwith("logseq_native: AppKit application actions require macOS");
}

CAMLprim value logseq_native_text_menu(value window_v, value x, value y, value text, value editing) {
  (void)window_v; (void)x; (void)y; (void)text; (void)editing;
  caml_invalid_argument("AppKit text menus require macOS");
}

CAMLprim value logseq_native_menu_popup(value spec) {
  (void)spec;
  caml_failwith("logseq_native: AppKit menu popups require macOS");
}

CAMLprim value logseq_native_menu_selected_modifiers(value unit) {
  (void)unit;
  return Val_int(0);
}

#endif

#if defined(_WIN32)
CAMLprim value logseq_windows_set_app_name(value title) {
  if (!SDL_SetAppMetadata(String_val(title), NULL, "com.logseq.native.experimental"))
    caml_failwith(SDL_GetError());
  return Val_unit;
}

CAMLprim value logseq_windows_set_window_title(value title) {
  int count;
  SDL_Window **windows = SDL_GetWindows(&count);
  bool success = windows && count > 0 && SDL_SetWindowTitle(windows[0], String_val(title));
  SDL_free(windows);
  return Val_bool(success);
}

static HGLOBAL logseq_clipboard_copy(const void *bytes, size_t size) {
  HGLOBAL handle = GlobalAlloc(GMEM_MOVEABLE, size ? size : 1);
  if (!handle) return NULL;
  void *destination = GlobalLock(handle);
  if (!destination) {
    GlobalFree(handle);
    return NULL;
  }
  memcpy(destination, bytes, size);
  if (!size) *(char *)destination = '\0';
  GlobalUnlock(handle);
  return handle;
}

static HGLOBAL logseq_clipboard_html(value html) {
  const char header[] =
    "Version:1.0\r\nStartHTML:%010llu\r\nEndHTML:%010llu\r\n"
    "StartFragment:%010llu\r\nEndFragment:%010llu\r\n";
  const char prefix[] = "<html><body><!--StartFragment-->";
  const char suffix[] = "<!--EndFragment--></body></html>";
  const size_t length = caml_string_length(html);
  char offsets[128];
  const int header_size = snprintf(offsets, sizeof offsets, header, 0ULL, 0ULL, 0ULL, 0ULL);
  if (header_size < 0 || (size_t)header_size >= sizeof offsets) return NULL;
  const size_t start = (size_t)header_size;
  const size_t fragment = start + sizeof prefix - 1;
  const size_t end_fragment = fragment + length;
  const size_t end = end_fragment + sizeof suffix - 1;
  if (end > 9999999999ULL) return NULL;
  if (snprintf(offsets, sizeof offsets, header, (unsigned long long)start,
               (unsigned long long)end, (unsigned long long)fragment,
               (unsigned long long)end_fragment) != header_size) return NULL;

  HGLOBAL handle = GlobalAlloc(GMEM_MOVEABLE, end + 1);
  if (!handle) return NULL;
  char *destination = GlobalLock(handle);
  if (!destination) {
    GlobalFree(handle);
    return NULL;
  }
  memcpy(destination, offsets, start);
  memcpy(destination + start, prefix, sizeof prefix - 1);
  memcpy(destination + fragment, String_val(html), length);
  memcpy(destination + end_fragment, suffix, sizeof suffix);
  GlobalUnlock(handle);
  return handle;
}

CAMLprim value logseq_windows_write_block_formats(value text, value html, value logseq,
    value include_logseq_v) {
  bool include_logseq = Bool_val(include_logseq_v);
  SDL_Window **windows = SDL_GetWindows(NULL);
  HWND hwnd = windows && windows[0]
    ? SDL_GetPointerProperty(SDL_GetWindowProperties(windows[0]),
                             SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL) : NULL;
  SDL_free(windows);
  if (!hwnd) return Val_false;

  const UINT formats[] = {CF_UNICODETEXT, RegisterClipboardFormatW(L"HTML Format"),
                          include_logseq ? RegisterClipboardFormatW(L"application/logseq") : 0};
  if (!formats[1] || (include_logseq && !formats[2])) return Val_false;
  char *wide = SDL_iconv_string("UTF-16LE", "UTF-8", String_val(text),
                                caml_string_length(text) + 1);
  if (!wide) return Val_false;
  const WCHAR *text_utf16 = (const WCHAR *)wide;
  HGLOBAL data[] = {
    logseq_clipboard_copy(text_utf16, (wcslen(text_utf16) + 1) * sizeof(WCHAR)),
    logseq_clipboard_html(html),
    include_logseq ? logseq_clipboard_copy(String_val(logseq), caml_string_length(logseq)) : NULL,
  };
  SDL_free(wide);

  const size_t format_count = include_logseq ? 3 : 2;
  bool ok = false;
  if (data[0] && data[1] && (!include_logseq || data[2]) && OpenClipboard(hwnd)) {
    ok = EmptyClipboard();
    for (size_t i = 0; ok && i < format_count; i++) {
      ok = SetClipboardData(formats[i], data[i]) != NULL;
      if (ok) data[i] = NULL;
    }
    CloseClipboard();
  }
  for (size_t i = 0; i < 3; i++)
    if (data[i]) GlobalFree(data[i]);
  return Val_bool(ok);
}
#endif

/* Exercise AppKit menu dispatch from both runtime states used by SDL. */
CAMLprim value logseq_native_test_menu_action(value tag, value unlocked) {
  CAMLparam2(tag, unlocked);
#ifdef __APPLE__
  if (logseq_menu_target == nil)
    caml_invalid_argument("Native menu target is not installed");
  id sender = ((id(*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSMenuItem"), sel_registerName("new"));
  ((void(*)(id, SEL, long))objc_msgSend)(sender, sel_registerName("setTag:"), Long_val(tag));
  id app = ((id(*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  bool release = Bool_val(unlocked);
  if (release) caml_release_runtime_system();
  bool sent = ((bool(*)(id, SEL, SEL, id, id))objc_msgSend)(app,
      sel_registerName("sendAction:to:from:"), sel_registerName("logseqMenuAction:"),
      logseq_menu_target, sender);
  if (release) caml_acquire_runtime_system();
  ((void(*)(id, SEL))objc_msgSend)(sender, sel_registerName("release"));
  if (!sent) caml_failwith("Native menu action was not dispatched");
#else
  caml_invalid_argument("Native menu dispatch requires macOS");
#endif
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_test_menu_key_action(value tag, value key,
                                                 value item_mods, value chars,
                                                 value event_mods) {
  CAMLparam5(tag, key, item_mods, chars, event_mods);
#ifdef __APPLE__
  id pool = ((id(*)(id, SEL))objc_msgSend)(
      menu_alloc(objc_getClass("NSAutoreleasePool")), sel_registerName("init"));
  id sender = ((id(*)(Class, SEL))objc_msgSend)(
      objc_getClass("NSMenuItem"), sel_registerName("new"));
  ((void(*)(id, SEL, long))objc_msgSend)(sender, sel_registerName("setTag:"), Long_val(tag));
  ((void(*)(id, SEL, id))objc_msgSend)(sender, sel_registerName("setKeyEquivalent:"), menu_nsstr(String_val(key)));
  ((void(*)(id, SEL, unsigned long))objc_msgSend)(sender,
      sel_registerName("setKeyEquivalentModifierMask:"), Long_val(item_mods));
  id text = menu_nsstr(String_val(chars));
  id event = ((id(*)(Class, SEL, unsigned long, CGPoint, unsigned long,
                    double, long, id, id, id, bool, unsigned short))objc_msgSend)(
      objc_getClass("NSEvent"),
      sel_registerName("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"),
      10, CGPointZero, Long_val(event_mods), 0., 0, nil, text, text, false, 0);
  if (event == nil) caml_failwith("Native test key event was not created");
  logseq_menu_dispatch(sender, event);
  ((void(*)(id, SEL))objc_msgSend)(sender, sel_registerName("release"));
  ((void(*)(id, SEL))objc_msgSend)(pool, sel_registerName("drain"));
#else
  caml_invalid_argument("Native menu dispatch requires macOS");
#endif
  CAMLreturn(Val_unit);
}

#if defined(__linux__)
static GSettings *gnome_settings;

static void selection_menu_activate(GObject *item, GObject *menu) {
  g_object_set_data(menu, "action", g_object_get_data(item, "action"));
}

typedef struct {
  GObject *menu;
  gboolean (*mapped)(GObject *);
  void (*destroy)(GObject *);
} SelectionMenuState;

static SelectionMenuState selection_menu_state = {0};

static void selection_menu_dispose(void) {
  if (selection_menu_state.menu != NULL) {
    selection_menu_state.destroy(selection_menu_state.menu);
    g_object_unref(selection_menu_state.menu);
    selection_menu_state.menu = NULL;
    selection_menu_state.mapped = NULL;
    selection_menu_state.destroy = NULL;
  }
}

CAMLprim value logseq_gtk_selection_menu_open(value items) {
  CAMLparam1(items);
  /* Lui_shell_linux has initialized GTK3 and loaded GTK/GDK globally.
     Check GDK as well as SDL: on XWayland they may use different backends. */
  GObject *(*display_default)(void) = dlsym(RTLD_DEFAULT, "gdk_display_get_default");
  GType (*x11_display_type)(void) = dlsym(RTLD_DEFAULT, "gdk_x11_display_get_type");
  if (!display_default || !x11_display_type ||
      !G_TYPE_CHECK_INSTANCE_TYPE(display_default(), x11_display_type()))
    CAMLreturn(Val_false);

  GObject *(*menu_new)(void) = dlsym(RTLD_DEFAULT, "gtk_menu_new");
  GObject *(*item_new)(const char *) = dlsym(RTLD_DEFAULT, "gtk_menu_item_new_with_label");
  void (*append)(GObject *, GObject *) = dlsym(RTLD_DEFAULT, "gtk_menu_shell_append");
  void (*show_all)(GObject *) = dlsym(RTLD_DEFAULT, "gtk_widget_show_all");
  void (*popup)(GObject *, void *, void *, void *, void *, guint, guint32) =
    dlsym(RTLD_DEFAULT, "gtk_menu_popup");
  gboolean (*mapped)(GObject *) = dlsym(RTLD_DEFAULT, "gtk_widget_get_mapped");
  void (*destroy)(GObject *) = dlsym(RTLD_DEFAULT, "gtk_widget_destroy");
  if (!menu_new || !item_new || !append || !show_all || !popup || !mapped || !destroy)
    CAMLreturn(Val_false);

  selection_menu_dispose();
  GObject *menu = g_object_ref_sink(menu_new());
  for (; Is_block(items); items = Field(items, 1)) {
    value pair = Field(items, 0);
    GObject *item = item_new(String_val(Field(pair, 1)));
    g_object_set_data(item, "action", GINT_TO_POINTER(Int_val(Field(pair, 0))));
    g_signal_connect_object(item, "activate", G_CALLBACK(selection_menu_activate), menu, 0);
    append(menu, item);
  }
  show_all(menu);
  /* SDL delivered the button release, so there is no current GDK event.
     GTK3 can position the menu at the X11 pointer without one. */
  popup(menu, NULL, NULL, NULL, NULL, 0, 0);
  if (!mapped(menu)) {
    destroy(menu);
    g_object_unref(menu);
    CAMLreturn(Val_false);
  }
  selection_menu_state.menu = menu;
  selection_menu_state.mapped = mapped;
  selection_menu_state.destroy = destroy;
  CAMLreturn(Val_true);
}

/* -1 means no active menu, 0 means still open, -2 means dismissed, and a
   positive value is the chosen SDL scancode. GTK work stays in the owner
   thread because the host loop polls this entry once per frame. */
CAMLprim value logseq_gtk_selection_menu_poll(value unit_v) {
  CAMLparam1(unit_v);
  if (selection_menu_state.menu == NULL) CAMLreturn(Val_int(-1));
  for (int i = 0; i < 8 && g_main_context_iteration(NULL, FALSE); i++);
  int action = GPOINTER_TO_INT(g_object_get_data(selection_menu_state.menu, "action"));
  if (action == 0 && selection_menu_state.mapped(selection_menu_state.menu))
    CAMLreturn(Val_int(0));
  selection_menu_dispose();
  CAMLreturn(Val_int(action == 0 ? -2 : action));
}

CAMLprim value logseq_gtk_selection_menu_cancel(value unit_v) {
  CAMLparam1(unit_v);
  gboolean active = selection_menu_state.menu != NULL;
  selection_menu_dispose();
  CAMLreturn(Val_bool(active));
}

/* GTK3 aborts during chooser construction if this schema is absent. */
CAMLprim value logseq_has_chooser_schema(value unit_v) {
  GSettingsSchemaSource *source = g_settings_schema_source_get_default();
  if (!source) return Val_false;
  g_autoptr(GSettingsSchema) schema =
      g_settings_schema_source_lookup(source, "org.gtk.Settings.FileChooser", TRUE);
  return Val_bool(schema != NULL);
}

/* XDG Desktop Portal org.freedesktop.portal.Settings client over dynamically
   loaded libdbus-1.so.3 (no libdbus dev headers or GLib/GTK dependency). */
typedef struct LogseqDBusConnection LogseqDBusConnection;
typedef struct LogseqDBusMessage LogseqDBusMessage;

typedef struct {
  const char *name;
  const char *message;
  unsigned int dummy1 : 1;
  unsigned int dummy2 : 1;
  unsigned int dummy3 : 1;
  unsigned int dummy4 : 1;
  unsigned int dummy5 : 1;
  void *padding1;
  void *extra_pad;
} LogseqDBusError;

typedef struct {
  void *dummy1;
  void *dummy2;
  uint32_t dummy3;
  int dummy4;
  int dummy5;
  int dummy6;
  int dummy7;
  int dummy8;
  int dummy9;
  int dummy10;
  int dummy11;
  int pad1;
  void *pad2;
  void *pad3;
  void *extra_pad[2];
} LogseqDBusMessageIter;

#define LOGSEQ_DBUS_TYPE_UINT32              ((int)'u')
#define LOGSEQ_DBUS_TYPE_STRING              ((int)'s')
#define LOGSEQ_DBUS_TYPE_VARIANT             ((int)'v')
#define LOGSEQ_DBUS_MESSAGE_TYPE_METHOD_RETURN 2
#define LOGSEQ_DBUS_MESSAGE_TYPE_SIGNAL        4
#define LOGSEQ_PORTAL_TIMEOUT_MS             250

static const char LOGSEQ_PORTAL_BUS_NAME[] = "org.freedesktop.portal.Desktop";
static const char LOGSEQ_PORTAL_OBJECT_PATH[] = "/org/freedesktop/portal/desktop";
static const char LOGSEQ_PORTAL_SETTINGS_IFACE[] = "org.freedesktop.portal.Settings";
static const char LOGSEQ_PORTAL_APPEARANCE_NS[] = "org.freedesktop.appearance";
static const char LOGSEQ_PORTAL_MATCH_RULE[] =
    "type='signal',sender='org.freedesktop.portal.Desktop',"
    "interface='org.freedesktop.portal.Settings',member='SettingChanged',"
    "path='/org/freedesktop/portal/desktop'";
static const char LOGSEQ_PORTAL_OWNER_MATCH_RULE[] =
    "type='signal',sender='org.freedesktop.DBus',"
    "interface='org.freedesktop.DBus',member='NameOwnerChanged',"
    "path='/org/freedesktop/DBus',arg0='org.freedesktop.portal.Desktop'";

typedef struct {
  void *handle;
  bool loaded;
  bool failed;
  LogseqDBusConnection *(*connection_open_private)(const char *, LogseqDBusError *);
  void (*connection_close)(LogseqDBusConnection *);
  void (*connection_unref)(LogseqDBusConnection *);
  void (*connection_set_exit_on_disconnect)(LogseqDBusConnection *, int);
  int (*connection_get_is_connected)(LogseqDBusConnection *);
  void (*connection_flush)(LogseqDBusConnection *);
  int (*connection_read_write)(LogseqDBusConnection *, int);
  LogseqDBusMessage *(*connection_pop_message)(LogseqDBusConnection *);
  LogseqDBusMessage *(*connection_send_with_reply_and_block)(
      LogseqDBusConnection *, LogseqDBusMessage *, int, LogseqDBusError *);
  int (*bus_register)(LogseqDBusConnection *, LogseqDBusError *);
  void (*bus_add_match)(LogseqDBusConnection *, const char *, LogseqDBusError *);
  LogseqDBusMessage *(*message_new_method_call)(
      const char *, const char *, const char *, const char *);
  void (*message_unref)(LogseqDBusMessage *);
  int (*message_get_type)(LogseqDBusMessage *);
  int (*message_is_signal)(LogseqDBusMessage *, const char *, const char *);
  const char *(*message_get_path)(LogseqDBusMessage *);
  const char *(*message_get_sender)(LogseqDBusMessage *);
  int (*message_iter_init)(LogseqDBusMessage *, LogseqDBusMessageIter *);
  int (*message_iter_get_arg_type)(LogseqDBusMessageIter *);
  void (*message_iter_get_basic)(LogseqDBusMessageIter *, void *);
  int (*message_iter_next)(LogseqDBusMessageIter *);
  void (*message_iter_recurse)(LogseqDBusMessageIter *, LogseqDBusMessageIter *);
  void (*message_iter_init_append)(LogseqDBusMessage *, LogseqDBusMessageIter *);
  int (*message_iter_append_basic)(LogseqDBusMessageIter *, int, const void *);
  void (*error_init)(LogseqDBusError *);
  void (*error_free)(LogseqDBusError *);
  int (*error_is_set)(const LogseqDBusError *);
} LogseqPortalDBus;

typedef struct {
  int initialized;
  int color_scheme;    /* -1 = unknown/no preference, 0 = light, 1 = dark */
  int reduced_motion;  /* -1 = unknown, 0 = no preference, 1 = reduced motion */
  bool use_legacy_read;
  char owner[256];     /* Unique D-Bus name currently owning org.freedesktop.portal.Desktop */
  LogseqDBusConnection *conn;
} LogseqPortalState;

enum {
  LOGSEQ_PORTAL_READ_OK = 0,
  LOGSEQ_PORTAL_READ_NOT_FOUND = 1,
  LOGSEQ_PORTAL_READ_UNKNOWN_METHOD = 2,
  LOGSEQ_PORTAL_READ_UNAVAILABLE = 3
};

static pthread_mutex_t portal_mutex = PTHREAD_MUTEX_INITIALIZER;
static LogseqPortalDBus portal_dbus = {0};
static LogseqPortalState portal_state = {
  .initialized = 0,
  .color_scheme = -1,
  .reduced_motion = -1,
  .use_legacy_read = false,
  .conn = NULL,
};

static bool portal_load_dbus_locked(void) {
  if (portal_dbus.loaded) return true;
  if (portal_dbus.failed) return false;
  void *handle = dlopen("libdbus-1.so.3", RTLD_NOW | RTLD_LOCAL);
  if (!handle) {
    portal_dbus.failed = true;
    return false;
  }
  portal_dbus.handle = handle;
  portal_dbus.connection_open_private = dlsym(handle, "dbus_connection_open_private");
  portal_dbus.connection_close = dlsym(handle, "dbus_connection_close");
  portal_dbus.connection_unref = dlsym(handle, "dbus_connection_unref");
  portal_dbus.connection_set_exit_on_disconnect =
      dlsym(handle, "dbus_connection_set_exit_on_disconnect");
  portal_dbus.connection_get_is_connected =
      dlsym(handle, "dbus_connection_get_is_connected");
  portal_dbus.connection_flush = dlsym(handle, "dbus_connection_flush");
  portal_dbus.connection_read_write = dlsym(handle, "dbus_connection_read_write");
  portal_dbus.connection_pop_message = dlsym(handle, "dbus_connection_pop_message");
  portal_dbus.connection_send_with_reply_and_block =
      dlsym(handle, "dbus_connection_send_with_reply_and_block");
  portal_dbus.bus_register = dlsym(handle, "dbus_bus_register");
  portal_dbus.bus_add_match = dlsym(handle, "dbus_bus_add_match");
  portal_dbus.message_new_method_call = dlsym(handle, "dbus_message_new_method_call");
  portal_dbus.message_unref = dlsym(handle, "dbus_message_unref");
  portal_dbus.message_get_type = dlsym(handle, "dbus_message_get_type");
  portal_dbus.message_is_signal = dlsym(handle, "dbus_message_is_signal");
  portal_dbus.message_get_path = dlsym(handle, "dbus_message_get_path");
  portal_dbus.message_get_sender = dlsym(handle, "dbus_message_get_sender");
  portal_dbus.message_iter_init = dlsym(handle, "dbus_message_iter_init");
  portal_dbus.message_iter_get_arg_type = dlsym(handle, "dbus_message_iter_get_arg_type");
  portal_dbus.message_iter_get_basic = dlsym(handle, "dbus_message_iter_get_basic");
  portal_dbus.message_iter_next = dlsym(handle, "dbus_message_iter_next");
  portal_dbus.message_iter_recurse = dlsym(handle, "dbus_message_iter_recurse");
  portal_dbus.message_iter_init_append = dlsym(handle, "dbus_message_iter_init_append");
  portal_dbus.message_iter_append_basic = dlsym(handle, "dbus_message_iter_append_basic");
  portal_dbus.error_init = dlsym(handle, "dbus_error_init");
  portal_dbus.error_free = dlsym(handle, "dbus_error_free");
  portal_dbus.error_is_set = dlsym(handle, "dbus_error_is_set");

  if (!portal_dbus.connection_open_private ||
      !portal_dbus.connection_close ||
      !portal_dbus.connection_unref ||
      !portal_dbus.connection_set_exit_on_disconnect ||
      !portal_dbus.connection_get_is_connected ||
      !portal_dbus.connection_flush ||
      !portal_dbus.connection_read_write ||
      !portal_dbus.connection_pop_message ||
      !portal_dbus.connection_send_with_reply_and_block ||
      !portal_dbus.bus_register ||
      !portal_dbus.bus_add_match ||
      !portal_dbus.message_new_method_call ||
      !portal_dbus.message_unref ||
      !portal_dbus.message_get_type ||
      !portal_dbus.message_is_signal ||
      !portal_dbus.message_get_path ||
      !portal_dbus.message_get_sender ||
      !portal_dbus.message_iter_init ||
      !portal_dbus.message_iter_get_arg_type ||
      !portal_dbus.message_iter_get_basic ||
      !portal_dbus.message_iter_next ||
      !portal_dbus.message_iter_recurse ||
      !portal_dbus.message_iter_init_append ||
      !portal_dbus.message_iter_append_basic ||
      !portal_dbus.error_init ||
      !portal_dbus.error_free ||
      !portal_dbus.error_is_set) {
    dlclose(handle);
    memset(&portal_dbus, 0, sizeof(portal_dbus));
    portal_dbus.failed = true;
    return false;
  }
  portal_dbus.loaded = true;
  return true;
}

static void portal_set_owner_locked(const char *owner) {
  if (!owner || !*owner) {
    portal_state.owner[0] = '\0';
    return;
  }
  size_t len = strlen(owner);
  if (len >= sizeof(portal_state.owner)) {
    portal_state.owner[0] = '\0';
    return;
  }
  memcpy(portal_state.owner, owner, len + 1);
}

static void portal_close_connection_locked(void) {
  portal_state.owner[0] = '\0';
  if (!portal_state.conn) return;
  portal_dbus.connection_close(portal_state.conn);
  portal_dbus.connection_unref(portal_state.conn);
  portal_state.conn = NULL;
}

static void portal_query_owner_locked(LogseqDBusConnection *conn) {
  LogseqDBusMessage *call = portal_dbus.message_new_method_call(
      "org.freedesktop.DBus",
      "/org/freedesktop/DBus",
      "org.freedesktop.DBus",
      "GetNameOwner");
  if (!call) {
    portal_set_owner_locked(NULL);
    return;
  }

  const char *name = LOGSEQ_PORTAL_BUS_NAME;
  LogseqDBusMessageIter it = {0};
  portal_dbus.message_iter_init_append(call, &it);
  if (!portal_dbus.message_iter_append_basic(&it, LOGSEQ_DBUS_TYPE_STRING, &name)) {
    portal_dbus.message_unref(call);
    portal_set_owner_locked(NULL);
    return;
  }

  LogseqDBusError err = {0};
  portal_dbus.error_init(&err);
  LogseqDBusMessage *reply = portal_dbus.connection_send_with_reply_and_block(
      conn, call, LOGSEQ_PORTAL_TIMEOUT_MS, &err);
  portal_dbus.message_unref(call);
  portal_dbus.error_free(&err);

  if (!reply) {
    portal_set_owner_locked(NULL);
    return;
  }

  const char *sender = portal_dbus.message_get_sender(reply);
  LogseqDBusMessageIter reply_it = {0};
  if (sender && strcmp(sender, "org.freedesktop.DBus") == 0 &&
      portal_dbus.message_get_type(reply) == LOGSEQ_DBUS_MESSAGE_TYPE_METHOD_RETURN &&
      portal_dbus.message_iter_init(reply, &reply_it) &&
      portal_dbus.message_iter_get_arg_type(&reply_it) == LOGSEQ_DBUS_TYPE_STRING) {
    const char *owner = NULL;
    portal_dbus.message_iter_get_basic(&reply_it, &owner);
    portal_set_owner_locked(owner);
  } else {
    portal_set_owner_locked(NULL);
  }
  portal_dbus.message_unref(reply);
}

/* color-scheme: 1 = prefer dark, 2 = prefer light, 0/other = no preference. */
static int portal_decode_color_scheme(uint32_t value) {
  if (value == 1u) return 1;
  if (value == 2u) return 0;
  return -1;
}

/* reduced-motion: 1 = reduced motion, 0 = no preference, other = unknown. */
static int portal_decode_reduced_motion(uint32_t value) {
  if (value == 1u) return 1;
  if (value == 0u) return 0;
  return -1;
}

/* Unwrap D-Bus variant nesting around a uint32 payload. ReadOne and
   SettingChanged return v(u) (depth 1); legacy Read returns v(v(u)) (depth 2). */
static bool portal_read_variant_u32(LogseqDBusMessageIter *iter,
                                    int min_depth, int max_depth,
                                    uint32_t *out) {
  LogseqDBusMessageIter cur = *iter;
  int depth = 0;
  while (depth < max_depth &&
         portal_dbus.message_iter_get_arg_type(&cur) == LOGSEQ_DBUS_TYPE_VARIANT) {
    LogseqDBusMessageIter sub = {0};
    portal_dbus.message_iter_recurse(&cur, &sub);
    cur = sub;
    depth++;
  }
  if (depth < min_depth) return false;
  if (portal_dbus.message_iter_get_arg_type(&cur) != LOGSEQ_DBUS_TYPE_UINT32)
    return false;
  uint32_t value = 0;
  portal_dbus.message_iter_get_basic(&cur, &value);
  *out = value;
  return true;
}

static int portal_call_read_locked(LogseqDBusConnection *conn,
                                   const char *method, const char *key,
                                   int min_depth, int max_depth,
                                   uint32_t *out) {
  LogseqDBusMessage *call = portal_dbus.message_new_method_call(
      LOGSEQ_PORTAL_BUS_NAME,
      LOGSEQ_PORTAL_OBJECT_PATH,
      LOGSEQ_PORTAL_SETTINGS_IFACE,
      method);
  if (!call) return LOGSEQ_PORTAL_READ_UNAVAILABLE;

  const char *ns = LOGSEQ_PORTAL_APPEARANCE_NS;
  LogseqDBusMessageIter it = {0};
  portal_dbus.message_iter_init_append(call, &it);
  if (!portal_dbus.message_iter_append_basic(&it, LOGSEQ_DBUS_TYPE_STRING, &ns) ||
      !portal_dbus.message_iter_append_basic(&it, LOGSEQ_DBUS_TYPE_STRING, &key)) {
    portal_dbus.message_unref(call);
    return LOGSEQ_PORTAL_READ_UNAVAILABLE;
  }

  LogseqDBusError err = {0};
  portal_dbus.error_init(&err);
  LogseqDBusMessage *reply = portal_dbus.connection_send_with_reply_and_block(
      conn, call, LOGSEQ_PORTAL_TIMEOUT_MS, &err);
  portal_dbus.message_unref(call);

  if (!reply) {
    int status = LOGSEQ_PORTAL_READ_UNAVAILABLE;
    if (portal_dbus.error_is_set(&err) && err.name != NULL) {
      if (strcmp(err.name, "org.freedesktop.DBus.Error.UnknownMethod") == 0) {
        status = LOGSEQ_PORTAL_READ_UNKNOWN_METHOD;
      } else if (strncmp(err.name, "org.freedesktop.portal.Error.", 29) == 0) {
        status = LOGSEQ_PORTAL_READ_NOT_FOUND;
      }
    }
    portal_dbus.error_free(&err);
    return status;
  }
  portal_dbus.error_free(&err);

  int status = LOGSEQ_PORTAL_READ_NOT_FOUND;
  LogseqDBusMessageIter reply_it = {0};
  if (portal_dbus.message_get_type(reply) == LOGSEQ_DBUS_MESSAGE_TYPE_METHOD_RETURN &&
      portal_dbus.message_iter_init(reply, &reply_it) &&
      portal_read_variant_u32(&reply_it, min_depth, max_depth, out)) {
    status = LOGSEQ_PORTAL_READ_OK;
  }
  portal_dbus.message_unref(reply);
  return status;
}

static int portal_read_setting_locked(LogseqDBusConnection *conn,
                                      const char *key, uint32_t *out) {
  if (!portal_state.use_legacy_read) {
    int status = portal_call_read_locked(conn, "ReadOne", key, 1, 1, out);
    if (status != LOGSEQ_PORTAL_READ_UNKNOWN_METHOD) return status;
    portal_state.use_legacy_read = true;
  }
  return portal_call_read_locked(conn, "Read", key, 1, 2, out);
}

static void portal_handle_name_owner_changed_locked(LogseqDBusMessage *msg) {
  const char *sender = portal_dbus.message_get_sender(msg);
  if (!sender || strcmp(sender, "org.freedesktop.DBus") != 0) return;
  const char *path = portal_dbus.message_get_path(msg);
  if (!path || strcmp(path, "/org/freedesktop/DBus") != 0) return;

  LogseqDBusMessageIter it = {0};
  if (!portal_dbus.message_iter_init(msg, &it)) return;
  if (portal_dbus.message_iter_get_arg_type(&it) != LOGSEQ_DBUS_TYPE_STRING) return;
  const char *name = NULL;
  portal_dbus.message_iter_get_basic(&it, &name);
  if (!name || strcmp(name, LOGSEQ_PORTAL_BUS_NAME) != 0) return;

  /* Skip old_owner (arg 1). */
  if (!portal_dbus.message_iter_next(&it)) return;
  if (portal_dbus.message_iter_get_arg_type(&it) != LOGSEQ_DBUS_TYPE_STRING) return;

  /* Read new_owner (arg 2). */
  if (!portal_dbus.message_iter_next(&it)) return;
  if (portal_dbus.message_iter_get_arg_type(&it) != LOGSEQ_DBUS_TYPE_STRING) return;
  const char *new_owner = NULL;
  portal_dbus.message_iter_get_basic(&it, &new_owner);
  portal_set_owner_locked(new_owner);
}

static void portal_handle_message_locked(LogseqDBusMessage *msg) {
  if (portal_dbus.message_get_type(msg) != LOGSEQ_DBUS_MESSAGE_TYPE_SIGNAL) return;
  if (portal_dbus.message_is_signal(msg, "org.freedesktop.DBus", "NameOwnerChanged")) {
    portal_handle_name_owner_changed_locked(msg);
    return;
  }
  if (!portal_dbus.message_is_signal(msg, LOGSEQ_PORTAL_SETTINGS_IFACE, "SettingChanged"))
    return;
  /* Directed (unicast) signals bypass AddMatch; verify the sender actually owns
     org.freedesktop.portal.Desktop to reject spoofed updates from peer clients. */
  const char *sender = portal_dbus.message_get_sender(msg);
  if (!sender || portal_state.owner[0] == '\0' ||
      strcmp(sender, portal_state.owner) != 0)
    return;
  const char *path = portal_dbus.message_get_path(msg);
  if (!path || strcmp(path, LOGSEQ_PORTAL_OBJECT_PATH) != 0) return;

  LogseqDBusMessageIter it = {0};
  if (!portal_dbus.message_iter_init(msg, &it)) return;
  if (portal_dbus.message_iter_get_arg_type(&it) != LOGSEQ_DBUS_TYPE_STRING) return;
  const char *ns = NULL;
  portal_dbus.message_iter_get_basic(&it, &ns);
  if (!ns || strcmp(ns, LOGSEQ_PORTAL_APPEARANCE_NS) != 0) return;

  if (!portal_dbus.message_iter_next(&it)) return;
  if (portal_dbus.message_iter_get_arg_type(&it) != LOGSEQ_DBUS_TYPE_STRING) return;
  const char *key = NULL;
  portal_dbus.message_iter_get_basic(&it, &key);
  if (!key) return;

  if (!portal_dbus.message_iter_next(&it)) return;
  uint32_t raw = 0;
  if (!portal_read_variant_u32(&it, 1, 1, &raw)) return;

  if (strcmp(key, "color-scheme") == 0) {
    int next = portal_decode_color_scheme(raw);
    int prev = __atomic_load_n(&portal_state.color_scheme, __ATOMIC_RELAXED);
    if (next != prev) {
      __atomic_store_n(&portal_state.color_scheme, next, __ATOMIC_RELAXED);
      SDL_Event event = { .type = SDL_EVENT_SYSTEM_THEME_CHANGED };
      SDL_PushEvent(&event);
    }
  } else if (strcmp(key, "reduced-motion") == 0) {
    __atomic_store_n(&portal_state.reduced_motion,
                     portal_decode_reduced_motion(raw), __ATOMIC_RELAXED);
  }
}

static void portal_pump_settings_locked(void) {
  LogseqDBusConnection *conn = portal_state.conn;
  if (!conn) return;
  int connected = portal_dbus.connection_read_write(conn, 0);
  for (int drained = 0; drained < 64; drained++) {
    LogseqDBusMessage *msg = portal_dbus.connection_pop_message(conn);
    if (!msg) break;
    if (portal_dbus.message_is_signal(msg, "org.freedesktop.DBus.Local", "Disconnected")) {
      connected = 0;
    } else {
      portal_handle_message_locked(msg);
    }
    portal_dbus.message_unref(msg);
  }
  if (!connected || !portal_dbus.connection_get_is_connected(conn)) {
    portal_close_connection_locked();
  }
}

static void portal_ensure_initialized(void) {
  if (__atomic_load_n(&portal_state.initialized, __ATOMIC_ACQUIRE)) return;
  caml_release_runtime_system();
  pthread_mutex_lock(&portal_mutex);
  if (!__atomic_load_n(&portal_state.initialized, __ATOMIC_RELAXED)) {
    /* Require an explicit session bus address so headless sessions never
       autolaunch an X11 bus. */
    const char *session_bus = getenv("DBUS_SESSION_BUS_ADDRESS");
    if (session_bus && *session_bus && portal_load_dbus_locked()) {
      LogseqDBusError err = {0};
      portal_dbus.error_init(&err);
      LogseqDBusConnection *conn =
          portal_dbus.connection_open_private(session_bus, &err);
      if (conn) {
        portal_dbus.connection_set_exit_on_disconnect(conn, 0);
        if (!portal_dbus.error_is_set(&err) &&
            portal_dbus.bus_register(conn, &err) &&
            !portal_dbus.error_is_set(&err)) {
          portal_state.conn = conn;
          /* Subscribe before querying owner/values so live updates cannot race. */
          portal_dbus.bus_add_match(conn, LOGSEQ_PORTAL_OWNER_MATCH_RULE, NULL);
          portal_dbus.bus_add_match(conn, LOGSEQ_PORTAL_MATCH_RULE, NULL);
          portal_dbus.connection_flush(conn);

          portal_query_owner_locked(conn);

          uint32_t raw = 0;
          int status = portal_read_setting_locked(conn, "color-scheme", &raw);
          if (status == LOGSEQ_PORTAL_READ_OK) {
            __atomic_store_n(&portal_state.color_scheme,
                             portal_decode_color_scheme(raw), __ATOMIC_RELAXED);
          }
          if (status != LOGSEQ_PORTAL_READ_UNAVAILABLE &&
              status != LOGSEQ_PORTAL_READ_UNKNOWN_METHOD) {
            raw = 0;
            if (portal_read_setting_locked(conn, "reduced-motion", &raw) ==
                LOGSEQ_PORTAL_READ_OK) {
              __atomic_store_n(&portal_state.reduced_motion,
                               portal_decode_reduced_motion(raw), __ATOMIC_RELAXED);
            }
            if (portal_state.owner[0] == '\0') {
              portal_query_owner_locked(conn);
            }
          }
          if (!portal_dbus.connection_get_is_connected(conn)) {
            portal_close_connection_locked();
          }
        } else {
          portal_dbus.connection_close(conn);
          portal_dbus.connection_unref(conn);
        }
      }
      portal_dbus.error_free(&err);
    }
    __atomic_store_n(&portal_state.initialized, 1, __ATOMIC_RELEASE);
  }
  pthread_mutex_unlock(&portal_mutex);
  caml_acquire_runtime_system();
}

CAMLprim value logseq_pump_settings(value pump_glib_v) {
  CAMLparam1(pump_glib_v);
  if (pthread_mutex_trylock(&portal_mutex) == 0) {
    portal_pump_settings_locked();
    pthread_mutex_unlock(&portal_mutex);
  }
  if (Bool_val(pump_glib_v) && gnome_settings) {
    g_main_context_iteration(NULL, FALSE);
  }
  CAMLreturn(Val_unit);
}

static void gnome_scheme_changed(GSettings *settings, gchar *key, gpointer data) {
  SDL_Event event = { .type = SDL_EVENT_SYSTEM_THEME_CHANGED };
  SDL_PushEvent(&event);
}

static GSettings *gnome_interface_settings(void) {
  GSettingsSchemaSource *source = g_settings_schema_source_get_default();
  if (!source) return NULL;
  g_autoptr(GSettingsSchema) schema =
      g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE);
  if (!schema || !g_settings_schema_has_key(schema, "color-scheme")) return NULL;

  GSettings *settings = g_settings_new_full(schema, NULL, NULL);
  g_signal_connect(settings, "changed::color-scheme", G_CALLBACK(gnome_scheme_changed), NULL);
  return settings;
}
#endif

CAMLprim value logseq_portal_prefers_dark(value unit_v) {
  CAMLparam1(unit_v);
#if defined(__linux__)
  portal_ensure_initialized();
  int scheme = __atomic_load_n(&portal_state.color_scheme, __ATOMIC_RELAXED);
  if (scheme >= 0) CAMLreturn(caml_alloc_some(Val_bool(scheme == 1)));
#endif
  CAMLreturn(Val_none);
}

CAMLprim value logseq_gnome_prefers_dark(value unit_v) {
#if defined(__linux__)
  if (!gnome_settings) gnome_settings = gnome_interface_settings();
  if (gnome_settings) {
    g_autofree gchar *scheme = g_settings_get_string(gnome_settings, "color-scheme");
    return Val_bool(g_str_equal(scheme, "prefer-dark"));
  }
#endif
  return Val_false;
}

CAMLprim value logseq_native_prefers_dark(value unit_v) {
  CAMLparam1(unit_v);
#if defined(__APPLE__)
  CAMLlocal1(result);
  CFPropertyListRef style = CFPreferencesCopyValue(CFSTR("AppleInterfaceStyle"),
      kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
  bool dark = style && CFGetTypeID(style) == CFStringGetTypeID()
      && CFEqual(style, CFSTR("Dark"));
  if (style) CFRelease(style);
  result = caml_alloc(1, 0);
  Store_field(result, 0, Val_bool(dark));
  CAMLreturn(result);
#else
  CAMLreturn(Val_none);
#endif
}

CAMLprim value logseq_native_default_browser_path(value unit_v) {
  CAMLparam1(unit_v);
#ifdef __APPLE__
  CAMLlocal1(path_v);
  id workspace = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("NSWorkspace"),
      sel_registerName("sharedWorkspace"));
  id https_url = ((id (*)(Class, SEL, id))objc_msgSend)(objc_getClass("NSURL"),
      sel_registerName("URLWithString:"), menu_nsstr("https://localhost"));
  id app_url = ((id (*)(id, SEL, id))objc_msgSend)(workspace,
      sel_registerName("URLForApplicationToOpenURL:"), https_url);
  const char *path = ((const char *(*)(id, SEL))objc_msgSend)(app_url,
      sel_registerName("fileSystemRepresentation"));
  if (path != NULL) {
    path_v = caml_copy_string(path);
    CAMLreturn(caml_alloc_some(path_v));
  }
#endif
  CAMLreturn(Val_none);
}

CAMLprim value logseq_native_open_blank_browser(value unit_v) {
  (void)unit_v;
#if defined(__linux__)
  typedef struct _GAppInfo GAppInfo;
  typedef struct _GAppLaunchContext GAppLaunchContext;
  typedef struct _GError GError;
  typedef struct _GList {
    void *data;
    struct _GList *next, *prev;
  } GList;

  static void *gio = NULL;
  if (gio == NULL) gio = dlopen("libgio-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  if (gio == NULL) return Val_false;

  GAppInfo *(*default_app)(const char *) =
    dlsym(gio, "g_app_info_get_default_for_uri_scheme");
  int (*launch_uris)(GAppInfo *, GList *, GAppLaunchContext *, GError **) =
    dlsym(gio, "g_app_info_launch_uris");
  void (*unref)(void *) = dlsym(gio, "g_object_unref");
  if (!default_app || !launch_uris || !unref) return Val_false;

  /* Resolve the browser by HTTPS, then give it the browser-internal URI. */
  GAppInfo *browser = default_app("https");
  if (browser == NULL) return Val_false;
  char blank[] = "about:blank";
  GList uris = { .data = blank };
  int opened = launch_uris(browser, &uris, NULL, NULL);
  unref(browser);
  return Val_bool(opened);
#else
  return Val_false;
#endif
}

CAMLprim value logseq_native_reduced_motion(value unit_v) {
  CAMLparam1(unit_v);
#ifdef __APPLE__
  id workspace = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("NSWorkspace"),
      sel_registerName("sharedWorkspace"));
  CAMLreturn(Val_bool(((bool (*)(id, SEL))objc_msgSend)(workspace,
      sel_registerName("accessibilityDisplayShouldReduceMotion"))));
#elif defined(_WIN32)
  BOOL enabled;
  if (!SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0))
    CAMLreturn(Val_true);
  CAMLreturn(Val_bool(!enabled));
#elif defined(__linux__)
  portal_ensure_initialized();
  int reduced = __atomic_load_n(&portal_state.reduced_motion, __ATOMIC_RELAXED);
  CAMLreturn(Val_bool(reduced == 1));
#else
  CAMLreturn(Val_false);
#endif
}

#if defined(__linux__)
struct logseq_jpeg_error {
  struct jpeg_error_mgr base;
  jmp_buf jump;
  char message[JMSG_LENGTH_MAX];
};

struct logseq_jpeg_decode_state {
  struct jpeg_decompress_struct decoder;
  struct logseq_jpeg_error error;
  unsigned char *pixels;
  unsigned char *row;
  unsigned char *srgb_row;
  cmsHTRANSFORM to_srgb;
};

/* Canvas publishes into sRGB. Transform straight color channels before
   scaling so tagged samples are not reinterpreted as sRGB at the base URL. */
static cmsHTRANSFORM logseq_color_to_srgb(const void *profile, size_t length,
    cmsUInt32Number input, cmsUInt32Number output, cmsUInt32Number flags) {
  if (!profile || !length || length > UINT32_MAX) return NULL;
  cmsHPROFILE source = cmsOpenProfileFromMem(profile, (cmsUInt32Number)length);
  if (!source) return NULL;
  cmsHPROFILE srgb = cmsCreate_sRGBProfile();
  cmsHTRANSFORM transform = srgb ? cmsCreateTransform(source, input, srgb, output,
    INTENT_RELATIVE_COLORIMETRIC, flags) : NULL;
  if (srgb) cmsCloseProfile(srgb);
  cmsCloseProfile(source);
  return transform;
}

static void logseq_jpeg_decode_cleanup(struct logseq_jpeg_decode_state *state) {
  jpeg_destroy_decompress(&state->decoder);
  if (state->to_srgb) cmsDeleteTransform(state->to_srgb);
  free(state->srgb_row);
  free(state->row);
  free(state->pixels);
  free(state);
}

static void logseq_jpeg_error_exit(j_common_ptr cinfo) {
  struct logseq_jpeg_error *error = (struct logseq_jpeg_error *)cinfo->err;
  (*cinfo->err->format_message)(cinfo, error->message);
  longjmp(error->jump, 1);
}

static void logseq_jpeg_output_message(j_common_ptr cinfo) {
  (void)cinfo;
}
#endif

static uint16_t logseq_exif_u16(const unsigned char *at, int little) {
  return little ? (uint16_t)(at[0] | (at[1] << 8))
                : (uint16_t)((at[0] << 8) | at[1]);
}

static uint32_t logseq_exif_u32(const unsigned char *at, int little) {
  return little ? (uint32_t)at[0] | ((uint32_t)at[1] << 8) |
           ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24)
                : ((uint32_t)at[0] << 24) | ((uint32_t)at[1] << 16) |
           ((uint32_t)at[2] << 8) | (uint32_t)at[3];
}

static int logseq_tiff_exif_orientation(const unsigned char *tiff, size_t tiff_length) {
  if (tiff_length < 8) return 1;
  int little;
  if (tiff[0] == 'I' && tiff[1] == 'I') little = 1;
  else if (tiff[0] == 'M' && tiff[1] == 'M') little = 0;
  else return 1;
  if (logseq_exif_u16(tiff + 2, little) != 42) return 1;
  uint32_t ifd = logseq_exif_u32(tiff + 4, little);
  if ((uint64_t)ifd + 2 > tiff_length) return 1;
  uint16_t entries = logseq_exif_u16(tiff + ifd, little);
  for (uint16_t index = 0; index < entries; index++) {
    uint64_t entry_offset = (uint64_t)ifd + 2 + (uint64_t)index * 12;
    if (entry_offset + 12 > tiff_length) break;
    const unsigned char *entry = tiff + entry_offset;
    if (logseq_exif_u16(entry, little) == 0x0112 &&
        logseq_exif_u16(entry + 2, little) == 3 &&
        logseq_exif_u32(entry + 4, little) == 1) {
      int orientation = logseq_exif_u16(entry + 8, little);
      return orientation >= 1 && orientation <= 8 ? orientation : 1;
    }
  }
  return 1;
}

static const uint8_t *logseq_webp_chunk(const uint8_t *data, size_t length,
    const char type[4], uint8_t feature, size_t *length_out) {
  if (length < 30 || memcmp(data + 12, "VP8X", 4) != 0 || !(data[20] & feature))
    return NULL;
  uint32_t riff_size = logseq_exif_u32(data + 4, 1);
  uint64_t declared_end = 8 + (uint64_t)riff_size;
  size_t end = declared_end > length ? length : (size_t)declared_end;
  size_t position = 12;
  while (position <= end && end - position >= 8) {
    size_t chunk_length = logseq_exif_u32(data + position + 4, 1);
    size_t payload_offset = position + 8;
    if (chunk_length > end - payload_offset) break;
    if (memcmp(data + position, type, 4) == 0) {
      *length_out = chunk_length;
      return data + payload_offset;
    }
    size_t padded_length = chunk_length + (chunk_length & 1);
    if (padded_length > end - payload_offset) break;
    position = payload_offset + padded_length;
  }
  return NULL;
}

/* Accept the optional JPEG-style prefix used by some WebP EXIF writers. */
static int logseq_webp_exif_orientation(const unsigned char *data, size_t length) {
  size_t payload_length;
  const uint8_t *payload = logseq_webp_chunk(data, length, "EXIF", 0x08, &payload_length);
  if (!payload) return 1;
  if (payload_length >= 6 && memcmp(payload, "Exif\0\0", 6) == 0) {
    payload += 6;
    payload_length -= 6;
  }
  return logseq_tiff_exif_orientation(payload, payload_length);
}

static void logseq_copy_rgba_oriented(unsigned char *transformed,
    const unsigned char *source, size_t width, size_t height, int orientation) {
  size_t output_width = orientation >= 5 ? height : width;
  for (size_t y = 0; y < height; y++) {
    for (size_t x = 0; x < width; x++) {
      size_t dx, dy;
      switch (orientation) {
      case 2: dx = width - 1 - x; dy = y; break;
      case 3: dx = width - 1 - x; dy = height - 1 - y; break;
      case 4: dx = x; dy = height - 1 - y; break;
      case 5: dx = y; dy = x; break;
      case 6: dx = height - 1 - y; dy = x; break;
      case 7: dx = height - 1 - y; dy = width - 1 - x; break;
      case 8: dx = y; dy = width - 1 - x; break;
      default: dx = x; dy = y; break;
      }
      memcpy(transformed + (dy * output_width + dx) * 4,
        source + (y * width + x) * 4, 4);
    }
  }
}

#if defined(__linux__)
static int logseq_apply_rgba_orientation(unsigned char **pixels_io,
    size_t *width_io, size_t *height_io, int orientation,
    char *error_out, size_t error_size) {
  if (orientation == 1) return 0;
  size_t width = *width_io;
  size_t height = *height_io;
  unsigned char *source = *pixels_io;
  unsigned char *transformed = malloc(width * height * 4);
  if (!transformed) {
    snprintf(error_out, error_size, "Cannot allocate oriented bitmap");
    return -1;
  }
  logseq_copy_rgba_oriented(transformed, source, width, height, orientation);
  free(source);
  *pixels_io = transformed;
  *width_io = orientation >= 5 ? height : width;
  *height_io = orientation >= 5 ? width : height;
  return 0;
}

static const uint8_t *logseq_jpeg_find_marker(const uint8_t *data, size_t length,
    uint8_t wanted, const char *signature, size_t signature_length, size_t min_payload,
    size_t *payload_bytes) {
  if (length < 4 || data[0] != 0xff || data[1] != 0xd8) return NULL;
  size_t position = 2;
  while (position + 4 <= length) {
    if (data[position] != 0xff) break;
    while (position < length && data[position] == 0xff) position++;
    if (position >= length) break;
    unsigned char marker = data[position++];
    if (marker == 0xd8 || marker == 0x01 || (marker >= 0xd0 && marker <= 0xd7))
      continue;
    if (marker == 0xd9 || marker == 0xda || position + 2 > length) break;
    size_t segment_length = ((size_t)data[position] << 8) | data[position + 1];
    if (segment_length < 2 || segment_length > length - position) break;
    const unsigned char *payload = data + position + 2;
    size_t payload_length = segment_length - 2;
    if (marker == wanted && payload_length >= signature_length + min_payload &&
        memcmp(payload, signature, signature_length) == 0) {
      *payload_bytes = payload_length - signature_length;
      return payload + signature_length;
    }
    position += segment_length;
  }
  return NULL;
}

/* Invalid or absent EXIF metadata means orientation 1. */
static int logseq_jpeg_exif_orientation(const unsigned char *data, size_t length) {
  size_t tiff_length;
  const uint8_t *tiff = logseq_jpeg_find_marker(data, length, 0xe1, "Exif\0\0", 6, 8, &tiff_length);
  return tiff ? logseq_tiff_exif_orientation(tiff, tiff_length) : 1;
}

static void logseq_jpeg_fail(struct logseq_jpeg_error *error, const char *message) {
  snprintf(error->message, sizeof(error->message), "%s", message);
  longjmp(error->jump, 1);
}

/* Runtime-loaded GStreamer media backend. GStreamer is optional at start-up:
   the native host links no development package, and opening media either finds
   the platform libraries or fails the one player with a clear error. */
typedef struct {
  unsigned int domain;
  int code;
  char *message;
} LogseqGError;

typedef struct {
  size_t type;
  int refcount;
  int lockstate;
  unsigned int flags;
  void *copy;
  void *dispose;
  void *free;
  unsigned int priv_uint;
  void *priv_pointer;
} LogseqGstMiniObject;

typedef struct {
  LogseqGstMiniObject mini_object;
  unsigned int type;
} LogseqGstMessageHead;

typedef struct {
  int attempted;
  int ready;
  char error[256];
  void *core_handle;
  void *app_handle;
  void *glib_handle;
  void *gobject_handle;
  int (*gst_init_check)(void *, void *, LogseqGError **);
  void *(*gst_element_factory_make)(const char *, const char *);
  void *(*gst_element_get_factory)(void *);
  int (*gst_element_set_state)(void *, int);
  int (*gst_element_query_position)(void *, int, int64_t *);
  int (*gst_element_query_duration)(void *, int, int64_t *);
  int (*gst_element_seek_simple)(void *, int, int, int64_t);
  void *(*gst_element_get_bus)(void *);
  void *(*gst_element_get_static_pad)(void *, const char *);
  void *(*gst_parse_bin_from_description)(const char *, int, LogseqGError **);
  int (*gst_bin_add)(void *, void *);
  void *(*gst_bin_get_by_name)(void *, const char *);
  void *(*gst_ghost_pad_get_target)(void *);
  int (*gst_ghost_pad_set_target)(void *, void *);
  unsigned long (*gst_pad_add_probe)(void *, int,
    int (*)(void *, void *, void *), void *, void (*)(void *));
  void *(*gst_pad_probe_info_get_buffer)(void *);
  int (*gst_mini_object_is_writable)(const void *);
  int (*gst_buffer_unset_flags)(void *, unsigned int);
  void (*gst_pipeline_use_clock)(void *, void *);
  void *(*gst_system_clock_obtain)(void);
  char *(*gst_object_get_name)(void *);
  void (*gst_object_unref)(void *);
  void (*gst_mini_object_unref)(void *);
  void *(*gst_caps_from_string)(const char *);
  void *(*gst_sample_get_buffer)(void *);
  void *(*gst_sample_get_caps)(void *);
  void *(*gst_caps_get_structure)(void *, unsigned int);
  const char *(*gst_structure_get_name)(void *);
  int (*gst_structure_get_int)(void *, const char *, int *);
  const char *(*gst_structure_get_string)(void *, const char *);
  size_t (*gst_buffer_get_size)(void *);
  size_t (*gst_buffer_extract)(void *, size_t, void *, size_t);
  void *(*gst_bus_timed_pop_filtered)(void *, uint64_t, unsigned int);
  void (*gst_message_parse_error)(void *, LogseqGError **, char **);
  void (*gst_util_set_object_arg)(void *, const char *, const char *);
  void (*gst_app_sink_set_caps)(void *, void *);
  void *(*gst_app_sink_pull_sample)(void *);
  void *(*gst_app_sink_pull_preroll)(void *);
  unsigned long (*g_signal_connect_data)(void *, const char *, void *, void *, void *, int);
  void (*g_object_set)(void *, const char *, ...);
  void (*g_error_free)(LogseqGError *);
  void (*g_free)(void *);
} LogseqGstApi;

static LogseqGstApi logseq_gst;

static void *logseq_media_symbol(void *library, const char *library_name,
    const char *name, char *error, size_t error_size) {
  void *symbol = dlsym(library, name);
  if (!symbol)
    snprintf(error, error_size, "%s has no %s", library_name, name);
  return symbol;
}

#define LOGSEQ_MEDIA_SYM(api_field, library, library_name, symbol_name, error, error_size) \
  do { \
    if (!*(error)) { \
      api_field = (void *)logseq_media_symbol((library), (library_name), (symbol_name), (error), (error_size)); \
      if (!api_field) return -1; \
    } \
  } while (0)

static int logseq_media_api_load(void) {
  if (logseq_gst.ready) return 0;
  if (logseq_gst.attempted) {
    snprintf(logseq_gst.error, sizeof(logseq_gst.error), "%s",
      logseq_gst.error[0] ? logseq_gst.error : "GStreamer is unavailable");
    return -1;
  }
  logseq_gst.attempted = 1;
  char error[256] = "";
  void *core = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
  void *app = dlopen("libgstapp-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
  void *glib = dlopen("libglib-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  void *gobject = dlopen("libgobject-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  if (!core || !app || !glib || !gobject) {
    snprintf(error, sizeof(error),
      "GStreamer is not installed (core %s, app %s, glib %s, gobject %s)",
      core ? "ok" : "missing", app ? "ok" : "missing",
      glib ? "ok" : "missing", gobject ? "ok" : "missing");
    if (core) dlclose(core);
    if (app) dlclose(app);
    if (glib) dlclose(glib);
    if (gobject) dlclose(gobject);
    snprintf(logseq_gst.error, sizeof(logseq_gst.error), "%s", error);
    return -1;
  }

  LOGSEQ_MEDIA_SYM(logseq_gst.gst_init_check, core, "libgstreamer", "gst_init_check", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_factory_make, core, "libgstreamer", "gst_element_factory_make", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_get_factory, core, "libgstreamer", "gst_element_get_factory", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_set_state, core, "libgstreamer", "gst_element_set_state", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_query_position, core, "libgstreamer", "gst_element_query_position", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_query_duration, core, "libgstreamer", "gst_element_query_duration", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_seek_simple, core, "libgstreamer", "gst_element_seek_simple", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_get_bus, core, "libgstreamer", "gst_element_get_bus", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_element_get_static_pad, core, "libgstreamer", "gst_element_get_static_pad", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_parse_bin_from_description, core, "libgstreamer", "gst_parse_bin_from_description", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_bin_add, core, "libgstreamer", "gst_bin_add", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_bin_get_by_name, core, "libgstreamer", "gst_bin_get_by_name", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_ghost_pad_get_target, core, "libgstreamer", "gst_ghost_pad_get_target", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_ghost_pad_set_target, core, "libgstreamer", "gst_ghost_pad_set_target", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_pad_add_probe, core, "libgstreamer", "gst_pad_add_probe", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_pad_probe_info_get_buffer, core, "libgstreamer", "gst_pad_probe_info_get_buffer", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_mini_object_is_writable, core, "libgstreamer", "gst_mini_object_is_writable", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_buffer_unset_flags, core, "libgstreamer", "gst_buffer_unset_flags", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_pipeline_use_clock, core, "libgstreamer", "gst_pipeline_use_clock", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_system_clock_obtain, core, "libgstreamer", "gst_system_clock_obtain", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_object_get_name, core, "libgstreamer", "gst_object_get_name", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_object_unref, core, "libgstreamer", "gst_object_unref", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_mini_object_unref, core, "libgstreamer", "gst_mini_object_unref", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_caps_from_string, core, "libgstreamer", "gst_caps_from_string", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_sample_get_buffer, core, "libgstreamer", "gst_sample_get_buffer", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_sample_get_caps, core, "libgstreamer", "gst_sample_get_caps", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_caps_get_structure, core, "libgstreamer", "gst_caps_get_structure", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_structure_get_name, core, "libgstreamer", "gst_structure_get_name", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_structure_get_int, core, "libgstreamer", "gst_structure_get_int", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_structure_get_string, core, "libgstreamer", "gst_structure_get_string", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_buffer_get_size, core, "libgstreamer", "gst_buffer_get_size", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_buffer_extract, core, "libgstreamer", "gst_buffer_extract", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_bus_timed_pop_filtered, core, "libgstreamer", "gst_bus_timed_pop_filtered", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_message_parse_error, core, "libgstreamer", "gst_message_parse_error", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_util_set_object_arg, core, "libgstreamer", "gst_util_set_object_arg", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_app_sink_set_caps, app, "libgstapp", "gst_app_sink_set_caps", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_app_sink_pull_sample, app, "libgstapp", "gst_app_sink_pull_sample", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.gst_app_sink_pull_preroll, app, "libgstapp", "gst_app_sink_pull_preroll", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.g_signal_connect_data, gobject, "libgobject", "g_signal_connect_data", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.g_object_set, gobject, "libgobject", "g_object_set", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.g_error_free, glib, "libglib", "g_error_free", error, sizeof(error));
  LOGSEQ_MEDIA_SYM(logseq_gst.g_free, glib, "libglib", "g_free", error, sizeof(error));

  LogseqGError *init_error = NULL;
  if (!logseq_gst.gst_init_check(NULL, NULL, &init_error)) {
    snprintf(error, sizeof(error), "GStreamer did not start: %s",
      init_error && init_error->message ? init_error->message : "unknown error");
    if (init_error) logseq_gst.g_error_free(init_error);
    snprintf(logseq_gst.error, sizeof(logseq_gst.error), "%s", error);
    return -1;
  }
  logseq_gst.core_handle = core;
  logseq_gst.app_handle = app;
  logseq_gst.glib_handle = glib;
  logseq_gst.gobject_handle = gobject;
  logseq_gst.ready = 1;
  return 0;
}

#define LOGSEQ_MEDIA_MAX_PLAYERS 64
#define LOGSEQ_GST_STATE_NULL 1
#define LOGSEQ_GST_STATE_PAUSED 3
#define LOGSEQ_GST_STATE_PLAYING 4
#define LOGSEQ_GST_FORMAT_TIME 3
#define LOGSEQ_GST_SEEK_FLUSH 1
#define LOGSEQ_GST_SEEK_KEY_UNIT 4
#define LOGSEQ_GST_SEEK_ACCURATE 2
#define LOGSEQ_GST_MESSAGE_EOS (1u << 0)
#define LOGSEQ_GST_MESSAGE_ERROR (1u << 1)

typedef struct {
  int used;
  int is_video;
  int playing;
  int eos;
  int last_duration_ms;
  volatile int closing;
  int lock_initialized;
  pthread_mutex_t frame_lock;
  unsigned int generation;
  void *pipeline;
  void *video_sink;
  int video_sink_owned_by_pipeline;
  void *bus;
  unsigned char *frame;
  size_t frame_size;
  size_t width;
  size_t height;
  char error[256];
} LogseqMediaPlayer;

static LogseqMediaPlayer logseq_media_players[LOGSEQ_MEDIA_MAX_PLAYERS];

static LogseqMediaPlayer *logseq_media_player(value handle_v) {
  int handle = Int_val(handle_v);
  if (handle < 0 || handle >= LOGSEQ_MEDIA_MAX_PLAYERS ||
      !logseq_media_players[handle].used)
    caml_invalid_argument("Invalid native media player");
  return &logseq_media_players[handle];
}

static void logseq_media_sample_frame(LogseqMediaPlayer *player, void *sample) {
  void *caps = logseq_gst.gst_sample_get_caps(sample);
  if (!caps) return;
  void *structure = logseq_gst.gst_caps_get_structure(caps, 0);
  if (!structure) return;
  const char *name = logseq_gst.gst_structure_get_name(structure);
  const char *format = logseq_gst.gst_structure_get_string(structure, "format");
  int width = 0, height = 0;
  if (!name || strcmp(name, "video/x-raw") != 0 ||
      !format || strcmp(format, "RGBA") != 0 ||
      !logseq_gst.gst_structure_get_int(structure, "width", &width) ||
      !logseq_gst.gst_structure_get_int(structure, "height", &height) ||
      width <= 0 || height <= 0)
    return;
  void *buffer = logseq_gst.gst_sample_get_buffer(sample);
  if (!buffer) return;
  size_t size = logseq_gst.gst_buffer_get_size(buffer);
  size_t row = (size_t)width * 4;
  size_t tight = row * (size_t)height;
  if (tight / row != (size_t)height || size < tight || size % (size_t)height != 0)
    return;
  size_t stride = size / (size_t)height;
  if (stride < row) return;
  if (player->frame_size != tight) {
    unsigned char *resized = realloc(player->frame, tight);
    if (!resized) return;
    player->frame = resized;
    player->frame_size = tight;
  }
  for (int y = 0; y < height; y++)
    logseq_gst.gst_buffer_extract(buffer, (size_t)y * stride,
      player->frame + (size_t)y * row, row);
  player->width = width;
  player->height = height;
  player->generation++;
}

static int logseq_media_is_closing(LogseqMediaPlayer *player) {
  pthread_mutex_lock(&player->frame_lock);
  int closing = player->closing;
  pthread_mutex_unlock(&player->frame_lock);
  return closing;
}

static int logseq_media_new_sample(void *sink, void *userdata) {
  LogseqMediaPlayer *player = userdata;
  if (logseq_media_is_closing(player)) return 0;
  void *sample = logseq_gst.gst_app_sink_pull_sample(sink);
  if (sample) {
    pthread_mutex_lock(&player->frame_lock);
    logseq_media_sample_frame(player, sample);
    pthread_mutex_unlock(&player->frame_lock);
    logseq_gst.gst_mini_object_unref(sample);
  }
  return 0;
}

static int logseq_media_new_preroll(void *sink, void *userdata) {
  LogseqMediaPlayer *player = userdata;
  if (logseq_media_is_closing(player)) return 0;
  void *sample = logseq_gst.gst_app_sink_pull_preroll(sink);
  if (sample) {
    pthread_mutex_lock(&player->frame_lock);
    logseq_media_sample_frame(player, sample);
    pthread_mutex_unlock(&player->frame_lock);
    logseq_gst.gst_mini_object_unref(sample);
  }
  return 0;
}

static int logseq_media_write_gap_samples(void *pad, void *info, void *data) {
  (void)pad;
  (void)data;
  enum { LOGSEQ_GST_BUFFER_FLAG_GAP = 1 << 11, LOGSEQ_GST_PAD_PROBE_OK = 1 };
  /* With sync disabled, GstAudioBaseSink skips GAP buffers. Write the
     silence from audiorate into the Pulse stream as ordinary samples. */
  void *buffer = logseq_gst.gst_pad_probe_info_get_buffer(info);
  if (buffer && logseq_gst.gst_mini_object_is_writable(buffer))
    logseq_gst.gst_buffer_unset_flags(buffer, LOGSEQ_GST_BUFFER_FLAG_GAP);
  return LOGSEQ_GST_PAD_PROBE_OK;
}

static int logseq_media_route_audio_filter(void *filter, void *timeline) {
  void *input = logseq_gst.gst_element_get_static_pad(filter, "sink");
  void *output = logseq_gst.gst_element_get_static_pad(filter, "src");
  void *timeline_input = logseq_gst.gst_element_get_static_pad(timeline, "sink");
  void *timeline_output = logseq_gst.gst_element_get_static_pad(timeline, "src");
  void *previous_input = input ? logseq_gst.gst_ghost_pad_get_target(input) : NULL;
  void *previous_output = output ? logseq_gst.gst_ghost_pad_get_target(output) : NULL;
  int routed = 0;
  if (previous_input && previous_output && timeline_input && timeline_output) {
    routed = logseq_gst.gst_ghost_pad_set_target(input, timeline_input)
      && logseq_gst.gst_ghost_pad_set_target(output, timeline_output);
    if (!routed) {
      logseq_gst.gst_ghost_pad_set_target(input, previous_input);
      logseq_gst.gst_ghost_pad_set_target(output, previous_output);
    }
  }
  if (input) logseq_gst.gst_object_unref(input);
  if (output) logseq_gst.gst_object_unref(output);
  if (timeline_input) logseq_gst.gst_object_unref(timeline_input);
  if (timeline_output) logseq_gst.gst_object_unref(timeline_output);
  if (previous_input) logseq_gst.gst_object_unref(previous_input);
  if (previous_output) logseq_gst.gst_object_unref(previous_output);
  return routed;
}

static void logseq_media_configure_video_audio(void *pipeline, void *element,
    void *data) {
  (void)data;
  void *factory = logseq_gst.gst_element_get_factory(element);
  if (!factory) return;
  char *name = logseq_gst.gst_object_get_name(factory);
  int is_pulse = name && strcmp(name, "pulsesink") == 0;
  logseq_gst.g_free(name);
  if (!is_pulse) return;

  /* Playbin skips its audio filter for encoded passthrough. */
  void *filter = logseq_gst.gst_bin_get_by_name(pipeline, "logseq-video-audio-filter");
  if (!filter) return;
  /* After a flushing seek, Pulse's clock can be ahead of its ring buffer.
     Feed it a continuous PCM timeline while video uses the system clock.
     Let the video sink handle preroll when a seek lands past the audio. */
  void *timeline = logseq_gst.gst_bin_get_by_name(filter, "pulse-timeline");
  if (timeline) {
    if (logseq_media_route_audio_filter(filter, timeline))
      logseq_gst.g_object_set(element, "sync", 0, "async", 0, NULL);
    logseq_gst.gst_object_unref(timeline);
  }
  logseq_gst.gst_object_unref(filter);
}

static void logseq_media_install_video_audio_filter(void *pipeline) {
  enum { LOGSEQ_GST_PAD_PROBE_TYPE_BUFFER = 1 << 4 };
  LogseqGError *error = NULL;
  /* Normalize edit-list segment times before audiorate fills their gaps. */
  void *timeline = logseq_gst.gst_parse_bin_from_description(
    "identity single-segment=true ! audiorate name=fill", 1, &error);
  if (error) {
    logseq_gst.g_error_free(error);
    if (timeline) logseq_gst.gst_object_unref(timeline);
    return;
  }
  if (!timeline) return;
  void *fill = logseq_gst.gst_bin_get_by_name(timeline, "fill");
  void *output = fill ? logseq_gst.gst_element_get_static_pad(fill, "src") : NULL;
  if (fill) logseq_gst.gst_object_unref(fill);
  unsigned long probe = 0;
  if (output) {
    probe = logseq_gst.gst_pad_add_probe(output, LOGSEQ_GST_PAD_PROBE_TYPE_BUFFER,
      logseq_media_write_gap_samples, NULL, NULL);
    logseq_gst.gst_object_unref(output);
  }
  void *filter = probe
    ? logseq_gst.gst_parse_bin_from_description("identity", 1, NULL) : NULL;
  if (!filter) {
    logseq_gst.gst_object_unref(timeline);
    return;
  }
  logseq_gst.g_object_set(timeline, "name", "pulse-timeline", NULL);
  if (!logseq_gst.gst_bin_add(filter, timeline)) {
    logseq_gst.gst_object_unref(filter);
    return;
  }
  logseq_gst.g_object_set(filter, "name", "logseq-video-audio-filter", NULL);
  /* Playbin owns the filter. It passes samples through until Pulse is selected. */
  logseq_gst.g_object_set(pipeline, "audio-filter", filter, NULL);
  logseq_gst.g_signal_connect_data(pipeline, "element-setup",
    (void *)logseq_media_configure_video_audio, NULL, NULL, 0);
}

static void logseq_media_poll(LogseqMediaPlayer *player) {
  if (!player->used) return;
  if (player->bus) {
    for (;;) {
      void *message = logseq_gst.gst_bus_timed_pop_filtered(player->bus, 0,
        LOGSEQ_GST_MESSAGE_EOS | LOGSEQ_GST_MESSAGE_ERROR);
      if (!message) break;
      unsigned int type = ((LogseqGstMessageHead *)message)->type;
      if (type == LOGSEQ_GST_MESSAGE_ERROR) {
        LogseqGError *error = NULL;
        char *debug = NULL;
        logseq_gst.gst_message_parse_error(message, &error, &debug);
        snprintf(player->error, sizeof(player->error), "%s",
          error && error->message ? error->message : "Cannot play media");
        if (error) logseq_gst.g_error_free(error);
        if (debug) logseq_gst.g_free(debug);
        player->playing = 0;
      } else if (type == LOGSEQ_GST_MESSAGE_EOS) {
        player->eos = 1;
        player->playing = 0;
      }
      logseq_gst.gst_mini_object_unref(message);
    }
  }
}

static void logseq_media_close_player(LogseqMediaPlayer *player) {
  if (!player->used) return;
  pthread_mutex_lock(&player->frame_lock);
  player->closing = 1;
  pthread_mutex_unlock(&player->frame_lock);
  if (player->pipeline)
    logseq_gst.gst_element_set_state(player->pipeline, LOGSEQ_GST_STATE_NULL);
  if (player->pipeline) logseq_gst.gst_object_unref(player->pipeline);
  if (player->video_sink && !player->video_sink_owned_by_pipeline)
    logseq_gst.gst_object_unref(player->video_sink);
  if (player->bus) logseq_gst.gst_object_unref(player->bus);
  pthread_mutex_lock(&player->frame_lock);
  free(player->frame);
  player->frame = NULL;
  player->frame_size = 0;
  pthread_mutex_unlock(&player->frame_lock);
  int lock_initialized = player->lock_initialized;
  memset(player, 0, sizeof(*player));
  player->lock_initialized = lock_initialized;
}

CAMLprim value logseq_native_media_open(value source_v, value video_v) {
  CAMLparam2(source_v, video_v);
  if (logseq_media_api_load() != 0)
    caml_failwith(logseq_gst.error);
  size_t source_length = caml_string_length(source_v);
  if (source_length == 0 || source_length > 4096)
    caml_invalid_argument("Invalid native media source");
  char *source = malloc(source_length + 1);
  if (!source) caml_raise_out_of_memory();
  memcpy(source, String_val(source_v), source_length);
  source[source_length] = '\0';

  int handle = -1;
  for (int i = 0; i < LOGSEQ_MEDIA_MAX_PLAYERS; i++)
    if (!logseq_media_players[i].used) { handle = i; break; }
  if (handle < 0) {
    free(source);
    caml_failwith("Too many native media players");
  }
  LogseqMediaPlayer *player = &logseq_media_players[handle];
  int lock_initialized = player->lock_initialized;
  memset(player, 0, sizeof(*player));
  player->lock_initialized = lock_initialized;
  if (!player->lock_initialized) {
    pthread_mutex_init(&player->frame_lock, NULL);
    player->lock_initialized = 1;
  }
  player->used = 1;
  player->is_video = Bool_val(video_v);

  player->pipeline = logseq_gst.gst_element_factory_make("playbin", NULL);
  if (!player->pipeline) {
    free(source);
    logseq_media_close_player(player);
    caml_failwith("GStreamer playbin is unavailable");
  }
  player->bus = logseq_gst.gst_element_get_bus(player->pipeline);
  if (player->is_video) {
    player->video_sink = logseq_gst.gst_element_factory_make("appsink", NULL);
    void *caps = player->video_sink
      ? logseq_gst.gst_caps_from_string("video/x-raw,format=(string)RGBA")
      : NULL;
    if (!player->video_sink || !caps) {
      if (caps) logseq_gst.gst_mini_object_unref(caps);
      free(source);
      logseq_media_close_player(player);
      caml_failwith("GStreamer appsink is unavailable");
    }
    logseq_gst.gst_app_sink_set_caps(player->video_sink, caps);
    logseq_gst.gst_mini_object_unref(caps);
    logseq_gst.gst_util_set_object_arg(player->video_sink, "sync", "true");
    logseq_gst.gst_util_set_object_arg(player->video_sink, "max-buffers", "2");
    logseq_gst.gst_util_set_object_arg(player->video_sink, "drop", "true");
    logseq_gst.gst_util_set_object_arg(player->video_sink, "emit-signals", "true");
    logseq_gst.g_signal_connect_data(player->video_sink, "new-sample",
      (void *)logseq_media_new_sample, player, NULL, 0);
    logseq_gst.g_signal_connect_data(player->video_sink, "new-preroll",
      (void *)logseq_media_new_preroll, player, NULL, 0);
    logseq_gst.g_object_set(player->pipeline, "video-sink", player->video_sink, NULL);
    player->video_sink_owned_by_pipeline = 1;
  }
  logseq_gst.g_object_set(player->pipeline, "uri", source, NULL);
  free(source);
  /* Slave video pipelines to the system clock instead of the audio sink
     clock: when the audio device is missing or its clock freezes (no
     hardware, headless or broken PulseAudio/PipeWire) the audio clock
     stops advancing, which freezes the position and every synchronized
     video frame even though decoding is healthy. Web playback stays
     unaffected by audio output failures, so match that. Audio-only
     players keep the audio clock, which is the right master for sound. */
  if (player->is_video) {
    void *clock = logseq_gst.gst_system_clock_obtain();
    if (clock) {
      /* use_clock takes its own reference; release ours */
      logseq_gst.gst_pipeline_use_clock(player->pipeline, clock);
      logseq_gst.gst_object_unref(clock);
      logseq_media_install_video_audio_filter(player->pipeline);
    }
  }
  int state_result = logseq_gst.gst_element_set_state(player->pipeline,
    LOGSEQ_GST_STATE_PAUSED);
  if (state_result == 0) {
    logseq_media_close_player(player);
    caml_failwith("Cannot prepare native media playback");
  }
  CAMLreturn(Val_int(handle));
}

CAMLprim value logseq_native_media_close(value handle_v) {
  CAMLparam1(handle_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  logseq_media_close_player(player);
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_set_playing(value handle_v, value playing_v) {
  CAMLparam2(handle_v, playing_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  int playing = Bool_val(playing_v);
  if (playing && player->eos) {
    logseq_gst.gst_element_seek_simple(player->pipeline, LOGSEQ_GST_FORMAT_TIME,
      LOGSEQ_GST_SEEK_FLUSH | LOGSEQ_GST_SEEK_KEY_UNIT, 0);
    player->eos = 0;
  }
  int result = logseq_gst.gst_element_set_state(player->pipeline,
    playing ? LOGSEQ_GST_STATE_PLAYING : LOGSEQ_GST_STATE_PAUSED);
  if (result != 0) player->playing = playing;
  if (!playing) player->eos = 0;
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_playing(value handle_v) {
  CAMLparam1(handle_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  logseq_media_poll(player);
  CAMLreturn(Val_bool(player->playing && !player->eos));
}

CAMLprim value logseq_native_media_position(value handle_v) {
  CAMLparam1(handle_v);
  CAMLlocal1(result_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  logseq_media_poll(player);
  int64_t position = -1, duration = -1;
  if (!logseq_gst.gst_element_query_position(player->pipeline,
        LOGSEQ_GST_FORMAT_TIME, &position))
    position = -1;
  if (!logseq_gst.gst_element_query_duration(player->pipeline,
        LOGSEQ_GST_FORMAT_TIME, &duration))
    duration = -1;
  if (duration > 0)
    player->last_duration_ms = (int)(duration / 1000000);
  /* At end-of-stream playbin position/duration queries can fail or reset,
     which zeroed the control; web media keeps showing duration at the end
     position, so report the last known duration for both. */
  if (player->eos && player->last_duration_ms > 0) {
    position = (int64_t)player->last_duration_ms * 1000000;
    duration = position;
  }
  result_v = caml_alloc_tuple(2);
  Store_field(result_v, 0, Val_int(position >= 0 ? position / 1000000 : -1));
  Store_field(result_v, 1, Val_int(duration >= 0 ? duration / 1000000 : -1));
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_media_seek_ratio(value handle_v, value ratio_v) {
  CAMLparam2(handle_v, ratio_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  double ratio = Double_val(ratio_v);
  if (ratio < 0.) ratio = 0.;
  if (ratio > 1.) ratio = 1.;
  int64_t duration = -1;
  if (logseq_gst.gst_element_query_duration(player->pipeline,
        LOGSEQ_GST_FORMAT_TIME, &duration) && duration > 0) {
    int64_t position = (int64_t)((double)duration * ratio);
    if (logseq_gst.gst_element_seek_simple(player->pipeline,
          LOGSEQ_GST_FORMAT_TIME,
          LOGSEQ_GST_SEEK_FLUSH | LOGSEQ_GST_SEEK_ACCURATE, position)) {
      player->eos = 0;
      if (player->is_video)
        logseq_gst.gst_element_set_state(player->pipeline,
          player->playing ? LOGSEQ_GST_STATE_PLAYING : LOGSEQ_GST_STATE_PAUSED);
    }
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_frame(value handle_v, value seen_generation_v) {
  CAMLparam2(handle_v, seen_generation_v);
  CAMLlocal2(result_v, pixels_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  if (!player->is_video) caml_invalid_argument("Audio media has no video frame");
  logseq_media_poll(player);
  pthread_mutex_lock(&player->frame_lock);
  unsigned int generation = player->generation;
  size_t width = player->width;
  size_t height = player->height;
  size_t size = player->frame && player->width && player->height
    && generation != (unsigned int)Int_val(seen_generation_v)
    ? player->frame_size : 0;
  unsigned char *copy = NULL;
  if (size) copy = malloc(size);
  int allocation_failed = size != 0 && copy == NULL;
  if (copy) memcpy(copy, player->frame, size);
  pthread_mutex_unlock(&player->frame_lock);
  if (allocation_failed) caml_raise_out_of_memory();
  pixels_v = caml_alloc_initialized_string(size,
    size ? (const char *)copy : "");
  free(copy);
  result_v = caml_alloc_tuple(4);
  Store_field(result_v, 0, Val_int(width));
  Store_field(result_v, 1, Val_int(height));
  Store_field(result_v, 2, Val_int(generation));
  Store_field(result_v, 3, pixels_v);
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_media_error(value handle_v) {
  CAMLparam1(handle_v);
  CAMLlocal1(error_v);
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  logseq_media_poll(player);
  error_v = caml_alloc_initialized_string(strlen(player->error), player->error);
  CAMLreturn(error_v);
}


/* Decode with the system libjpeg and transform to display orientation while
   copying rows. JPEG has no alpha channel, so opaque RGBA is already the
   premultiplied representation. Decode state lives outside the setjmp frame:
   automatic variables modified before a longjmp are indeterminate after it. */
static int logseq_decode_jpeg_linux(const unsigned char *data, size_t data_length, bool color_manage,
    unsigned char **pixels_out, size_t *width_out, size_t *height_out,
    size_t *size_out, char *error_out, size_t error_size) {
  struct logseq_jpeg_decode_state *state = calloc(1, sizeof(*state));
  if (!state) {
    snprintf(error_out, error_size, "Cannot allocate JPEG decoder");
    return -1;
  }

  state->decoder.err = jpeg_std_error(&state->error.base);
  state->error.base.error_exit = logseq_jpeg_error_exit;
  state->error.base.output_message = logseq_jpeg_output_message;
  state->error.message[0] = '\0';
  if (setjmp(state->error.jump)) {
    snprintf(error_out, error_size, "%s",
      state->error.message[0] ? state->error.message : "Cannot decode JPEG");
    /* libjpeg keeps mem NULL until its memory manager is usable, so destroy
       is safe even when initialization raised partway through creation. */
    logseq_jpeg_decode_cleanup(state);
    return -1;
  }

  jpeg_create_decompress(&state->decoder);
  jpeg_mem_src(&state->decoder, data, data_length);
  if (color_manage) jpeg_save_markers(&state->decoder, JPEG_APP0 + 2, 0xffff);
  jpeg_read_header(&state->decoder, TRUE);
  bool cmyk = state->decoder.jpeg_color_space == JCS_CMYK ||
    state->decoder.jpeg_color_space == JCS_YCCK;
  bool gray = state->decoder.jpeg_color_space == JCS_GRAYSCALE;
  bool inverted_cmyk = cmyk && state->decoder.saw_Adobe_marker;
  if (color_manage) {
    JOCTET *profile = NULL;
    unsigned int length = 0;
    if (jpeg_read_icc_profile(&state->decoder, &profile, &length)) {
      cmsUInt32Number input = cmyk ? (inverted_cmyk ? TYPE_CMYK_8_REV : TYPE_CMYK_8) :
        (gray ? TYPE_GRAY_8 : TYPE_RGB_8);
      state->to_srgb = logseq_color_to_srgb(profile, length, input, TYPE_RGB_8, 0);
    }
    free(profile);
  }
  bool gray_input = gray && state->to_srgb;
  state->decoder.out_color_space = cmyk ? JCS_CMYK : (gray_input ? JCS_GRAYSCALE : JCS_RGB);
  jpeg_start_decompress(&state->decoder);

  size_t source_width = state->decoder.output_width;
  size_t source_height = state->decoder.output_height;
  int components = state->decoder.output_components;
  if (!source_width || !source_height || components != (cmyk ? 4 : (gray_input ? 1 : 3)))
    logseq_jpeg_fail(&state->error, "Unsupported JPEG dimensions or color channels");
  int orientation = logseq_jpeg_exif_orientation(data, data_length);
  int transpose = orientation >= 5;
  size_t width = transpose ? source_height : source_width;
  size_t height = transpose ? source_width : source_height;
  if (width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4) ||
      width > Max_long || height > Max_long)
    logseq_jpeg_fail(&state->error, "JPEG bitmap dimensions overflow");
  size_t size = width * height * 4;
  if (size > Max_long)
    logseq_jpeg_fail(&state->error, "JPEG bitmap size overflow");
  if (source_width > SIZE_MAX / (size_t)components)
    logseq_jpeg_fail(&state->error, "JPEG scanline size overflow");
  size_t row_size = source_width * (size_t)components;

  state->pixels = calloc(1, size);
  state->row = malloc(row_size);
  if (state->to_srgb) state->srgb_row = malloc(source_width * 3);
  if (!state->pixels || !state->row || (state->to_srgb && !state->srgb_row))
    logseq_jpeg_fail(&state->error, "Cannot allocate JPEG bitmap");

  while (state->decoder.output_scanline < state->decoder.output_height) {
    JSAMPROW rows[1] = { state->row };
    size_t y = state->decoder.output_scanline;
    if (jpeg_read_scanlines(&state->decoder, rows, 1) != 1)
      logseq_jpeg_fail(&state->error, "Incomplete JPEG scanline data");
    if (state->to_srgb)
      cmsDoTransform(state->to_srgb, state->row, state->srgb_row, (cmsUInt32Number)source_width);
    for (size_t x = 0; x < source_width; x++) {
      const unsigned char *source = state->srgb_row ? state->srgb_row + x * 3 :
        state->row + x * (size_t)components;
      unsigned char red = source[0], green = source[1], blue = source[2];
      /* Adobe CMYK and YCCK store inverted components. */
      if (cmyk && !state->to_srgb) {
        unsigned int black = inverted_cmyk ? source[3] : 255 - source[3];
        red = ((inverted_cmyk ? red : 255 - red) * black + 127) / 255;
        green = ((inverted_cmyk ? green : 255 - green) * black + 127) / 255;
        blue = ((inverted_cmyk ? blue : 255 - blue) * black + 127) / 255;
      }
      size_t dx, dy;
      switch (orientation) {
      case 2: dx = source_width - 1 - x; dy = y; break;
      case 3: dx = source_width - 1 - x; dy = source_height - 1 - y; break;
      case 4: dx = x; dy = source_height - 1 - y; break;
      case 5: dx = y; dy = x; break;
      case 6: dx = source_height - 1 - y; dy = x; break;
      case 7: dx = source_height - 1 - y; dy = source_width - 1 - x; break;
      case 8: dx = y; dy = source_width - 1 - x; break;
      default: dx = x; dy = y; break;
      }
      unsigned char *target = state->pixels + (dy * width + dx) * 4;
      target[0] = red;
      target[1] = green;
      target[2] = blue;
      target[3] = 255;
    }
  }

  if (!jpeg_finish_decompress(&state->decoder))
    logseq_jpeg_fail(&state->error, "Incomplete JPEG image data");
  if (state->error.base.num_warnings > 0)
    logseq_jpeg_fail(&state->error, "Truncated or corrupt JPEG data");
  *pixels_out = state->pixels;
  *width_out = width;
  *height_out = height;
  *size_out = size;
  state->pixels = NULL;
  logseq_jpeg_decode_cleanup(state);
  return 0;
}

/* Keep libwebp optional for the Linux host. */
typedef int (*LogseqWebPGetInfo)(const uint8_t *, size_t, int *, int *);
typedef uint8_t *(*LogseqWebPDecodeRGBAInto)(const uint8_t *, size_t, uint8_t *, size_t, int);
typedef size_t (*LogseqWebPEncodeRGBA)(const uint8_t *, int, int, int, float, uint8_t **);
typedef void (*LogseqWebPFree)(void *);

static struct {
  void *library;
  LogseqWebPGetInfo get_info;
  LogseqWebPDecodeRGBAInto decode_rgba_into;
  LogseqWebPEncodeRGBA encode_rgba;
  LogseqWebPFree free_buffer;
} logseq_webp;

static void logseq_webp_load(void) {
  const char *candidates[] = { "libwebp.so.7", "libwebp.so" };
  for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
    logseq_webp.library = dlopen(candidates[i], RTLD_NOW | RTLD_LOCAL);
    if (logseq_webp.library) break;
  }
  if (!logseq_webp.library) return;
  logseq_webp.get_info = (LogseqWebPGetInfo)dlsym(logseq_webp.library, "WebPGetInfo");
  logseq_webp.decode_rgba_into = (LogseqWebPDecodeRGBAInto)dlsym(logseq_webp.library, "WebPDecodeRGBAInto");
  logseq_webp.encode_rgba = (LogseqWebPEncodeRGBA)dlsym(logseq_webp.library, "WebPEncodeRGBA");
  logseq_webp.free_buffer = (LogseqWebPFree)dlsym(logseq_webp.library, "WebPFree");
}

static pthread_once_t logseq_webp_once = PTHREAD_ONCE_INIT;

static int logseq_is_webp(const unsigned char *data, size_t data_length) {
  return data_length >= 12 && memcmp(data, "RIFF", 4) == 0 && memcmp(data + 8, "WEBP", 4) == 0;
}

enum { LOGSEQ_WEBP_ANIMATION = 0x02, LOGSEQ_WEBP_ICC = 0x20 };

static uint8_t logseq_webp_flags(const uint8_t *data, size_t data_length) {
  return data_length >= 21 && memcmp(data + 12, "VP8X", 4) == 0 ? data[20] : 0;
}

static int logseq_is_png(const unsigned char *data, size_t data_length) {
  static const unsigned char signature[8] = { 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
  return data_length >= 8 && memcmp(data, signature, 8) == 0;
}

struct logseq_png_decode_state {
  const unsigned char *data;
  size_t length;
  size_t offset;
  char error[160];
  unsigned char *pixels;
  png_bytep *rows;
};

static void logseq_png_memory_error(png_structp png, png_const_charp message) {
  struct logseq_png_decode_state *state = png_get_error_ptr(png);
  if (state) snprintf(state->error, sizeof state->error, "%s", message ? message : "PNG decode error");
  longjmp(png_jmpbuf(png), 1);
}

static void logseq_png_memory_warning(png_structp png, png_const_charp message) {
  (void)png;
  (void)message;
}

static void logseq_png_memory_read(png_structp png, png_bytep output, png_size_t length) {
  struct logseq_png_decode_state *state = png_get_io_ptr(png);
  if (!state || state->offset > state->length || length > state->length - state->offset)
    png_error(png, "Unexpected end of PNG data");
  memcpy(output, state->data + state->offset, length);
  state->offset += length;
}

static int logseq_decode_png_linux(const unsigned char *data, size_t data_length,
    unsigned char **pixels_out, size_t *width_out, size_t *height_out,
    size_t *size_out, char *error_out, size_t error_size) {
  struct logseq_png_decode_state *state = calloc(1, sizeof(*state));
  if (!state) {
    snprintf(error_out, error_size, "Cannot allocate PNG decoder state");
    return -1;
  }
  state->data = data;
  state->length = data_length;
  png_structp png = png_create_read_struct(PNG_LIBPNG_VER_STRING, state,
    logseq_png_memory_error, logseq_png_memory_warning);
  if (!png) {
    free(state);
    snprintf(error_out, error_size, "Cannot allocate PNG decoder");
    return -1;
  }
  png_infop info = png_create_info_struct(png);
  if (!info) {
    png_destroy_read_struct(&png, NULL, NULL);
    free(state);
    snprintf(error_out, error_size, "Cannot allocate PNG metadata");
    return -1;
  }
  if (setjmp(png_jmpbuf(png))) {
    snprintf(error_out, error_size, "%s", state->error[0] ? state->error : "Cannot decode PNG data");
    png_destroy_read_struct(&png, &info, NULL);
    free(state->rows);
    free(state->pixels);
    free(state);
    return -1;
  }

  png_set_read_fn(png, state, logseq_png_memory_read);
  /* Reject corrupt ancillary chunks too. Discarding tRNS would turn
     transparent pixels opaque. */
  png_set_crc_action(png, PNG_CRC_ERROR_QUIT, PNG_CRC_ERROR_QUIT);
  png_read_info(png, info);
  png_uint_32 source_width = png_get_image_width(png, info);
  png_uint_32 source_height = png_get_image_height(png, info);
  size_t width = source_width;
  size_t height = source_height;
  if (!width || !height || width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4) ||
      width > Max_long || height > Max_long || width > INT32_MAX / 4 ||
      height > SIZE_MAX / sizeof(png_bytep))
    png_error(png, "PNG bitmap dimensions overflow");
  size_t size = width * height * 4;
  if (size > Max_long) png_error(png, "PNG bitmap size overflow");

  int bit_depth = png_get_bit_depth(png, info);
  int color_type = png_get_color_type(png, info);
  png_set_expand(png);
  if (bit_depth == 16) png_set_scale_16(png);
  png_set_gray_to_rgb(png);
  bool has_alpha = (color_type & PNG_COLOR_MASK_ALPHA) != 0 ||
    png_get_valid(png, info, PNG_INFO_tRNS);
  if (!has_alpha) png_set_add_alpha(png, 0xff, PNG_FILLER_AFTER);
  png_set_interlace_handling(png);
  png_read_update_info(png, info);
  if (png_get_bit_depth(png, info) != 8 || png_get_channels(png, info) != 4 ||
      png_get_rowbytes(png, info) != width * 4)
    png_error(png, "Unsupported PNG channel layout");

  state->pixels = malloc(size);
  state->rows = malloc(height * sizeof(*state->rows));
  if (!state->pixels || !state->rows) png_error(png, "Cannot allocate PNG bitmap");
  for (size_t y = 0; y < height; y++) state->rows[y] = state->pixels + y * width * 4;
  png_read_image(png, state->rows);
  png_read_end(png, info);
  if (state->offset != state->length) png_error(png, "Data after the PNG IEND chunk");

  /* The scene bitmap format is premultiplied RGBA. PNG stores straight
     alpha, so apply the same rounding conversion used for WebP and the
     portable decoder. */
  for (size_t offset = 0; offset < size; offset += 4) {
    unsigned int alpha = state->pixels[offset + 3];
    for (size_t channel = 0; channel < 3; channel++)
      state->pixels[offset + channel] = (uint8_t)((state->pixels[offset + channel] * alpha + 127) / 255);
  }
  *pixels_out = state->pixels;
  *width_out = width;
  *height_out = height;
  *size_out = size;
  png_destroy_read_struct(&png, &info, NULL);
  free(state->rows);
  free(state);
  return 0;
}

static int logseq_decode_webp_linux(const unsigned char *data, size_t data_length, bool premultiply,
    unsigned char **pixels_out, size_t *width_out, size_t *height_out,
    size_t *size_out, char *error_out, size_t error_size) {
  if (pthread_once(&logseq_webp_once, logseq_webp_load) != 0 ||
      !logseq_webp.get_info || !logseq_webp.decode_rgba_into) {
    snprintf(error_out, error_size, "WebP decoding requires libwebp");
    return -1;
  }
  if (logseq_webp_flags(data, data_length) & LOGSEQ_WEBP_ANIMATION) {
    snprintf(error_out, error_size, "Animated WebP is unsupported");
    return -1;
  }
  int encoded_width = 0, encoded_height = 0;
  if (!logseq_webp.get_info(data, data_length, &encoded_width, &encoded_height) ||
      encoded_width <= 0 || encoded_height <= 0) {
    snprintf(error_out, error_size, "Malformed or corrupt WebP data");
    return -1;
  }
  size_t width = (size_t)encoded_width;
  size_t height = (size_t)encoded_height;
  if (width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4) ||
      width > Max_long || height > Max_long || width > INT_MAX / 4) {
    snprintf(error_out, error_size, "WebP bitmap dimensions overflow");
    return -1;
  }
  size_t size = width * height * 4;
  if (size > Max_long) {
    snprintf(error_out, error_size, "WebP bitmap size overflow");
    return -1;
  }
  unsigned char *pixels = malloc(size);
  if (!pixels) {
    snprintf(error_out, error_size, "Cannot allocate WebP bitmap");
    return -1;
  }
  if (!logseq_webp.decode_rgba_into(data, data_length, pixels, size, (int)(width * 4))) {
    free(pixels);
    snprintf(error_out, error_size, "Cannot decode WebP image data");
    return -1;
  }
  if (logseq_apply_rgba_orientation(&pixels, &width, &height,
      logseq_webp_exif_orientation(data, data_length), error_out, error_size) != 0) {
    free(pixels);
    return -1;
  }
  if (premultiply)
    for (size_t offset = 0; offset < size; offset += 4) {
      unsigned int alpha = pixels[offset + 3];
      for (size_t channel = 0; channel < 3; channel++)
        pixels[offset + channel] = (uint8_t)((pixels[offset + channel] * alpha + 127) / 255);
    }
  *pixels_out = pixels;
  *width_out = width;
  *height_out = height;
  *size_out = size;
  return 0;
}

/* AVIF/HEIC use the system HEIF decoder when present. Like the other optional
   codec libraries, libheif is loaded at runtime so the host keeps its existing
   link-time footprint and only the affected image fails on minimal systems. */
typedef struct {
  int code;
  int subcode;
  const char *message;
} LogseqHeifError;

typedef void *(*LogseqHeifContextAlloc)(void);
typedef void (*LogseqHeifContextFree)(void *);
typedef LogseqHeifError (*LogseqHeifReadMemory)(void *, const void *, size_t, const void *);
typedef LogseqHeifError (*LogseqHeifPrimaryHandle)(void *, void **);
typedef int (*LogseqHeifPremultiplied)(const void *);
typedef LogseqHeifError (*LogseqHeifDecodeImage)(const void *, void **, int, int, const void *);
typedef int (*LogseqHeifImageWidth)(const void *, int);
typedef int (*LogseqHeifImageHeight)(const void *, int);
typedef const uint8_t *(*LogseqHeifPlaneReadonly)(const void *, int, int *);
typedef void (*LogseqHeifImageRelease)(const void *);
typedef void (*LogseqHeifHandleRelease)(const void *);

static struct {
  void *library;
  LogseqHeifContextAlloc context_alloc;
  LogseqHeifContextFree context_free;
  LogseqHeifReadMemory read_memory;
  LogseqHeifPrimaryHandle primary_handle;
  LogseqHeifPremultiplied image_premultiplied;
  LogseqHeifDecodeImage decode_image;
  LogseqHeifImageWidth image_width;
  LogseqHeifImageHeight image_height;
  LogseqHeifPlaneReadonly plane_readonly;
  LogseqHeifImageRelease image_release;
  LogseqHeifHandleRelease handle_release;
} logseq_heif;

static void logseq_heif_load(void) {
  const char *candidates[] = { "libheif.so.1", "libheif.so" };
  for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
    logseq_heif.library = dlopen(candidates[i], RTLD_NOW | RTLD_LOCAL);
    if (logseq_heif.library) break;
  }
  if (!logseq_heif.library) return;
  logseq_heif.context_alloc = (LogseqHeifContextAlloc)dlsym(logseq_heif.library, "heif_context_alloc");
  logseq_heif.context_free = (LogseqHeifContextFree)dlsym(logseq_heif.library, "heif_context_free");
  logseq_heif.read_memory = (LogseqHeifReadMemory)dlsym(logseq_heif.library, "heif_context_read_from_memory_without_copy");
  logseq_heif.primary_handle = (LogseqHeifPrimaryHandle)dlsym(logseq_heif.library, "heif_context_get_primary_image_handle");
  logseq_heif.image_premultiplied = (LogseqHeifPremultiplied)dlsym(logseq_heif.library, "heif_image_is_premultiplied_alpha");
  logseq_heif.decode_image = (LogseqHeifDecodeImage)dlsym(logseq_heif.library, "heif_decode_image");
  logseq_heif.image_width = (LogseqHeifImageWidth)dlsym(logseq_heif.library, "heif_image_get_width");
  logseq_heif.image_height = (LogseqHeifImageHeight)dlsym(logseq_heif.library, "heif_image_get_height");
  logseq_heif.plane_readonly = (LogseqHeifPlaneReadonly)dlsym(logseq_heif.library, "heif_image_get_plane_readonly");
  logseq_heif.image_release = (LogseqHeifImageRelease)dlsym(logseq_heif.library, "heif_image_release");
  logseq_heif.handle_release = (LogseqHeifHandleRelease)dlsym(logseq_heif.library, "heif_image_handle_release");
}

static pthread_once_t logseq_heif_once = PTHREAD_ONCE_INIT;

static int logseq_heif_available(void) {
  return pthread_once(&logseq_heif_once, logseq_heif_load) == 0 &&
    logseq_heif.context_alloc && logseq_heif.context_free &&
    logseq_heif.read_memory && logseq_heif.primary_handle &&
    logseq_heif.image_premultiplied && logseq_heif.decode_image &&
    logseq_heif.image_width && logseq_heif.image_height &&
    logseq_heif.plane_readonly && logseq_heif.image_release &&
    logseq_heif.handle_release;
}

static void logseq_heif_error(char *error_out, size_t error_size,
    const char *action, LogseqHeifError error) {
  snprintf(error_out, error_size, "%s: %s", action,
    error.message ? error.message : "unknown HEIF decoder error");
}

static int logseq_decode_heif_linux(const unsigned char *data, size_t data_length,
    unsigned char **pixels_out, size_t *width_out, size_t *height_out,
    size_t *size_out, char *error_out, size_t error_size) {
  if (!logseq_heif_available()) {
    snprintf(error_out, error_size, "AVIF/HEIC decoding requires libheif");
    return -1;
  }
  void *context = NULL;
  void *handle = NULL;
  void *image = NULL;
  unsigned char *pixels = NULL;
  int status = -1;
  context = logseq_heif.context_alloc();
  if (!context) {
    snprintf(error_out, error_size, "Cannot allocate HEIF decoder");
    goto done;
  }
  LogseqHeifError error = logseq_heif.read_memory(context, data, data_length, NULL);
  if (error.code != 0) {
    logseq_heif_error(error_out, error_size, "Cannot parse AVIF/HEIC data", error);
    goto done;
  }
  error = logseq_heif.primary_handle(context, &handle);
  if (error.code != 0 || !handle) {
    logseq_heif_error(error_out, error_size, "Cannot find primary AVIF/HEIC image", error);
    goto done;
  }
  /* heif_colorspace_RGB is 1, heif_chroma_interleaved_RGBA is 11. The decoder
     applies container rotation/cropping/mirroring transformations. */
  error = logseq_heif.decode_image(handle, &image, 1, 11, NULL);
  if (error.code != 0 || !image) {
    logseq_heif_error(error_out, error_size, "Cannot decode AVIF/HEIC image data", error);
    goto done;
  }
  /* heif_channel_interleaved is 10. */
  int premultiplied = logseq_heif.image_premultiplied(image);
  int decoded_width = logseq_heif.image_width(image, 10);
  int decoded_height = logseq_heif.image_height(image, 10);
  if (decoded_width <= 0 || decoded_height <= 0) {
    snprintf(error_out, error_size, "Invalid AVIF/HEIC bitmap dimensions");
    goto done;
  }
  size_t width = (size_t)decoded_width;
  size_t height = (size_t)decoded_height;
  if (width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4) ||
      width > Max_long || height > Max_long) {
    snprintf(error_out, error_size, "AVIF/HEIC bitmap dimensions overflow");
    goto done;
  }
  size_t size = width * height * 4;
  if (size > Max_long) {
    snprintf(error_out, error_size, "AVIF/HEIC bitmap size overflow");
    goto done;
  }
  int stride = 0;
  const uint8_t *plane = logseq_heif.plane_readonly(image, 10, &stride);
  if (!plane || stride < 0 || (size_t)stride < width * 4) {
    snprintf(error_out, error_size, "Missing AVIF/HEIC RGBA bitmap data");
    goto done;
  }
  pixels = malloc(size);
  if (!pixels) {
    snprintf(error_out, error_size, "Cannot allocate AVIF/HEIC bitmap");
    goto done;
  }
  for (size_t y = 0; y < height; y++)
    memcpy(pixels + y * width * 4, plane + y * (size_t)stride, width * 4);
  if (!premultiplied) {
    for (size_t offset = 0; offset < size; offset += 4) {
      unsigned int alpha = pixels[offset + 3];
      pixels[offset] = (unsigned char)((pixels[offset] * alpha + 127) / 255);
      pixels[offset + 1] = (unsigned char)((pixels[offset + 1] * alpha + 127) / 255);
      pixels[offset + 2] = (unsigned char)((pixels[offset + 2] * alpha + 127) / 255);
    }
  }
  *pixels_out = pixels;
  *width_out = width;
  *height_out = height;
  *size_out = size;
  pixels = NULL;
  status = 0;

done:
  free(pixels);
  if (image) logseq_heif.image_release(image);
  if (handle) logseq_heif.handle_release(handle);
  if (context) logseq_heif.context_free(context);
  return status;
}

static int logseq_decode_platform_linux(const unsigned char *data, size_t data_length,
    unsigned char **pixels_out, size_t *width_out, size_t *height_out,
    size_t *size_out, char *error_out, size_t error_size) {
  if (logseq_is_webp(data, data_length))
    return logseq_decode_webp_linux(data, data_length, true, pixels_out, width_out, height_out,
      size_out, error_out, error_size);
  if (logseq_is_png(data, data_length))
    return logseq_decode_png_linux(data, data_length, pixels_out, width_out, height_out,
      size_out, error_out, error_size);
  /* Host_image routes only positively sniffed JPEG, PNG, WebP, or HEIF input
     here. Keep the HEIF container brand parser in OCaml rather than
     duplicating it in C. */
  if (data_length < 3 || data[0] != 0xff || data[1] != 0xd8 || data[2] != 0xff)
    return logseq_decode_heif_linux(data, data_length, pixels_out, width_out, height_out,
      size_out, error_out, error_size);
  return logseq_decode_jpeg_linux(data, data_length, false, pixels_out, width_out, height_out,
    size_out, error_out, error_size);
}

enum logseq_publish_format { LOGSEQ_PUBLISH_PNG, LOGSEQ_PUBLISH_JPEG, LOGSEQ_PUBLISH_WEBP };

enum logseq_publish_status { LOGSEQ_PUBLISH_FAILED, LOGSEQ_PUBLISH_ENCODED, LOGSEQ_PUBLISH_ORIGINAL };

struct logseq_png_metadata {
  int orientation;
  bool has_profile;
  size_t idat;
  size_t first_frame;
};

/* For APNG with a separate poster, fcTL follows the first IDAT. When fcTL
   precedes IDAT, the default libpng image already is the first frame. */
static struct logseq_png_metadata logseq_publish_png_metadata(const uint8_t *data,
    size_t length) {
  struct logseq_png_metadata info = { .orientation = 1 };
  bool animated = false, found_frame = false;
  for (size_t offset = 8; length - offset >= 12;) {
    size_t chunk_length = logseq_exif_u32(data + offset, 0);
    if (chunk_length > length - offset - 12) break;
    const uint8_t *type = data + offset + 4;
    const uint8_t *payload = type + 4;
    if (memcmp(type, "iCCP", 4) == 0) info.has_profile = true;
    if (memcmp(type, "acTL", 4) == 0 && !info.idat && chunk_length == 8 &&
        logseq_exif_u32(payload, 0) > 0)
      animated = true;
    if (memcmp(type, "IDAT", 4) == 0 && !info.idat) info.idat = offset;
    if (animated && !found_frame && memcmp(type, "fcTL", 4) == 0) {
      found_frame = true;
      if (info.idat) info.first_frame = offset;
    }
    if (memcmp(type, "eXIf", 4) == 0)
      info.orientation = logseq_tiff_exif_orientation(payload, chunk_length);
    if (memcmp(type, "IEND", 4) == 0) break;
    offset += chunk_length + 12;
  }
  return info;
}

static void logseq_png_store_u32(uint8_t *out, uint32_t value) {
  for (int i = 0; i < 4; i++) out[i] = (uint8_t)(value >> (24 - 8 * i));
}

static bool logseq_png_check_crc(const uint8_t *chunk, size_t length) {
  return SDL_crc32(0, chunk + 4, length + 4) == logseq_exif_u32(chunk + 8 + length, 0);
}

struct logseq_png_frame {
  uint32_t width, height, x, y;
};

/* Turn the animation's first fdAT frame into a regular PNG, reusing the
   poster's palette and color metadata. The caller restores the canvas. */
static uint8_t *logseq_publish_apng_frame(const uint8_t *data, size_t length,
    struct logseq_png_metadata info, struct logseq_png_frame *frame, size_t *out_length) {
  const uint8_t *control = data + info.first_frame;
  if (info.idat < 33 || logseq_exif_u32(data + 8, 0) != 13 ||
      memcmp(data + 12, "IHDR", 4) != 0 || !logseq_png_check_crc(data + 8, 13) ||
      length - info.first_frame < 38 || logseq_exif_u32(control, 0) != 26 ||
      !logseq_png_check_crc(control, 26) || logseq_exif_u32(control + 8, 0) != 0)
    return NULL;
  *frame = (struct logseq_png_frame) {
    .width = logseq_exif_u32(control + 12, 0), .height = logseq_exif_u32(control + 16, 0),
    .x = logseq_exif_u32(control + 20, 0), .y = logseq_exif_u32(control + 24, 0)
  };
  uint32_t width = logseq_exif_u32(data + 16, 0), height = logseq_exif_u32(data + 20, 0);
  if (frame->width == 0 || frame->height == 0 || frame->width > width ||
      frame->height > height || frame->x > width - frame->width ||
      frame->y > height - frame->height || control[32] > 2 || control[33] > 1)
    return NULL;
  uint8_t *png = malloc(length);
  if (!png) return NULL;
  memcpy(png, data, 33);
  size_t written = 33;
  for (size_t offset = 33; offset < info.idat;) {
    size_t chunk_size = (size_t)logseq_exif_u32(data + offset, 0) + 12;
    if (memcmp(data + offset + 4, "acTL", 4) != 0) {
      memcpy(png + written, data + offset, chunk_size);
      written += chunk_size;
    }
    offset += chunk_size;
  }
  logseq_png_store_u32(png + 16, frame->width);
  logseq_png_store_u32(png + 20, frame->height);
  logseq_png_store_u32(png + 29, SDL_crc32(0, png + 12, 17));
  size_t header_length = written;
  uint32_t sequence = 1;
  for (size_t offset = info.first_frame + 38; length - offset >= 12;) {
    const uint8_t *chunk = data + offset;
    size_t chunk_length = logseq_exif_u32(chunk, 0);
    if (chunk_length > length - offset - 12) break;
    if (memcmp(chunk + 4, "fcTL", 4) == 0 || memcmp(chunk + 4, "IEND", 4) == 0) {
      if (written == header_length) break;
      static const uint8_t iend[] = {0, 0, 0, 0, 'I', 'E', 'N', 'D', 174, 66, 96, 130};
      memcpy(png + written, iend, sizeof(iend));
      *out_length = written + sizeof(iend);
      return png;
    }
    if (memcmp(chunk + 4, "fdAT", 4) == 0) {
      if (chunk_length < 4 || logseq_exif_u32(chunk + 8, 0) != sequence++ ||
          !logseq_png_check_crc(chunk, chunk_length))
        break;
      size_t payload = chunk_length - 4;
      logseq_png_store_u32(png + written, (uint32_t)payload);
      memcpy(png + written + 4, "IDAT", 4);
      memcpy(png + written + 8, chunk + 12, payload);
      logseq_png_store_u32(png + written + 8 + payload,
        SDL_crc32(0, png + written + 4, payload + 4));
      written += payload + 12;
    }
    offset += chunk_length + 12;
  }
  free(png);
  return NULL;
}

struct logseq_publish_png_reader {
  const uint8_t *next;
  size_t remaining;
  uint8_t *pixels;
  png_bytep *rows;
  uint8_t *srgb_row;
  cmsHTRANSFORM to_srgb;
};

static void logseq_png_read(png_structp png, png_bytep buffer, png_size_t size) {
  struct logseq_publish_png_reader *reader = png_get_io_ptr(png);
  if (size > reader->remaining) png_error(png, "Truncated PNG");
  memcpy(buffer, reader->next, size);
  reader->next += size;
  reader->remaining -= size;
}

/* The simplified libpng reader applies gamma conversion. Read tagged PNGs
   without that conversion so Little CMS receives the original samples. */
static uint8_t *logseq_publish_read_tagged_png(const uint8_t *data, size_t length,
    size_t *width, size_t *height, bool *invalid_profile) {
  struct logseq_publish_png_reader *reader = calloc(1, sizeof(*reader));
  if (!reader) return NULL;
  png_structp png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
  png_infop info = png ? png_create_info_struct(png) : NULL;
  uint8_t *result = NULL;
  if (!info || setjmp(png_jmpbuf(png))) goto cleanup;
  reader->next = data;
  reader->remaining = length;
  png_set_read_fn(png, reader, logseq_png_read);
  png_read_info(png, info);
  png_uint_32 w, h;
  int depth, type;
  if (!png_get_IHDR(png, info, &w, &h, &depth, &type, NULL, NULL, NULL) ||
      w == 0 || w > INT_MAX / 4 || h == 0 || h > INT_MAX ||
      h > SIZE_MAX / ((size_t)w * 4) || h > SIZE_MAX / sizeof(*reader->rows))
    goto cleanup;
  bool gray = type == PNG_COLOR_TYPE_GRAY || type == PNG_COLOR_TYPE_GRAY_ALPHA;
  bool wide = depth == 16;
  cmsUInt32Number input = gray ? TYPE_GRAYA_8 : TYPE_RGBA_8;
  cmsUInt32Number flags = cmsFLAGS_COPY_ALPHA;
  if (wide) {
    input = gray ? TYPE_GRAYA_16 : TYPE_RGBA_16;
    if (SDL_BYTEORDER == SDL_LIL_ENDIAN) png_set_swap(png);
    /* The optimized 16-to-8 transform can flatten linear RGB shadows. */
    flags |= cmsFLAGS_NOOPTIMIZE;
  }
  png_charp name;
  png_bytep profile;
  png_uint_32 profile_length;
  int compression;
  if (png_get_iCCP(png, info, &name, &compression, &profile, &profile_length))
    reader->to_srgb = logseq_color_to_srgb(profile, profile_length,
      input, TYPE_RGBA_8, flags);
  if (!reader->to_srgb) {
    *invalid_profile = true;
    goto cleanup;
  }
  if (type == PNG_COLOR_TYPE_PALETTE) png_set_palette_to_rgb(png);
  if (gray && depth < 8) png_set_expand_gray_1_2_4_to_8(png);
  if (png_get_valid(png, info, PNG_INFO_tRNS)) png_set_tRNS_to_alpha(png);
  else if (!(type & PNG_COLOR_MASK_ALPHA)) png_set_filler(png, 0xffff, PNG_FILLER_AFTER);
  png_set_interlace_handling(png);
  png_read_update_info(png, info);
  size_t stride = (size_t)w * 4;
  size_t input_pixel_bytes = (gray ? 2 : 4) * (wide ? 2 : 1);
  if (w > SIZE_MAX / input_pixel_bytes) goto cleanup;
  size_t input_stride = (size_t)w * input_pixel_bytes;
  size_t row_capacity = input_stride > stride ? input_stride : stride;
  if (png_get_rowbytes(png, info) != input_stride || h > SIZE_MAX / row_capacity)
    goto cleanup;
  reader->pixels = calloc(h, row_capacity);
  reader->rows = malloc((size_t)h * sizeof(*reader->rows));
  bool needs_scratch = gray || wide;
  if (needs_scratch) reader->srgb_row = malloc(stride);
  if (!reader->pixels || !reader->rows || (needs_scratch && !reader->srgb_row)) goto cleanup;
  for (png_uint_32 y = 0; y < h; y++)
    reader->rows[y] = reader->pixels + y * row_capacity;
  png_read_image(png, reader->rows);
  png_read_end(png, NULL);
  for (png_uint_32 y = 0; y < h; y++) {
    uint8_t *row = reader->rows[y];
    /* Pack output rows towards the start after converting at source precision. */
    cmsDoTransform(reader->to_srgb, row, needs_scratch ? reader->srgb_row : row, w);
    if (needs_scratch) memcpy(reader->pixels + y * stride, reader->srgb_row, stride);
  }
  *width = w;
  *height = h;
  result = reader->pixels;
  reader->pixels = NULL;
cleanup:
  if (png) png_destroy_read_struct(&png, &info, NULL);
  if (reader->to_srgb) cmsDeleteTransform(reader->to_srgb);
  free(reader->pixels);
  free(reader->rows);
  free(reader->srgb_row);
  free(reader);
  return result;
}

static uint8_t *logseq_publish_read_png(const uint8_t *data, size_t length,
    size_t *width, size_t *height) {
  png_image image = { .version = PNG_IMAGE_VERSION };
  uint8_t *pixels = NULL;
  if (png_image_begin_read_from_memory(&image, data, length) &&
      image.width > 0 && image.width <= INT_MAX / 4 &&
      image.height > 0 && image.height <= INT_MAX &&
      image.height <= SIZE_MAX / ((size_t)image.width * 4)) {
    image.format = PNG_FORMAT_RGBA;
    pixels = malloc(PNG_IMAGE_SIZE(image));
    if (pixels && !png_image_finish_read(&image, NULL, pixels, 0, NULL)) {
      free(pixels);
      pixels = NULL;
    }
    *width = image.width;
    *height = image.height;
  }
  png_image_free(&image);
  return pixels;
}

static uint8_t *logseq_publish_read_png_frame(const uint8_t *data, size_t length,
    struct logseq_png_metadata info, size_t *width, size_t *height) {
  uint8_t *png = NULL;
  struct logseq_png_frame frame = {0};
  const uint8_t *encoded = data;
  if (info.first_frame) {
    png = logseq_publish_apng_frame(data, length, info, &frame, &length);
    if (!png) return NULL;
    encoded = png;
  }
  bool invalid_profile = false;
  uint8_t *pixels = info.has_profile
    ? logseq_publish_read_tagged_png(encoded, length, width, height, &invalid_profile) : NULL;
  if (!info.has_profile || invalid_profile)
    pixels = logseq_publish_read_png(encoded, length, width, height);
  free(png);
  if (!pixels || !info.first_frame) return pixels;

  size_t canvas_width = logseq_exif_u32(data + 16, 0);
  size_t canvas_height = logseq_exif_u32(data + 20, 0);
  if (*width == canvas_width && *height == canvas_height) return pixels;
  uint8_t *canvas = NULL;
  if (canvas_width <= INT_MAX / 4 && canvas_height <= INT_MAX &&
      canvas_height <= SIZE_MAX / (canvas_width * 4)) {
    size_t stride = canvas_width * 4;
    canvas = calloc(canvas_height, stride);
    if (canvas) {
      for (size_t y = 0; y < *height; y++)
        memcpy(canvas + (frame.y + y) * stride + (size_t)frame.x * 4,
          pixels + y * *width * 4, *width * 4);
      *width = canvas_width;
      *height = canvas_height;
    }
  }
  free(pixels);
  return canvas;
}

/* The animation decoder composites the first frame onto a transparent canvas. */
static struct {
  void *library;
  __typeof__(&WebPAnimDecoderNewInternal) create;
  __typeof__(&WebPAnimDecoderGetInfo) get_info;
  __typeof__(&WebPAnimDecoderGetNext) get_next;
  __typeof__(&WebPAnimDecoderDelete) destroy;
} logseq_webp_anim;

static void logseq_webp_anim_load(void) {
  logseq_webp_anim.library = dlopen("libwebpdemux.so.2", RTLD_NOW | RTLD_LOCAL);
  if (!logseq_webp_anim.library)
    logseq_webp_anim.library = dlopen("libwebpdemux.so", RTLD_NOW | RTLD_LOCAL);
  if (!logseq_webp_anim.library) return;
  logseq_webp_anim.create = dlsym(logseq_webp_anim.library, "WebPAnimDecoderNewInternal");
  logseq_webp_anim.get_info = dlsym(logseq_webp_anim.library, "WebPAnimDecoderGetInfo");
  logseq_webp_anim.get_next = dlsym(logseq_webp_anim.library, "WebPAnimDecoderGetNext");
  logseq_webp_anim.destroy = dlsym(logseq_webp_anim.library, "WebPAnimDecoderDelete");
}

static pthread_once_t logseq_webp_anim_once = PTHREAD_ONCE_INIT;

static bool logseq_webp_has_animation_decoder(void) {
  return pthread_once(&logseq_webp_anim_once, logseq_webp_anim_load) == 0 &&
    logseq_webp_anim.create && logseq_webp_anim.get_info &&
    logseq_webp_anim.get_next && logseq_webp_anim.destroy;
}

static uint8_t *logseq_publish_read_webp_frame(const uint8_t *data, size_t length,
    size_t *width, size_t *height) {
  WebPData input = { data, length };
  WebPAnimDecoder *decoder = logseq_webp_anim.create(&input, NULL, WEBP_DEMUX_ABI_VERSION);
  if (!decoder) return NULL;
  WebPAnimInfo info;
  uint8_t *frame, *pixels = NULL;
  int timestamp;
  if (logseq_webp_anim.get_info(decoder, &info) &&
      info.canvas_width > 0 && info.canvas_width <= INT_MAX / 4 &&
      info.canvas_height > 0 && info.canvas_height <= INT_MAX &&
      info.canvas_height <= SIZE_MAX / ((size_t)info.canvas_width * 4) &&
      logseq_webp_anim.get_next(decoder, &frame, &timestamp)) {
    size_t size = (size_t)info.canvas_width * info.canvas_height * 4;
    pixels = malloc(size);
    if (pixels) {
      memcpy(pixels, frame, size);
      *width = info.canvas_width;
      *height = info.canvas_height;
    }
  }
  logseq_webp_anim.destroy(decoder);
  return pixels;
}

static size_t logseq_publish_write_png(SDL_Surface *surface, uint8_t **output) {
  png_image image = { .version = PNG_IMAGE_VERSION, .width = surface->w,
    .height = surface->h, .format = PNG_FORMAT_RGBA };
  png_alloc_size_t length = PNG_IMAGE_PNG_SIZE_MAX(image);
  uint8_t *buffer = malloc(length);
  if (!buffer) return 0;
  int ok = png_image_write_to_memory(&image, buffer, &length, 0,
    surface->pixels, surface->pitch, NULL);
  png_image_free(&image);
  if (!ok) {
    free(buffer);
    return 0;
  }
  *output = buffer;
  return length;
}

struct logseq_jpeg_encode_state {
  struct jpeg_compress_struct encoder;
  struct logseq_jpeg_error error;
  char *data;
  size_t length;
};

static size_t logseq_publish_write_jpeg(SDL_Surface *surface, uint8_t **output) {
  SDL_Surface *rgb = SDL_ConvertSurface(surface, SDL_PIXELFORMAT_RGB24);
  if (!rgb) return 0;
  struct logseq_jpeg_encode_state *state = calloc(1, sizeof(*state));
  FILE *stream = state ? open_memstream(&state->data, &state->length) : NULL;
  bool ok = false;
  if (stream) {
    state->encoder.err = jpeg_std_error(&state->error.base);
    state->error.base.error_exit = logseq_jpeg_error_exit;
    state->error.base.output_message = logseq_jpeg_output_message;
    if (setjmp(state->error.jump) == 0) {
      jpeg_create_compress(&state->encoder);
      jpeg_stdio_dest(&state->encoder, stream);
      state->encoder.image_width = rgb->w;
      state->encoder.image_height = rgb->h;
      state->encoder.input_components = 3;
      state->encoder.in_color_space = JCS_RGB;
      jpeg_set_defaults(&state->encoder);
      jpeg_set_quality(&state->encoder, 90, TRUE);
      jpeg_start_compress(&state->encoder, TRUE);
      while (state->encoder.next_scanline < state->encoder.image_height) {
        JSAMPROW row = (uint8_t *)rgb->pixels + (size_t)state->encoder.next_scanline * rgb->pitch;
        jpeg_write_scanlines(&state->encoder, &row, 1);
      }
      jpeg_finish_compress(&state->encoder);
      ok = true;
    }
    jpeg_destroy_compress(&state->encoder);
    if (fclose(stream) != 0) ok = false;
  }
  SDL_DestroySurface(rgb);
  size_t length = 0;
  if (ok) {
    *output = (uint8_t *)state->data;
    length = state->length;
  } else if (state) {
    free(state->data);
  }
  free(state);
  return length;
}

static SDL_Surface *logseq_publish_scale(SDL_Surface *source, int max_edge) {
  int longest = source->w > source->h ? source->w : source->h;
  if (longest <= max_edge) return source;
  int width = (int)(((int64_t)source->w * max_edge + longest / 2) / longest);
  int height = (int)(((int64_t)source->h * max_edge + longest / 2) / longest);
  if (!SDL_SetSurfaceBlendMode(source, SDL_BLENDMODE_NONE) ||
      !SDL_PremultiplySurfaceAlpha(source, false)) return NULL;
  SDL_Surface *scaled = SDL_ScaleSurface(source, width > 0 ? width : 1,
    height > 0 ? height : 1, SDL_SCALEMODE_LINEAR);
  if (!scaled) return NULL;
  /* Filter premultiplied pixels, then restore straight alpha for the codecs. */
  for (int y = 0; y < scaled->h; y++) {
    uint8_t *row = (uint8_t *)scaled->pixels + (size_t)y * scaled->pitch;
    for (int x = 0; x < scaled->w; x++, row += 4) {
      unsigned int alpha = row[3];
      if (alpha > 0 && alpha < 255)
        for (size_t channel = 0; channel < 3; channel++)
          row[channel] = (uint8_t)((row[channel] * 255 + alpha / 2) / alpha);
    }
  }
  return scaled;
}

static enum logseq_publish_status logseq_publish_image_linux(const uint8_t *data,
    size_t length, enum logseq_publish_format format, int max_edge,
    uint8_t **output, size_t *output_length) {
  uint8_t *pixels = NULL;
  size_t width = 0, height = 0, size = 0;
  char error[128];
  if (length >= 8 && png_sig_cmp(data, 0, 8) == 0) {
    struct logseq_png_metadata info = logseq_publish_png_metadata(data, length);
    pixels = logseq_publish_read_png_frame(data, length, info, &width, &height);
    if (pixels && logseq_apply_rgba_orientation(&pixels, &width, &height,
        info.orientation, error, sizeof(error)) != 0) {
      free(pixels);
      return LOGSEQ_PUBLISH_FAILED;
    }
  } else if (logseq_is_webp(data, length)) {
    if (logseq_webp_flags(data, length) & LOGSEQ_WEBP_ANIMATION) {
      if (!logseq_webp_has_animation_decoder()) return LOGSEQ_PUBLISH_ORIGINAL;
      pixels = logseq_publish_read_webp_frame(data, length, &width, &height);
      if (!pixels || logseq_apply_rgba_orientation(&pixels, &width, &height,
          logseq_webp_exif_orientation(data, length), error, sizeof(error)) != 0) {
        free(pixels);
        return LOGSEQ_PUBLISH_FAILED;
      }
    } else if (logseq_decode_webp_linux(data, length, false, &pixels, &width, &height,
        &size, error, sizeof(error)) != 0) return LOGSEQ_PUBLISH_FAILED;
    size_t profile_length = 0;
    const uint8_t *profile = logseq_webp_chunk(data, length, "ICCP", LOGSEQ_WEBP_ICC,
      &profile_length);
    cmsHTRANSFORM to_srgb = logseq_color_to_srgb(profile, profile_length, TYPE_RGBA_8,
      TYPE_RGBA_8, cmsFLAGS_COPY_ALPHA);
    if (to_srgb) {
      for (size_t y = 0; y < height; y++) {
        uint8_t *row = pixels + y * width * 4;
        cmsDoTransform(to_srgb, row, row, (cmsUInt32Number)width);
      }
      cmsDeleteTransform(to_srgb);
    }
  } else if (length >= 3 && data[0] == 0xff && data[1] == 0xd8 && data[2] == 0xff) {
    if (logseq_decode_jpeg_linux(data, length, true, &pixels, &width, &height,
        &size, error, sizeof(error)) != 0) return LOGSEQ_PUBLISH_FAILED;
  }
  if (!pixels) return LOGSEQ_PUBLISH_FAILED;
  SDL_Surface *source = NULL;
  if (width <= INT_MAX / 4 && height <= INT_MAX)
    source = SDL_CreateSurfaceFrom((int)width, (int)height, SDL_PIXELFORMAT_RGBA32,
      pixels, (int)(width * 4));
  SDL_Surface *scaled = source ? logseq_publish_scale(source, max_edge) : NULL;
  if (scaled) {
    switch (format) {
    case LOGSEQ_PUBLISH_PNG:
      *output_length = logseq_publish_write_png(scaled, output);
      break;
    case LOGSEQ_PUBLISH_JPEG:
      *output_length = logseq_publish_write_jpeg(scaled, output);
      break;
    case LOGSEQ_PUBLISH_WEBP:
      if (pthread_once(&logseq_webp_once, logseq_webp_load) == 0 &&
          logseq_webp.encode_rgba && logseq_webp.free_buffer)
        *output_length = logseq_webp.encode_rgba(scaled->pixels,
          scaled->w, scaled->h, scaled->pitch, 90., output);
      break;
    }
  }
  if (scaled != source) SDL_DestroySurface(scaled);
  SDL_DestroySurface(source);
  free(pixels);
  return *output_length > 0 ? LOGSEQ_PUBLISH_ENCODED : LOGSEQ_PUBLISH_FAILED;
}

#endif

CAMLprim value logseq_native_set_icon_png(value window_id_v, value png_v) {
#if defined(__linux__) || defined(_WIN32)
  CAMLparam2(window_id_v, png_v);
  CAMLlocal1(message_v);
  SDL_Window *window = SDL_GetWindowFromID(Int_val(window_id_v));
  if (!window) {
    message_v = caml_copy_string(SDL_GetError());
    CAMLreturn(caml_alloc_some(message_v));
  }

#if defined(_WIN32)
  UINT width = 0, height = 0, decoded_size = 0;
  uint8_t *pixels = NULL;
  HRESULT decoded = logseq_decode_wic((BYTE *)String_val(png_v),
    (DWORD)caml_string_length(png_v), &pixels, &width, &height, &decoded_size);
  if (FAILED(decoded)) {
    message_v = caml_copy_string("could not decode the PNG");
    CAMLreturn(caml_alloc_some(message_v));
  }
#else
  /* The Linux package also runs with SDL 3.2, which has no SDL_LoadPNG. */
  size_t width = 0, height = 0;
  uint8_t *pixels = logseq_publish_read_png((const uint8_t *)String_val(png_v),
    caml_string_length(png_v), &width, &height);
  if (!pixels) {
    message_v = caml_copy_string("could not decode the PNG");
    CAMLreturn(caml_alloc_some(message_v));
  }
#endif

  SDL_Surface *surface = SDL_CreateSurfaceFrom((int)width, (int)height,
    SDL_PIXELFORMAT_RGBA32, pixels, (int)(width * 4));
  bool applied = surface && SDL_SetWindowIcon(window, surface);
  if (!applied) message_v = caml_copy_string(SDL_GetError());
  SDL_DestroySurface(surface);
  free(pixels);
  CAMLreturn(applied ? Val_none : caml_alloc_some(message_v));
#else
  (void)window_id_v;
  (void)png_v;
  caml_failwith("setting a PNG window icon is only supported on Linux and Windows");
#endif
}

typedef struct LogseqCpuPresenter {
  int window_id;
  SDL_Renderer *renderer;
  SDL_Texture *texture;
  int width;
  int height;
  struct LogseqCpuPresenter *next;
} LogseqCpuPresenter;

static LogseqCpuPresenter *logseq_cpu_presenters;

static LogseqCpuPresenter *logseq_cpu_presenter_find(int window_id) {
  for (LogseqCpuPresenter *presenter = logseq_cpu_presenters; presenter;
       presenter = presenter->next) {
    if (presenter->window_id == window_id) return presenter;
  }
  return NULL;
}

static value logseq_cpu_sdl_error(const char *operation) {
  CAMLparam0();
  CAMLlocal1(message_v);
  char message[1024];
  snprintf(message, sizeof(message), "%s: %s", operation, SDL_GetError());
  message_v = caml_copy_string(message);
  CAMLreturn(caml_alloc_some(message_v));
}

static void logseq_cpu_presenter_remove(LogseqCpuPresenter *target) {
  LogseqCpuPresenter **link = &logseq_cpu_presenters;
  while (*link) {
    if (*link == target) {
      *link = target->next;
      break;
    }
    link = &(*link)->next;
  }
  if (target->texture) SDL_DestroyTexture(target->texture);
  if (target->renderer) SDL_DestroyRenderer(target->renderer);
  free(target);
}

CAMLprim value logseq_native_cpu_presenter_create(value window_id_v, value w_v, value h_v) {
  CAMLparam3(window_id_v, w_v, h_v);
  int window_id = Int_val(window_id_v);
  int width = Int_val(w_v);
  int height = Int_val(h_v);
  if (width <= 0 || height <= 0) caml_invalid_argument("CPU presenter dimensions must be positive");
  SDL_Window *window = SDL_GetWindowFromID(window_id);
  if (!window) CAMLreturn(logseq_cpu_sdl_error("find window"));

  LogseqCpuPresenter *old = logseq_cpu_presenter_find(window_id);
  if (old) logseq_cpu_presenter_remove(old);

  SDL_Renderer *renderer = SDL_CreateRenderer(window, "software");
  if (!renderer) CAMLreturn(logseq_cpu_sdl_error("create renderer"));
  SDL_Texture *texture = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_ARGB8888,
    SDL_TEXTUREACCESS_STREAMING, width, height);
  if (!texture) {
    SDL_DestroyRenderer(renderer);
    CAMLreturn(logseq_cpu_sdl_error("create texture"));
  }

  LogseqCpuPresenter *presenter = calloc(1, sizeof(LogseqCpuPresenter));
  if (!presenter) {
    SDL_DestroyTexture(texture);
    SDL_DestroyRenderer(renderer);
    caml_raise_out_of_memory();
  }
  presenter->window_id = window_id;
  presenter->renderer = renderer;
  presenter->texture = texture;
  presenter->width = width;
  presenter->height = height;
  presenter->next = logseq_cpu_presenters;
  logseq_cpu_presenters = presenter;
  CAMLreturn(Val_none);
}

CAMLprim value logseq_native_cpu_presenter_resize(value window_id_v, value w_v, value h_v) {
  CAMLparam3(window_id_v, w_v, h_v);
  int width = Int_val(w_v);
  int height = Int_val(h_v);
  if (width <= 0 || height <= 0) caml_invalid_argument("CPU presenter dimensions must be positive");
  LogseqCpuPresenter *presenter = logseq_cpu_presenter_find(Int_val(window_id_v));
  if (!presenter) caml_invalid_argument("CPU presenter resize requires a live presenter");
  if (presenter->width == width && presenter->height == height) CAMLreturn(Val_none);

  SDL_Texture *texture = SDL_CreateTexture(presenter->renderer, SDL_PIXELFORMAT_ARGB8888,
    SDL_TEXTUREACCESS_STREAMING, width, height);
  if (!texture) CAMLreturn(logseq_cpu_sdl_error("resize texture"));
  SDL_DestroyTexture(presenter->texture);
  presenter->texture = texture;
  presenter->width = width;
  presenter->height = height;
  CAMLreturn(Val_none);
}

CAMLprim value logseq_native_cpu_presenter_update(value window_id_v, value rect_v,
                                                  value pixels_v, value stride_v) {
  CAMLparam4(window_id_v, rect_v, pixels_v, stride_v);
  CAMLlocal1(message_v);
  LogseqCpuPresenter *presenter = logseq_cpu_presenter_find(Int_val(window_id_v));
  if (!presenter) caml_invalid_argument("CPU presenter update requires a live presenter");

  int x0 = Int_val(Field(rect_v, 0));
  int y0 = Int_val(Field(rect_v, 1));
  int x1 = Int_val(Field(rect_v, 2));
  int y1 = Int_val(Field(rect_v, 3));
  if (x0 < 0) x0 = 0;
  if (y0 < 0) y0 = 0;
  if (x1 > presenter->width) x1 = presenter->width;
  if (y1 > presenter->height) y1 = presenter->height;
  if (x1 <= x0 || y1 <= y0) CAMLreturn(Val_none);

  int width = x1 - x0;
  int height = y1 - y0;
  int stride = Int_val(stride_v);
  int pitch = stride * 4;
  int64_t offset = ((int64_t)y0 * stride + x0) * 4;
  int64_t needed = offset + (int64_t)(height - 1) * pitch + (int64_t)width * 4;
  if (stride < presenter->width || needed > (int64_t)caml_string_length(pixels_v)) {
    message_v = caml_copy_string("pixel buffer is smaller than the texture update");
    CAMLreturn(caml_alloc_some(message_v));
  }

  SDL_Rect rect = {x0, y0, width, height};
  const uint8_t *pixels = (const uint8_t *)Bytes_val(pixels_v) + offset;
  if (!SDL_UpdateTexture(presenter->texture, &rect, pixels, pitch))
    CAMLreturn(logseq_cpu_sdl_error("update texture"));
  CAMLreturn(Val_none);
}

CAMLprim value logseq_native_cpu_presenter_present(value window_id_v, value caption_v) {
  CAMLparam2(window_id_v, caption_v);
  LogseqCpuPresenter *presenter = logseq_cpu_presenter_find(Int_val(window_id_v));
  if (!presenter) caml_invalid_argument("CPU presenter present requires a live presenter");
  if (!SDL_RenderTexture(presenter->renderer, presenter->texture, NULL, NULL))
    caml_failwith(SDL_GetError());
#if defined(_WIN32)
  int width = Int_val(Field(caption_v, 0)), height = Int_val(Field(caption_v, 1));
  if (width && !reveal_caption(presenter->renderer, width, height, Bool_val(Field(caption_v, 2))))
    caml_failwith(SDL_GetError());
#endif
  if (!SDL_RenderPresent(presenter->renderer)) caml_failwith(SDL_GetError());
  CAMLreturn(Val_unit);
}

#if defined(__APPLE__)

/* HTTP media uses AVPlayer's asynchronous, range-capable transport. The
   bundle's media-only ATS key applies here while WebKit keeps its policy. */
typedef struct {
  id player;
  void *video;
} LogseqHttpMediaPlayer;

static LogseqHttpMediaPlayer *logseq_http_media_players;
static size_t logseq_http_media_capacity;

static id logseq_av_object(id receiver, const char *selector) {
  return ((id (*)(id, SEL))objc_msgSend)(receiver, sel_registerName(selector));
}

static void logseq_av_action(id receiver, const char *selector) {
  ((void (*)(id, SEL))objc_msgSend)(receiver, sel_registerName(selector));
}

static long logseq_av_integer(id receiver, const char *selector) {
  return ((long (*)(id, SEL))objc_msgSend)(receiver, sel_registerName(selector));
}

static double logseq_av_seconds(id receiver, const char *selector) {
  CMTime time;
#if defined(__x86_64__)
  ((void (*)(CMTime *, id, SEL))objc_msgSend_stret)(&time, receiver,
    sel_registerName(selector));
#else
  time = ((CMTime (*)(id, SEL))objc_msgSend)(receiver, sel_registerName(selector));
#endif
  return CMTIME_IS_NUMERIC(time) && time.timescale > 0
    ? (double)time.value / time.timescale : 0;
}

static void logseq_av_seek(id player, double seconds) {
  /* Keep this C stub linkable in host tests that do not link CoreMedia. */
  CMTime zero = { .timescale = 1000, .flags = kCMTimeFlags_Valid };
  CMTime time = zero;
  time.value = llround(fmin(seconds * time.timescale, INT_MAX));
  ((void (*)(id, SEL, CMTime, CMTime, CMTime))objc_msgSend)(player,
    sel_registerName("seekToTime:toleranceBefore:toleranceAfter:"), time, zero, zero);
}

static LogseqHttpMediaPlayer *logseq_av_media(value handle_v) {
  size_t handle = Long_val(handle_v);
  if (handle >= logseq_http_media_capacity || !logseq_http_media_players[handle].player)
    caml_invalid_argument("Invalid HTTP media player");
  return &logseq_http_media_players[handle];
}

static id logseq_av_player(value handle_v) {
  return logseq_av_media(handle_v)->player;
}

static void logseq_av_media_seek(LogseqHttpMediaPlayer *media, double seconds) {
  if (media->video) logseq_http_video_seek(media->video, seconds);
  else logseq_av_seek(media->player, seconds);
}

CAMLprim value logseq_native_media_open(value source_v, value video_v) {
  CAMLparam2(source_v, video_v);
  size_t handle = 0;
  while (handle < logseq_http_media_capacity && logseq_http_media_players[handle].player) handle++;
  if (handle == logseq_http_media_capacity) {
    size_t capacity = handle ? 2 * handle : 8;
    LogseqHttpMediaPlayer *players = realloc(logseq_http_media_players, capacity * sizeof(*players));
    if (!players) caml_raise_out_of_memory();
    memset(players + handle, 0, (capacity - handle) * sizeof(*players));
    logseq_http_media_players = players;
    logseq_http_media_capacity = capacity;
  }

  CFURLRef url = CFURLCreateWithBytes(NULL, (const UInt8 *)String_val(source_v),
    caml_string_length(source_v), kCFStringEncodingUTF8, NULL);
  if (!url) caml_invalid_argument("Invalid media URL");
  CFStringRef scheme = CFURLCopyScheme(url);
  CFStringRef host = CFURLCopyHostName(url);
  bool valid = scheme && host && CFStringGetLength(host) > 0
    && CFStringCompare(scheme, CFSTR("http"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
  if (!valid && !Bool_val(video_v) && scheme &&
      CFStringCompare(scheme, CFSTR("file"), kCFCompareCaseInsensitive) == kCFCompareEqualTo)
    valid = !host || CFStringGetLength(host) == 0 ||
      CFStringCompare(host, CFSTR("localhost"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
  if (host) CFRelease(host);
  if (scheme) CFRelease(scheme);
  if (!valid) {
    CFRelease(url);
    caml_invalid_argument("Invalid media URL");
  }
  LogseqHttpMediaPlayer media = {0};
  if (Bool_val(video_v)) {
    media.video = logseq_http_video_open(url);
    if (media.video) media.player = logseq_http_video_player(media.video);
  } else {
    id player_class = (id)objc_getClass("AVPlayer");
    media.player = ((id (*)(id, SEL, id))objc_msgSend)(logseq_av_object(player_class, "alloc"),
      sel_registerName("initWithURL:"), (id)url);
  }
  CFRelease(url);
  if (!media.player) caml_failwith("Cannot create AVPlayer");
  logseq_http_media_players[handle] = media;
  CAMLreturn(Val_long(handle));
}

CAMLprim value logseq_native_media_close(value handle_v) {
  CAMLparam1(handle_v);
  LogseqHttpMediaPlayer *media = logseq_av_media(handle_v);
  if (media->video) logseq_http_video_close(media->video);
  else {
    logseq_av_action(media->player, "pause");
    ((void (*)(id, SEL, id))objc_msgSend)(media->player,
      sel_registerName("replaceCurrentItemWithPlayerItem:"), nil);
    logseq_av_action(media->player, "release");
  }
  *media = (LogseqHttpMediaPlayer){0};
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_set_playing(value handle_v, value playing_v) {
  CAMLparam2(handle_v, playing_v);
  LogseqHttpMediaPlayer *media = logseq_av_media(handle_v);
  id player = media->player;
  if (Bool_val(playing_v)) {
    double duration = logseq_av_seconds(logseq_av_object(player, "currentItem"), "duration");
    if (duration > 0 && logseq_av_seconds(player, "currentTime") >= duration)
      logseq_av_media_seek(media, 0);
    logseq_av_action(player, "play");
  } else {
    logseq_av_action(player, "pause");
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_playing(value handle_v) {
  CAMLparam1(handle_v);
  /* AVPlayerTimeControlStatusPaused is 0. Waiting to buffer is also
     cancellable through the Pause button. */
  CAMLreturn(Val_bool(logseq_av_integer(logseq_av_player(handle_v), "timeControlStatus") != 0));
}

static long logseq_av_milliseconds(id receiver, const char *selector) {
  double seconds = logseq_av_seconds(receiver, selector);
  if (!isfinite(seconds) || seconds <= 0) return 0;
  return (long)fmin(seconds * 1000, INT_MAX);
}

CAMLprim value logseq_native_media_position(value handle_v) {
  CAMLparam1(handle_v);
  CAMLlocal1(result_v);
  id player = logseq_av_player(handle_v);
  long position = logseq_av_milliseconds(player, "currentTime");
  long duration = logseq_av_milliseconds(logseq_av_object(player, "currentItem"), "duration");
  result_v = caml_alloc_tuple(2);
  Store_field(result_v, 0, Val_long(position));
  Store_field(result_v, 1, Val_long(duration));
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_media_seek_ratio(value handle_v, value ratio_v) {
  CAMLparam2(handle_v, ratio_v);
  LogseqHttpMediaPlayer *media = logseq_av_media(handle_v);
  id player = media->player;
  double duration = logseq_av_seconds(logseq_av_object(player, "currentItem"), "duration");
  if (duration > 0)
    logseq_av_media_seek(media, duration * fmax(0, fmin(1, Double_val(ratio_v))));
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_error(value handle_v) {
  CAMLparam1(handle_v);
  LogseqHttpMediaPlayer *media = logseq_av_media(handle_v);
  if (media->video) {
    const char *message = logseq_http_video_error(media->video);
    if (message) CAMLreturn(caml_copy_string(message));
  }
  id player = media->player;
  id failed = logseq_av_object(player, "currentItem");
  /* AVPlayerItemStatusFailed and AVPlayerStatusFailed both have value 2. */
  if (logseq_av_integer(failed, "status") != 2) failed = player;
  if (logseq_av_integer(failed, "status") != 2) CAMLreturn(caml_copy_string(""));
  long code = logseq_av_integer(logseq_av_object(failed, "error"), "code");
  char message[80];
  snprintf(message, sizeof(message), "AVPlayer failed (%ld)", code);
  CAMLreturn(caml_copy_string(message));
}

CAMLprim value logseq_native_media_frame(value handle_v, value seen_generation_v) {
  CAMLparam2(handle_v, seen_generation_v);
  CAMLlocal2(result_v, pixels_v);
  void *video = logseq_av_media(handle_v)->video;
  if (!video) caml_invalid_argument("HTTP audio has no video frames");
  LogseqHttpVideoFrame frame = logseq_http_video_frame(video, Long_val(seen_generation_v));
  size_t size = frame.pixels ? (size_t)frame.width * frame.height * 4 : 0;
  pixels_v = caml_alloc_initialized_string(size, size ? frame.pixels : "");
  result_v = caml_alloc_tuple(4);
  Store_field(result_v, 0, Val_int(frame.width));
  Store_field(result_v, 1, Val_int(frame.height));
  Store_field(result_v, 2, Val_long(frame.generation));
  Store_field(result_v, 3, pixels_v);
  CAMLreturn(result_v);
}

#elif !defined(__linux__) && !defined(_WIN32)

CAMLprim value logseq_native_media_open(value source_v, value video_v) {
  caml_failwith("Native media playback is unsupported on this platform");
}

CAMLprim value logseq_native_media_close(value handle_v) { CAMLparam1(handle_v); CAMLreturn(Val_unit); }
CAMLprim value logseq_native_media_set_playing(value handle_v, value playing_v) { CAMLparam2(handle_v, playing_v); CAMLreturn(Val_unit); }
CAMLprim value logseq_native_media_playing(value handle_v) { CAMLparam1(handle_v); CAMLreturn(Val_bool(0)); }
CAMLprim value logseq_native_media_position(value handle_v) { CAMLparam1(handle_v); CAMLlocal1(result_v); result_v = caml_alloc_tuple(2); Store_field(result_v, 0, Val_int(-1)); Store_field(result_v, 1, Val_int(-1)); CAMLreturn(result_v); }
CAMLprim value logseq_native_media_seek_ratio(value handle_v, value ratio_v) { CAMLparam2(handle_v, ratio_v); CAMLreturn(Val_unit); }
CAMLprim value logseq_native_media_frame(value handle_v, value seen_generation_v) { caml_failwith("Native media playback is unsupported on this platform"); }
CAMLprim value logseq_native_media_error(value handle_v) { CAMLparam1(handle_v); CAMLreturn(caml_alloc_initialized_string(0, "")); }

#endif

CAMLprim value logseq_native_http_media_resume(value handle_v) {
  CAMLparam1(handle_v);
#if defined(__APPLE__)
  logseq_av_action(logseq_av_player(handle_v), "play");
#endif
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_missing_audio_output(value unit_v) {
  CAMLparam1(unit_v);
#if defined(__APPLE__)
  const AudioObjectPropertyAddress address = {
    kAudioHardwarePropertyDefaultOutputDevice,
    kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain
  };
  AudioDeviceID device = kAudioObjectUnknown;
  UInt32 size = sizeof(device);
  OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
    &address, 0, NULL, &size, &device);
  CAMLreturn(Val_bool(status == noErr && device == kAudioObjectUnknown));
#else
  CAMLreturn(Val_false);
#endif
}

#if !defined(_WIN32)
CAMLprim value logseq_native_media_set_muted(value handle_v, value muted_v) {
  CAMLparam2(handle_v, muted_v);
#if defined(__APPLE__)
  id player = logseq_av_player(handle_v);
  ((void (*)(id, SEL, BOOL))objc_msgSend)(player, sel_registerName("setMuted:"),
    Bool_val(muted_v) ? YES : NO);
  CAMLreturn(Val_true);
#elif defined(__linux__)
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  logseq_gst.g_object_set(player->pipeline, "mute", Bool_val(muted_v), NULL);
  CAMLreturn(Val_true);
#else
  caml_failwith("Native media mute is unsupported on this platform");
#endif
}

CAMLprim value logseq_native_media_set_volume(value handle_v, value volume_v) {
  CAMLparam2(handle_v, volume_v);
#if defined(__linux__)
  LogseqMediaPlayer *player = logseq_media_player(handle_v);
  logseq_gst.g_object_set(player->pipeline, "volume", Double_val(volume_v), NULL);
  CAMLreturn(Val_true);
#else
  CAMLreturn(Val_false);
#endif
}

CAMLprim value logseq_native_media_rate(value handle_v, value rate_v) {
  (void)handle_v;
  (void)rate_v;
  caml_failwith("Native media playback rate is unavailable through this backend");
}
#endif

CAMLprim value logseq_native_media_pending(value handle_v) {
#if defined(__APPLE__)
  id player = logseq_av_player(handle_v);
  id item = logseq_av_object(player, "currentItem");
  /* AVPlayerItemStatusUnknown is 0. A player failure also ends loading. */
  return Val_bool(logseq_av_integer(item, "status") == 0 &&
    logseq_av_integer(player, "status") != 2);
#else
  (void)handle_v;
  return Val_false;
#endif
}

CAMLprim value logseq_native_http_video_pending(value handle_v) {
#if defined(__APPLE__)
  void *video = logseq_av_media(handle_v)->video;
  return Val_bool(video && logseq_http_video_pending(video));
#else
  (void)handle_v;
  return Val_false;
#endif
}

/* Binary clipboard payloads are retained by SDL until another owner replaces
   them. Each write gets an independent allocation so replacement cleanup can
   never release memory still being served to a paste request. */
typedef struct {
  unsigned char *data;
  size_t size;
} logseq_clipboard_png;

static const void *SDLCALL logseq_clipboard_png_data(void *userdata,
    const char *mime_type, size_t *size) {
  logseq_clipboard_png *payload = userdata;
  if (!payload || !mime_type || strcmp(mime_type, "image/png") != 0) {
    *size = 0;
    return NULL;
  }
  *size = payload->size;
  return payload->data;
}

static void SDLCALL logseq_clipboard_png_cleanup(void *userdata) {
  logseq_clipboard_png *payload = userdata;
  if (!payload) return;
  free(payload->data);
  free(payload);
}

CAMLprim value logseq_native_open_confirmed_clipboard_file(value path_v) {
  CAMLparam1(path_v);
#ifdef __linux__
  CAMLlocal1(result);
  /* Pin the inode without opening devices or following a final symlink.
     Require the item's kernel path to match the path the dialog displayed. */
  int path_fd = open(String_val(path_v), O_PATH | O_NOFOLLOW | O_CLOEXEC);
  if (path_fd < 0) CAMLreturn(Val_none);
  char link[64];
  char path[PATH_MAX];
  struct stat st;
  snprintf(link, sizeof(link), "/proc/self/fd/%d", path_fd);
  ssize_t size = readlink(link, path, sizeof(path));
  int fd = -1;
  if (size >= 0 && (size_t)size < sizeof(path) &&
      (size_t)size == caml_string_length(path_v) &&
      memcmp(path, String_val(path_v), (size_t)size) == 0 &&
      fstat(path_fd, &st) == 0 && S_ISREG(st.st_mode))
    fd = open(link, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
  close(path_fd);
  if (fd < 0) CAMLreturn(Val_none);
  result = caml_alloc_some(Val_int(fd));
  CAMLreturn(result);
#endif
  CAMLreturn(Val_none);
}

CAMLprim value logseq_native_wayland_video(value unit) {
  (void)unit;
  const char *driver = SDL_GetCurrentVideoDriver();
  return Val_bool(driver && strcmp(driver, "wayland") == 0);
}

#ifdef __linux__
CAMLprim value logseq_native_clipboard_read_text_sdl(value unit) {
  CAMLparam1(unit);
  CAMLlocal1(text_v);
  if (!SDL_HasClipboardText()) CAMLreturn(Val_none);
  char *text = SDL_GetClipboardText();
  if (!text) CAMLreturn(Val_none);
  text_v = caml_copy_string(text);
  SDL_free(text);
  CAMLreturn(caml_alloc_some(text_v));
}

CAMLprim value logseq_native_clipboard_write_text_sdl(value text_v) {
  return Val_bool(SDL_SetClipboardText(String_val(text_v)));
}

static const char *const logseq_block_clipboard_mimes[] = {
  "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "text/html",
  "application/logseq"
};
static const size_t logseq_block_clipboard_mime_items[] = {0, 0, 0, 1, 2};

typedef struct {
  bool *cancelled;
  size_t offsets[4];
  char data[];
} logseq_block_clipboard;

static const void *SDLCALL logseq_block_clipboard_data(void *userdata,
    const char *mime, size_t *size) {
  const logseq_block_clipboard *payload = userdata;
  for (size_t i = 0; i < SDL_arraysize(logseq_block_clipboard_mimes); ++i) {
    if (strcmp(mime, logseq_block_clipboard_mimes[i]) == 0) {
      size_t item = logseq_block_clipboard_mime_items[i];
      *size = payload->offsets[item + 1] - payload->offsets[item];
      return payload->data + payload->offsets[item];
    }
  }
  *size = 0;
  return NULL;
}

static void SDLCALL logseq_block_clipboard_cleanup(void *userdata) {
  logseq_block_clipboard *payload = userdata;
  if (payload->cancelled) *payload->cancelled = true;
  free(payload);
}
#endif

CAMLprim value logseq_native_clipboard_write_blocks_sdl(value text_v,
    value html_v, value logseq_v, value require_rich_v, value include_logseq_v) {
#ifdef __linux__
  CAMLparam5(text_v, html_v, logseq_v, require_rich_v, include_logseq_v);
  bool require_rich = Bool_val(require_rich_v);
  bool include_logseq = Bool_val(include_logseq_v);
  SDL_Window *window = require_rich ? SDL_GetKeyboardFocus() : NULL;
  if (require_rich && !window) CAMLreturn(Val_false);
  const value items[] = {text_v, html_v, logseq_v};
  size_t offsets[4] = {0};
  for (size_t i = 0; i < SDL_arraysize(items); ++i) {
    size_t size = caml_string_length(items[i]);
    if (size >= INT_MAX || size > SIZE_MAX - sizeof(logseq_block_clipboard) - offsets[i])
      CAMLreturn(Val_false);
    offsets[i + 1] = offsets[i] + size;
  }
  logseq_block_clipboard *payload = malloc(sizeof(*payload) + offsets[3]);
  if (!payload) caml_raise_out_of_memory();
  bool cancelled = false;
  payload->cancelled = require_rich ? &cancelled : NULL;
  memcpy(payload->offsets, offsets, sizeof(offsets));
  for (size_t i = 0; i < SDL_arraysize(items); ++i)
    memcpy(payload->data + offsets[i], String_val(items[i]),
           offsets[i + 1] - offsets[i]);
  size_t mime_count = include_logseq
    ? SDL_arraysize(logseq_block_clipboard_mimes) : 4;
  bool offered = SDL_SetClipboardData(logseq_block_clipboard_data,
    logseq_block_clipboard_cleanup, payload, logseq_block_clipboard_mimes,
    mime_count);
  /* Wayland window sync round-trips the SDL connection. Let the initial
     offer, SDL's source check, and any resulting cancellation arrive before
     acknowledging a rich write that may be followed by deleting cut blocks. */
  if (offered && require_rich)
    offered = SDL_SyncWindow(window) && SDL_SyncWindow(window) && SDL_SyncWindow(window);
  if (require_rich && !cancelled) payload->cancelled = NULL;
  CAMLreturn(Val_bool(offered && !cancelled));
#else
  (void)text_v;
  (void)html_v;
  (void)logseq_v;
  (void)require_rich_v;
  (void)include_logseq_v;
  return Val_false;
#endif
}

CAMLprim value logseq_native_clipboard_read_sdl(value mime_v) {
  CAMLparam1(mime_v);
  CAMLlocal2(payload_v, some_v);
  const char *mime = String_val(mime_v);
  if (!SDL_HasClipboardData(mime)) CAMLreturn(Val_none);
  size_t size = 0;
  void *payload = SDL_GetClipboardData(mime, &size);
  if (!payload || size == 0) {
    SDL_free(payload);
    CAMLreturn(Val_none);
  }
  payload_v = caml_alloc_initialized_string(size, payload);
  SDL_free(payload);
  some_v = caml_alloc_some(payload_v);
  CAMLreturn(some_v);
}

CAMLprim value logseq_native_clipboard_write_png(value bytes_v) {
  CAMLparam1(bytes_v);
  size_t size = caml_string_length(bytes_v);
  logseq_clipboard_png *payload = calloc(1, sizeof(*payload));
  if (!payload) caml_raise_out_of_memory();
  payload->data = malloc(size ? size : 1);
  if (!payload->data) {
    free(payload);
    caml_raise_out_of_memory();
  }
  memcpy(payload->data, Bytes_val(bytes_v), size);
  payload->size = size;
  const char *mime_types[] = {"image/png"};
  bool ok = SDL_SetClipboardData(logseq_clipboard_png_data,
    logseq_clipboard_png_cleanup, payload, mime_types, 1);
  /* SDL takes ownership before it negotiates with the platform backend:
     even a false result can already have queued the cleanup callback, so
     releasing payload here would double-free it. */
  CAMLreturn(Val_bool(ok));
}

#if defined(_WIN32)
static WICBitmapTransformOptions logseq_wic_orientation(int orientation) {
  switch (orientation) {
    case 2: return WICBitmapTransformFlipHorizontal;
    case 3: return WICBitmapTransformRotate180;
    case 4: return WICBitmapTransformFlipVertical;
    case 5: return WICBitmapTransformRotate270 | WICBitmapTransformFlipHorizontal;
    case 6: return WICBitmapTransformRotate90;
    case 7: return WICBitmapTransformRotate90 | WICBitmapTransformFlipHorizontal;
    case 8: return WICBitmapTransformRotate270;
    default: return WICBitmapTransformRotate0;
  }
}

static WICBitmapTransformOptions logseq_jpeg_orientation(IWICBitmapFrameDecode *frame) {
  IWICMetadataQueryReader *reader = NULL;
  if (FAILED(IWICBitmapFrameDecode_GetMetadataQueryReader(frame, &reader)))
    return WICBitmapTransformRotate0;
  PROPVARIANT value = {0};
  HRESULT status = IWICMetadataQueryReader_GetMetadataByName(
      reader, L"/app1/ifd/{ushort=274}", &value);
  UINT orientation = SUCCEEDED(status) && value.vt == VT_UI2 ? value.uiVal : 1;
  PropVariantClear(&value);
  IWICMetadataQueryReader_Release(reader);
  return logseq_wic_orientation(orientation);
}

static HRESULT logseq_decode_wic(BYTE *encoded, DWORD length, BYTE **pixels,
                                 UINT *width, UINT *height, UINT *size) {
  HRESULT init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (FAILED(init) && init != RPC_E_CHANGED_MODE) return init;
  IWICImagingFactory *factory = NULL;
  IWICStream *stream = NULL;
  IWICBitmapDecoder *decoder = NULL;
  IWICBitmapFrameDecode *frame = NULL;
  IWICBitmapScaler *scaler = NULL;
  IWICBitmapFlipRotator *rotator = NULL;
  IWICFormatConverter *converter = NULL;
  HRESULT status = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                                   &IID_IWICImagingFactory, (void **)&factory);
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateStream(factory, &stream);
  if (SUCCEEDED(status)) status = IWICStream_InitializeFromMemory(stream, encoded, length);
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateDecoderFromStream(
      factory, (IStream *)stream, NULL, WICDecodeMetadataCacheOnDemand, &decoder);
  if (SUCCEEDED(status)) status = IWICBitmapDecoder_GetFrame(decoder, 0, &frame);
  if (SUCCEEDED(status)) status = IWICBitmapFrameDecode_GetSize(frame, width, height);
  if (SUCCEEDED(status) && (!*width || !*height)) status = WINCODEC_ERR_BADIMAGE;
  IWICBitmapSource *source = (IWICBitmapSource *)frame;
  if (SUCCEEDED(status) && (*width > 16384 || *height > 16384)) {
    UINT max_side = *width > *height ? *width : *height;
    *width = (UINT)(((uint64_t)*width * 16384) / max_side);
    *height = (UINT)(((uint64_t)*height * 16384) / max_side);
    if (!*width) *width = 1;
    if (!*height) *height = 1;
    status = IWICImagingFactory_CreateBitmapScaler(factory, &scaler);
    if (SUCCEEDED(status)) status = IWICBitmapScaler_Initialize(
        scaler, source, *width, *height, WICBitmapInterpolationModeFant);
    source = (IWICBitmapSource *)scaler;
  }
  if (SUCCEEDED(status)) {
    WICBitmapTransformOptions orientation = logseq_jpeg_orientation(frame);
    if (orientation != WICBitmapTransformRotate0) {
      status = IWICImagingFactory_CreateBitmapFlipRotator(factory, &rotator);
      if (SUCCEEDED(status)) status = IWICBitmapFlipRotator_Initialize(
          rotator, source, orientation);
      if (SUCCEEDED(status)) status = IWICBitmapFlipRotator_GetSize(rotator, width, height);
      source = (IWICBitmapSource *)rotator;
    }
  }
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateFormatConverter(factory, &converter);
  if (SUCCEEDED(status)) status = IWICFormatConverter_Initialize(
      converter, source, &GUID_WICPixelFormat32bppPRGBA, WICBitmapDitherTypeNone,
      NULL, 0., WICBitmapPaletteTypeCustom);
  if (SUCCEEDED(status)) {
    UINT stride = *width * 4;
    *size = stride * *height;
    *pixels = malloc(*size);
    status = *pixels
      ? IWICFormatConverter_CopyPixels(converter, NULL, stride, *size, *pixels)
      : E_OUTOFMEMORY;
  }
  if (converter) IWICFormatConverter_Release(converter);
  if (rotator) IWICBitmapFlipRotator_Release(rotator);
  if (scaler) IWICBitmapScaler_Release(scaler);
  if (frame) IWICBitmapFrameDecode_Release(frame);
  if (decoder) IWICBitmapDecoder_Release(decoder);
  if (stream) IWICStream_Release(stream);
  if (factory) IWICImagingFactory_Release(factory);
  if (SUCCEEDED(init)) CoUninitialize();
  return status;
}

enum logseq_publish_format { LOGSEQ_PUBLISH_PNG, LOGSEQ_PUBLISH_JPEG, LOGSEQ_PUBLISH_WEBP };
enum logseq_publish_status { LOGSEQ_PUBLISH_FAILED, LOGSEQ_PUBLISH_ENCODED };

struct logseq_png_frame {
  uint8_t *png;
  size_t size;
  UINT width, height, x, y;
};

static void logseq_png_write_u32(uint8_t *at, uint32_t n) {
  at[0] = n >> 24; at[1] = n >> 16; at[2] = n >> 8; at[3] = n;
}

static uint32_t logseq_png_crc(const uint8_t *data, size_t size) {
  uint32_t crc = UINT32_MAX;
  while (size--) {
    crc ^= *data++;
    for (int bit = 0; bit < 8; ++bit)
      crc = (crc >> 1) ^ ((0u - (crc & 1u)) & 0xedb88320u);
  }
  return ~crc;
}

/* WIC reads the PNG default image. For a separate poster, feed WIC a PNG
   containing the first animation frame's compressed data and shared metadata. */
static HRESULT logseq_publish_png_frame(const uint8_t *data, size_t length,
    int *orientation, struct logseq_png_frame *frame) {
  if (length < 33 || logseq_exif_u32(data + 8, 0) != 13 ||
      memcmp(data + 12, "IHDR", 4) != 0) return WINCODEC_ERR_BADIMAGE;
  size_t poster = 0, first_frame = 0;
  bool animation = false, have_frame = false;
  for (size_t offset = 33; length - offset >= 12;) {
    size_t chunk_length = logseq_exif_u32(data + offset, 0);
    if (chunk_length > length - offset - 12) return WINCODEC_ERR_BADIMAGE;
    const uint8_t *type = data + offset + 4;
    const uint8_t *payload = type + 4;
    if (memcmp(type, "acTL", 4) == 0 && chunk_length == 8)
      animation = logseq_exif_u32(payload, 0) > 0;
    if (memcmp(type, "IDAT", 4) == 0 && !poster) poster = offset;
    if (animation && memcmp(type, "fcTL", 4) == 0 && !have_frame) {
      if (chunk_length != 26) return WINCODEC_ERR_BADIMAGE;
      have_frame = true;
      if (poster) first_frame = offset;
    }
    if (memcmp(type, "eXIf", 4) == 0)
      *orientation = logseq_tiff_exif_orientation(payload, chunk_length);
    if (memcmp(type, "IEND", 4) == 0) break;
    offset += chunk_length + 12;
  }
  if (!first_frame) return S_OK;

  frame->width = logseq_exif_u32(data + 16, 0);
  frame->height = logseq_exif_u32(data + 20, 0);
  const uint8_t *control = data + first_frame + 8;
  UINT width = logseq_exif_u32(control + 4, 0);
  UINT height = logseq_exif_u32(control + 8, 0);
  frame->x = logseq_exif_u32(control + 12, 0);
  frame->y = logseq_exif_u32(control + 16, 0);
  if (!width || !height || width > frame->width || height > frame->height ||
      frame->x > frame->width - width || frame->y > frame->height - height)
    return WINCODEC_ERR_BADIMAGE;
  frame->png = malloc(length);
  if (!frame->png) return E_OUTOFMEMORY;
  memcpy(frame->png, data, 33);
  logseq_png_write_u32(frame->png + 16, width);
  logseq_png_write_u32(frame->png + 20, height);
  logseq_png_write_u32(frame->png + 29, logseq_png_crc(frame->png + 12, 17));
  frame->size = 33;
  for (size_t offset = 33; offset < poster;) {
    size_t chunk_size = (size_t)logseq_exif_u32(data + offset, 0) + 12;
    if (memcmp(data + offset + 4, "acTL", 4) != 0) {
      memcpy(frame->png + frame->size, data + offset, chunk_size);
      frame->size += chunk_size;
    }
    offset += chunk_size;
  }
  bool have_pixels = false;
  for (size_t offset = first_frame + 38; length - offset >= 12;) {
    size_t chunk_length = logseq_exif_u32(data + offset, 0);
    if (chunk_length > length - offset - 12) return WINCODEC_ERR_BADIMAGE;
    const uint8_t *type = data + offset + 4;
    if (memcmp(type, "fcTL", 4) == 0 || memcmp(type, "IEND", 4) == 0) break;
    if (memcmp(type, "fdAT", 4) == 0) {
      if (chunk_length < 4) return WINCODEC_ERR_BADIMAGE;
      size_t size = chunk_length - 4;
      uint8_t *chunk = frame->png + frame->size;
      logseq_png_write_u32(chunk, size);
      memcpy(chunk + 4, "IDAT", 4);
      memcpy(chunk + 8, type + 8, size);
      logseq_png_write_u32(chunk + 8 + size, logseq_png_crc(chunk + 4, size + 4));
      frame->size += size + 12;
      have_pixels = true;
    }
    offset += chunk_length + 12;
  }
  if (!have_pixels || length - frame->size < 12) return WINCODEC_ERR_BADIMAGE;
  memcpy(frame->png + frame->size, "\0\0\0\0IEND\xae\x42\x60\x82", 12);
  frame->size += 12;
  return S_OK;
}

static HRESULT logseq_wic_convert(IWICImagingFactory *factory, IWICBitmapSource *source,
    const WICPixelFormatGUID *format, IWICFormatConverter **converter) {
  HRESULT status = IWICImagingFactory_CreateFormatConverter(factory, converter);
  if (SUCCEEDED(status)) status = IWICFormatConverter_Initialize(
      *converter, source, format, WICBitmapDitherTypeNone, NULL, 0., WICBitmapPaletteTypeCustom);
  return status;
}

static HRESULT logseq_publish_srgb(IWICImagingFactory *factory, IWICBitmapSource *source,
    IWICColorContext *profile, IWICColorTransform **transform) {
  WICColorContextType type;
  HRESULT status = IWICColorContext_GetType(profile, &type);
  if (FAILED(status) || type != WICColorContextProfile) return status;
  WICPixelFormatGUID format;
  status = IWICBitmapSource_GetPixelFormat(source, &format);
  if (FAILED(status)) return status;
  IWICFormatConverter *palette = NULL;
  if (IsEqualGUID(&format, &GUID_WICPixelFormat1bppIndexed) ||
      IsEqualGUID(&format, &GUID_WICPixelFormat2bppIndexed) ||
      IsEqualGUID(&format, &GUID_WICPixelFormat4bppIndexed) ||
      IsEqualGUID(&format, &GUID_WICPixelFormat8bppIndexed)) {
    /* WIC color transforms require expanded colors for indexed sources.
       Keep their palette alpha and leave higher-precision formats intact. */
    status = logseq_wic_convert(factory, source, &GUID_WICPixelFormat32bppBGRA, &palette);
    source = (IWICBitmapSource *)palette;
  }
  IWICColorContext *srgb = NULL;
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateColorContext(factory, &srgb);
  if (SUCCEEDED(status)) status = IWICColorContext_InitializeFromExifColorSpace(srgb, 1);
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateColorTransformer(factory, transform);
  if (SUCCEEDED(status)) status = IWICColorTransform_Initialize(*transform, source, profile,
      srgb, &GUID_WICPixelFormat32bppBGRA);
  if (srgb) IWICColorContext_Release(srgb);
  if (palette) IWICFormatConverter_Release(palette);
  return status;
}

static HRESULT logseq_publish_apng_canvas(IWICImagingFactory *factory, IWICBitmapSource *source,
    const struct logseq_png_frame *frame, UINT width, UINT height, IWICBitmap **canvas) {
  uint64_t pixels = (uint64_t)frame->width * frame->height;
  if (pixels > UINT32_MAX / 4) return WINCODEC_ERR_IMAGESIZEOUTOFRANGE;
  UINT stride = frame->width * 4;
  UINT size = (UINT)pixels * 4;
  BYTE *rgba = calloc(1, size);
  if (!rgba) return E_OUTOFMEMORY;
  IWICFormatConverter *converter = NULL;
  HRESULT status = logseq_wic_convert(factory, source, &GUID_WICPixelFormat32bppRGBA, &converter);
  if (SUCCEEDED(status)) status = IWICFormatConverter_CopyPixels(converter, NULL, stride,
      (height - 1) * stride + width * 4, rgba + frame->y * stride + frame->x * 4);
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateBitmapFromMemory(factory,
      frame->width, frame->height, &GUID_WICPixelFormat32bppRGBA, stride, size, rgba, canvas);
  if (converter) IWICFormatConverter_Release(converter);
  free(rgba);
  return status;
}

static HRESULT logseq_publish_write_wic(IWICImagingFactory *factory, IWICBitmapSource *source,
    bool jpeg, uint8_t **output, size_t *output_length) {
  IStream *stream = NULL;
  IWICBitmapEncoder *encoder = NULL;
  IWICBitmapFrameEncode *frame = NULL;
  IPropertyBag2 *options = NULL;
  IWICFormatConverter *converter = NULL;
  const GUID *container = jpeg ? &GUID_ContainerFormatJpeg : &GUID_ContainerFormatPng;
  WICPixelFormatGUID pixel_format = jpeg ? GUID_WICPixelFormat24bppBGR : GUID_WICPixelFormat32bppBGRA;
  HRESULT status = CreateStreamOnHGlobal(NULL, TRUE, &stream);
  if (SUCCEEDED(status)) status = IWICImagingFactory_CreateEncoder(factory, container, NULL, &encoder);
  if (SUCCEEDED(status)) status = IWICBitmapEncoder_Initialize(encoder, stream, WICBitmapEncoderNoCache);
  if (SUCCEEDED(status)) status = IWICBitmapEncoder_CreateNewFrame(encoder, &frame, &options);
  if (SUCCEEDED(status) && jpeg) {
    PROPBAG2 property = { .pstrName = L"ImageQuality" };
    VARIANT quality = { .vt = VT_R4, .fltVal = 0.90f };
    status = IPropertyBag2_Write(options, 1, &property, &quality);
  }
  if (SUCCEEDED(status)) status = IWICBitmapFrameEncode_Initialize(frame, options);
  if (SUCCEEDED(status)) status = IWICBitmapFrameEncode_SetPixelFormat(frame, &pixel_format);
  if (SUCCEEDED(status)) status = logseq_wic_convert(factory, source, &pixel_format, &converter);
  if (SUCCEEDED(status)) status = IWICBitmapFrameEncode_WriteSource(
      frame, (IWICBitmapSource *)converter, NULL);
  if (SUCCEEDED(status)) status = IWICBitmapFrameEncode_Commit(frame);
  if (SUCCEEDED(status)) status = IWICBitmapEncoder_Commit(encoder);
  STATSTG stats;
  if (SUCCEEDED(status)) status = IStream_Stat(stream, &stats, STATFLAG_NONAME);
  HGLOBAL memory;
  if (SUCCEEDED(status)) status = GetHGlobalFromStream(stream, &memory);
  if (SUCCEEDED(status)) {
    size_t length = (size_t)stats.cbSize.QuadPart;
    const uint8_t *data = GlobalLock(memory);
    if (!data || length == 0) status = E_FAIL;
    else {
      *output = malloc(length);
      if (*output) {
        memcpy(*output, data, length);
        *output_length = length;
      } else status = E_OUTOFMEMORY;
    }
    if (data) GlobalUnlock(memory);
  }
  if (converter) IWICFormatConverter_Release(converter);
  if (options) IPropertyBag2_Release(options);
  if (frame) IWICBitmapFrameEncode_Release(frame);
  if (encoder) IWICBitmapEncoder_Release(encoder);
  if (stream) IStream_Release(stream);
  return status;
}

static size_t logseq_publish_write_webp(IWICImagingFactory *factory, IWICBitmapSource *source,
    UINT width, UINT height, uint8_t **output) {
  IWICFormatConverter *converter = NULL;
  UINT stride = width * 4;
  UINT size = stride * height;
  uint8_t *rgba = malloc(size);
  size_t length = 0;
  if (rgba && SUCCEEDED(logseq_wic_convert(factory, source, &GUID_WICPixelFormat32bppRGBA, &converter)) &&
      SUCCEEDED(IWICFormatConverter_CopyPixels(converter, NULL, stride, size, rgba)))
    length = WebPEncodeRGBA(rgba, width, height, stride, 90.f, output);
  if (converter) IWICFormatConverter_Release(converter);
  free(rgba);
  return length;
}

static enum logseq_publish_status logseq_publish_image_windows(uint8_t *data,
    size_t length, enum logseq_publish_format format, UINT max_edge,
    uint8_t **output, size_t *output_length) {
  if (length > UINT32_MAX) return LOGSEQ_PUBLISH_FAILED;
  int png_orientation = 1;
  bool is_png = length >= 8 && memcmp(data, "\x89PNG\r\n\x1a\n", 8) == 0;
  bool is_jpeg = length >= 3 && memcmp(data, "\xff\xd8\xff", 3) == 0;
  bool is_webp = length >= 12 && memcmp(data, "RIFF", 4) == 0 && memcmp(data + 8, "WEBP", 4) == 0;
  WebPBitstreamFeatures webp;
  if ((!is_webp && !is_png && !is_jpeg) ||
      (is_webp && WebPGetFeatures(data, length, &webp) != VP8_STATUS_OK))
    return LOGSEQ_PUBLISH_FAILED;

  HRESULT init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (FAILED(init) && init != RPC_E_CHANGED_MODE) return LOGSEQ_PUBLISH_FAILED;
  IWICImagingFactory *factory = NULL;
  IWICStream *stream = NULL;
  IWICBitmapDecoder *decoder = NULL;
  IWICBitmapFrameDecode *frame = NULL;
  IWICBitmap *bitmap = NULL;
  IWICColorContext *profile = NULL;
  IWICColorTransform *srgb = NULL;
  IWICFormatConverter *premultiplied = NULL;
  IWICBitmapScaler *scaler = NULL;
  IWICBitmapFlipRotator *rotator = NULL;
  uint8_t *rgba = NULL;
  WebPAnimDecoder *animation = NULL;
  WebPDemuxer *demux = NULL;
  struct logseq_png_frame png = {0};
  IWICBitmapSource *source = NULL;
  enum logseq_publish_status result = LOGSEQ_PUBLISH_FAILED;
  WICBitmapTransformOptions orientation = WICBitmapTransformRotate0;
  HRESULT status = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                                   &IID_IWICImagingFactory, (void **)&factory);
  if (FAILED(status)) goto done;
  if (is_webp) {
    uint64_t pixels = (uint64_t)webp.width * webp.height;
    if (pixels > UINT32_MAX / 4) goto done;
    WebPData webp_data = {data, length};
    uint8_t *decoded = NULL;
    const WebPDemuxer *metadata = NULL;
    if (webp.has_animation) {
      int timestamp;
      animation = WebPAnimDecoderNew(&webp_data, NULL);
      if (!animation || !WebPAnimDecoderGetNext(animation, &decoded, &timestamp)) goto done;
      metadata = WebPAnimDecoderGetDemuxer(animation);
    } else {
      rgba = WebPDecodeRGBA(data, length, &webp.width, &webp.height);
      decoded = rgba;
      if (length >= 30 && memcmp(data + 12, "VP8X", 4) == 0 && (data[20] & ICCP_FLAG)) {
        demux = WebPDemux(&webp_data);
        metadata = demux;
      }
    }
    if (!decoded) goto done;
    UINT stride = (UINT)webp.width * 4;
    status = IWICImagingFactory_CreateBitmapFromMemory(factory, webp.width, webp.height,
        &GUID_WICPixelFormat32bppRGBA, stride, stride * (UINT)webp.height, decoded, &bitmap);
    WebPChunkIterator icc;
    if (SUCCEEDED(status) && metadata && WebPDemuxGetChunk(metadata, "ICCP", 1, &icc)) {
      status = IWICImagingFactory_CreateColorContext(factory, &profile);
      if (SUCCEEDED(status)) status = IWICColorContext_InitializeFromMemory(profile,
          icc.chunk.bytes, (UINT)icc.chunk.size);
      WebPDemuxReleaseChunkIterator(&icc);
    }
    source = (IWICBitmapSource *)bitmap;
    orientation = logseq_wic_orientation(logseq_webp_exif_orientation(data, length));
  } else {
    if (is_png) status = logseq_publish_png_frame(data, length, &png_orientation, &png);
    if (SUCCEEDED(status)) status = IWICImagingFactory_CreateStream(factory, &stream);
    if (SUCCEEDED(status)) status = IWICStream_InitializeFromMemory(stream,
        png.png ? png.png : data, (DWORD)(png.png ? png.size : length));
    if (SUCCEEDED(status)) status = IWICImagingFactory_CreateDecoderFromStream(
        factory, (IStream *)stream, NULL, WICDecodeMetadataCacheOnDemand, &decoder);
    if (SUCCEEDED(status)) status = IWICBitmapDecoder_GetFrame(decoder, 0, &frame);
    if (SUCCEEDED(status)) {
      UINT contexts = 0;
      if (SUCCEEDED(IWICBitmapFrameDecode_GetColorContexts(frame, 0, NULL, &contexts)) && contexts > 0) {
        status = IWICImagingFactory_CreateColorContext(factory, &profile);
        if (SUCCEEDED(status)) status = IWICBitmapFrameDecode_GetColorContexts(frame, 1, &profile, &contexts);
      }
      orientation = is_jpeg ? logseq_jpeg_orientation(frame) : logseq_wic_orientation(png_orientation);
    }
    source = (IWICBitmapSource *)frame;
  }
  if (SUCCEEDED(status) && profile) {
    status = logseq_publish_srgb(factory, source, profile, &srgb);
    if (srgb) source = (IWICBitmapSource *)srgb;
  }
  UINT width, height;
  if (SUCCEEDED(status)) status = IWICBitmapSource_GetSize(source, &width, &height);
  if (FAILED(status) || width == 0 || height == 0) goto done;
  if (png.png && (width != png.width || height != png.height)) {
    status = logseq_publish_apng_canvas(factory, source, &png, width, height, &bitmap);
    if (FAILED(status)) goto done;
    source = (IWICBitmapSource *)bitmap;
    width = png.width;
    height = png.height;
  }
  UINT longest = width > height ? width : height;
  if (longest > max_edge) {
    width = (UINT)(((uint64_t)width * max_edge + longest / 2) / longest);
    height = (UINT)(((uint64_t)height * max_edge + longest / 2) / longest);
    /* Filtering premultiplied colors prevents transparent pixels bleeding into edges. */
    status = logseq_wic_convert(factory, source, &GUID_WICPixelFormat32bppPBGRA, &premultiplied);
    if (SUCCEEDED(status)) status = IWICImagingFactory_CreateBitmapScaler(factory, &scaler);
    if (SUCCEEDED(status)) status = IWICBitmapScaler_Initialize(scaler, (IWICBitmapSource *)premultiplied,
        width ? width : 1, height ? height : 1, WICBitmapInterpolationModeFant);
    source = (IWICBitmapSource *)scaler;
  }
  if (SUCCEEDED(status) && orientation != WICBitmapTransformRotate0) {
    status = IWICImagingFactory_CreateBitmapFlipRotator(factory, &rotator);
    if (SUCCEEDED(status)) status = IWICBitmapFlipRotator_Initialize(rotator, source, orientation);
    source = (IWICBitmapSource *)rotator;
  }
  if (FAILED(status)) goto done;
  if (format == LOGSEQ_PUBLISH_WEBP) {
    if (SUCCEEDED(IWICBitmapSource_GetSize(source, &width, &height)))
      *output_length = logseq_publish_write_webp(factory, source, width, height, output);
  } else {
    logseq_publish_write_wic(factory, source, format == LOGSEQ_PUBLISH_JPEG, output, output_length);
  }
  if (*output_length > 0) result = LOGSEQ_PUBLISH_ENCODED;

done:
  if (rotator) IWICBitmapFlipRotator_Release(rotator);
  if (scaler) IWICBitmapScaler_Release(scaler);
  if (premultiplied) IWICFormatConverter_Release(premultiplied);
  if (srgb) IWICColorTransform_Release(srgb);
  if (profile) IWICColorContext_Release(profile);
  if (bitmap) IWICBitmap_Release(bitmap);
  if (animation) WebPAnimDecoderDelete(animation);
  if (demux) WebPDemuxDelete(demux);
  WebPFree(rgba);
  if (frame) IWICBitmapFrameDecode_Release(frame);
  if (decoder) IWICBitmapDecoder_Release(decoder);
  if (stream) IWICStream_Release(stream);
  free(png.png);
  if (factory) IWICImagingFactory_Release(factory);
  if (SUCCEEDED(init)) CoUninitialize();
  return result;
}
#endif

CAMLprim value logseq_native_clipboard_read_windows_files(value unit_v) {
  CAMLparam1(unit_v);
  CAMLlocal2(result_v, path_v);
  result_v = caml_alloc(0, 0);
#if defined(_WIN32)
  if (IsClipboardFormatAvailable(CF_HDROP) && OpenClipboard(NULL)) {
    HDROP drop = GetClipboardData(CF_HDROP);
    UINT count = drop ? DragQueryFileW(drop, 0xFFFFFFFF, NULL, 0) : 0;
    char **paths = count ? calloc(count, sizeof(char *)) : NULL;
    if (count && !paths) {
      CloseClipboard();
      caml_raise_out_of_memory();
    }
    UINT converted = 0;
    if (drop) {
      for (UINT i = 0; i < count; i++) {
        UINT length = DragQueryFileW(drop, i, NULL, 0);
        WCHAR *wide = malloc(((size_t)length + 1) * sizeof(WCHAR));
        if (!wide) break;
        UINT copied = DragQueryFileW(drop, i, wide, length + 1);
        if (copied > 0 && copied <= length) {
          paths[i] = logseq_utf8_from_wide(wide);
          if (paths[i]) converted++;
        }
        free(wide);
      }
    }
    CloseClipboard();
    result_v = caml_alloc(converted, 0);
    mlsize_t output = 0;
    for (UINT i = 0; i < count; i++) {
      if (paths && paths[i]) {
        path_v = caml_copy_string(paths[i]);
        Store_field(result_v, output, path_v);
        output++;
        free(paths[i]);
      }
    }
    free(paths);
  }
#endif
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_clipboard_read_windows_bitmap(value unit_v) {
#if defined(_WIN32)
  CAMLparam1(unit_v);
  CAMLlocal1(png_v);
  if (!IsClipboardFormatAvailable(CF_BITMAP)) CAMLreturn(Val_none);
  IWICImagingFactory *factory = NULL;
  IWICBitmap *bitmap = NULL;
  uint8_t *png = NULL;
  size_t length = 0;
  caml_enter_blocking_section();
  HRESULT init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  HRESULT status = init;
  if (SUCCEEDED(init) || init == RPC_E_CHANGED_MODE)
    status = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                              &IID_IWICImagingFactory, (void **)&factory);
  if (SUCCEEDED(status) && OpenClipboard(NULL)) {
    /* Windows can synthesize CF_BITMAP from CF_DIB and CF_DIBV5. */
    HBITMAP source = GetClipboardData(CF_BITMAP);
    if (source) {
      HPALETTE palette = GetClipboardData(CF_PALETTE);
      /* The converted bitmap has no defined alpha channel. */
      status = IWICImagingFactory_CreateBitmapFromHBITMAP(
        factory, source, palette, WICBitmapIgnoreAlpha, &bitmap);
    }
    CloseClipboard();
  }
  if (SUCCEEDED(status) && bitmap)
    status = logseq_publish_write_wic(factory, (IWICBitmapSource *)bitmap, false,
                                     &png, &length);
  if (bitmap) IWICBitmap_Release(bitmap);
  if (factory) IWICImagingFactory_Release(factory);
  if (SUCCEEDED(init)) CoUninitialize();
  caml_leave_blocking_section();
  if (FAILED(status) || !png) {
    free(png);
    CAMLreturn(Val_none);
  }
  png_v = caml_alloc_initialized_string(length, (const char *)png);
  free(png);
  CAMLreturn(caml_alloc_some(png_v));
#else
  (void)unit_v;
  return Val_none;
#endif
}

#if defined(__APPLE__)
static CGImageRef logseq_imageio_thumbnail(CGImageSourceRef source, size_t index,
                                           int64_t max_edge) {
  CFNumberRef maximum = CFNumberCreate(NULL, kCFNumberSInt64Type, &max_edge);
  if (!maximum) return NULL;
  const void *keys[] = {kCGImageSourceCreateThumbnailFromImageAlways,
    kCGImageSourceCreateThumbnailWithTransform, kCGImageSourceThumbnailMaxPixelSize,
    kCGImageSourceShouldCache};
  const void *values[] = {kCFBooleanTrue, kCFBooleanTrue, maximum, kCFBooleanFalse};
  CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 4,
    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CGImageRef image = options ? CGImageSourceCreateThumbnailAtIndex(source, index, options) : NULL;
  if (options) CFRelease(options);
  CFRelease(maximum);
  return image;
}

struct logseq_animation_frame {
  size_t width, height, x, y;
  int orientation;
};

static CGContextRef logseq_srgb_bitmap(size_t width, size_t height) {
  if (!width || !height || width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4))
    return NULL;
  CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = color ? CGBitmapContextCreate(NULL, width, height, 8,
    width * 4, color, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big) : NULL;
  if (color) CGColorSpaceRelease(color);
  return context;
}

/* The rectangle uses top-left canvas coordinates, as in APNG and WebP. */
static CGImageRef logseq_animation_thumbnail(CGImageRef image,
    struct logseq_animation_frame canvas, int64_t max_edge) {
  double w = canvas.width, h = canvas.height;
  bool transpose = canvas.orientation >= 5;
  double ow = transpose ? h : w, oh = transpose ? w : h;
  double scale = fmin(1., max_edge / fmax(w, h));
  size_t width = (size_t)fmax(1., round(ow * scale));
  size_t height = (size_t)fmax(1., round(oh * scale));
  CGContextRef context = logseq_srgb_bitmap(width, height);
  if (!context) return NULL;
  CGContextClearRect(context, CGRectMake(0, 0, width, height));
  size_t frame_width = CGImageGetWidth(image), frame_height = CGImageGetHeight(image);
  CGImageRef composed = NULL;
  CGRect draw_rect = CGRectMake(0, 0, w, h);
  if (frame_width != canvas.width || frame_height != canvas.height) {
    /* Keep transparent padding around the frame so interpolation can sample
       across its edges. Space beyond four output pixels is already clear. */
    double padding = ceil(4 * fmax(ow / width, oh / height));
    double x = canvas.x, y = h - canvas.y - frame_height;
    double left = fmax(0, x - padding), bottom = fmax(0, y - padding);
    double right = fmin(w, x + frame_width + padding);
    double top = fmin(h, y + frame_height + padding);
    draw_rect = CGRectMake(left, bottom, right - left, top - bottom);
    CGContextRef padded = logseq_srgb_bitmap(right - left, top - bottom);
    if (padded) {
      CGContextClearRect(padded, CGRectMake(0, 0, right - left, top - bottom));
      CGContextSetBlendMode(padded, kCGBlendModeCopy);
      CGContextDrawImage(padded, CGRectMake(x - left, y - bottom, frame_width, frame_height),
        image);
      composed = CGBitmapContextCreateImage(padded);
      CGContextRelease(padded);
    }
    if (!composed) {
      CGContextRelease(context);
      return NULL;
    }
    image = composed;
  }
  CGContextScaleCTM(context, width / ow, height / oh);
  const CGAffineTransform transforms[] = {
    {1, 0, 0, 1, 0, 0}, {-1, 0, 0, 1, w, 0},
    {-1, 0, 0, -1, w, h}, {1, 0, 0, -1, 0, h},
    {0, -1, -1, 0, h, w}, {0, -1, 1, 0, 0, w},
    {0, 1, 1, 0, 0, 0}, {0, 1, -1, 0, h, 0}
  };
  CGContextConcatCTM(context, transforms[canvas.orientation - 1]);
  CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
  CGContextSetBlendMode(context, kCGBlendModeCopy);
  CGContextDrawImage(context, draw_rect, image);
  CGImageRef thumbnail = CGBitmapContextCreateImage(context);
  CGContextRelease(context);
  if (composed) CGImageRelease(composed);
  return thumbnail;
}

static uint32_t logseq_png_read_u32(const uint8_t *data) {
  return ((uint32_t)data[0] << 24) | ((uint32_t)data[1] << 16) |
    ((uint32_t)data[2] << 8) | data[3];
}

static void logseq_png_write_u32(uint8_t *data, uint32_t value) {
  for (int i = 0; i < 4; i++) data[i] = (uint8_t)(value >> (24 - 8 * i));
}

static bool logseq_png_valid_crc(const uint8_t *chunk, size_t length) {
  return SDL_crc32(0, chunk + 4, length + 4) == logseq_png_read_u32(chunk + 8 + length);
}

/* ImageIO's APNG indices are not Chromium's animation frame indices. Rebuild
   the first frame as a still PNG and keep IDAT only when it is that frame. */
static CFDataRef logseq_apng_first_frame(CFDataRef data,
    struct logseq_animation_frame *canvas, bool *animated) {
  const uint8_t *bytes = CFDataGetBytePtr(data);
  size_t size = (size_t)CFDataGetLength(data);
  if (size < 33 || memcmp(bytes, "\x89PNG\r\n\x1a\n", 8) != 0 ||
      logseq_png_read_u32(bytes + 8) != 13 || memcmp(bytes + 12, "IHDR", 4) != 0)
    return NULL;
  size_t idat = 0, control = 0;
  canvas->width = logseq_png_read_u32(bytes + 16);
  canvas->height = logseq_png_read_u32(bytes + 20);
  canvas->orientation = 1;
  for (size_t offset = 33; size - offset >= 12;) {
    const uint8_t *chunk = bytes + offset;
    size_t length = logseq_png_read_u32(chunk);
    if (length > size - offset - 12) return NULL;
    if (!idat && memcmp(chunk + 4, "acTL", 4) == 0 && length == 8 &&
        logseq_png_valid_crc(chunk, length) && logseq_png_read_u32(chunk + 8) > 0)
      *animated = true;
    if (!idat && memcmp(chunk + 4, "IDAT", 4) == 0) idat = offset;
    if (*animated && memcmp(chunk + 4, "fcTL", 4) == 0 && !control) control = offset;
    if (memcmp(chunk + 4, "eXIf", 4) == 0 &&
        logseq_png_valid_crc(chunk, length))
      canvas->orientation = logseq_tiff_exif_orientation(chunk + 8, length);
    if (memcmp(chunk + 4, "IEND", 4) == 0) break;
    offset += length + 12;
  }
  if (!(*animated && idat && control) || !logseq_png_valid_crc(bytes + 8, 13) ||
      size - control < 38 || logseq_png_read_u32(bytes + control) != 26 ||
      !logseq_png_valid_crc(bytes + control, 26) ||
      logseq_png_read_u32(bytes + control + 8) != 0)
    return NULL;
  size_t width = logseq_png_read_u32(bytes + control + 12);
  size_t height = logseq_png_read_u32(bytes + control + 16);
  canvas->x = logseq_png_read_u32(bytes + control + 20);
  canvas->y = logseq_png_read_u32(bytes + control + 24);
  bool default_is_frame = control < idat;
  if (!width || !height || width > canvas->width || height > canvas->height ||
      canvas->x > canvas->width - width || canvas->y > canvas->height - height ||
      (default_is_frame && (width != canvas->width || height != canvas->height)) ||
      bytes[control + 32] > 2 || bytes[control + 33] > 1)
    return NULL;
  CFMutableDataRef frame = CFDataCreateMutable(NULL, 0);
  if (!frame) return NULL;
  uint8_t header[33];
  memcpy(header, bytes, sizeof(header));
  logseq_png_write_u32(header + 16, (uint32_t)width);
  logseq_png_write_u32(header + 20, (uint32_t)height);
  logseq_png_write_u32(header + 29, SDL_crc32(0, header + 12, 17));
  CFDataAppendBytes(frame, header, sizeof(header));
  for (size_t offset = sizeof(header); offset < idat;) {
    const uint8_t *chunk = bytes + offset;
    size_t length = logseq_png_read_u32(chunk);
    if (memcmp(chunk + 4, "acTL", 4) != 0 && memcmp(chunk + 4, "fcTL", 4) != 0)
      CFDataAppendBytes(frame, chunk, length + 12);
    offset += length + 12;
  }
  bool has_pixels = false;
  uint32_t sequence = 1;
  for (size_t offset = default_is_frame ? idat : control + 38; size - offset >= 12;) {
    const uint8_t *chunk = bytes + offset;
    size_t length = logseq_png_read_u32(chunk);
    if (length > size - offset - 12) break;
    if (memcmp(chunk + 4, "fcTL", 4) == 0 || memcmp(chunk + 4, "IEND", 4) == 0) {
      if (!has_pixels) break;
      static const uint8_t iend[] = {0, 0, 0, 0, 'I', 'E', 'N', 'D', 174, 66, 96, 130};
      CFDataAppendBytes(frame, iend, sizeof(iend));
      return frame;
    }
    if (default_is_frame && memcmp(chunk + 4, "IDAT", 4) == 0) {
      CFDataAppendBytes(frame, chunk, length + 12);
      has_pixels = true;
    } else if (!default_is_frame && memcmp(chunk + 4, "fdAT", 4) == 0) {
      if (length < 4 || !logseq_png_valid_crc(chunk, length) ||
          logseq_png_read_u32(chunk + 8) != sequence++) break;
      size_t payload = length - 4;
      uint8_t idat_header[] = {0, 0, 0, 0, 'I', 'D', 'A', 'T'};
      uint8_t crc[4];
      logseq_png_write_u32(idat_header, (uint32_t)payload);
      logseq_png_write_u32(crc,
        SDL_crc32(SDL_crc32(0, idat_header + 4, 4), chunk + 12, payload));
      CFDataAppendBytes(frame, idat_header, sizeof(idat_header));
      CFDataAppendBytes(frame, chunk + 12, payload);
      CFDataAppendBytes(frame, crc, sizeof(crc));
      has_pixels = true;
    }
    offset += length + 12;
  }
  CFRelease(frame);
  return NULL;
}

static CGImageRef logseq_webp_animation_thumbnail(CFDataRef data, int64_t max_edge) {
  WebPData input = {CFDataGetBytePtr(data), (size_t)CFDataGetLength(data)};
  WebPDemuxer *demux = WebPDemux(&input);
  if (!demux) return NULL;
  CGImageRef thumbnail = NULL;
  WebPIterator frame;
  if (WebPDemuxGetFrame(demux, 1, &frame)) {
    int width, height;
    uint8_t *pixels = WebPDecodeRGBA(frame.fragment.bytes, frame.fragment.size, &width, &height);
    if (pixels) {
      struct logseq_animation_frame canvas = {
        WebPDemuxGetI(demux, WEBP_FF_CANVAS_WIDTH),
        WebPDemuxGetI(demux, WEBP_FF_CANVAS_HEIGHT),
        frame.x_offset, frame.y_offset, logseq_webp_exif_orientation(input.bytes, input.size)
      };
      CGColorSpaceRef color = NULL;
      WebPChunkIterator profile;
      if (WebPDemuxGetChunk(demux, "ICCP", 1, &profile)) {
        CFDataRef icc = CFDataCreate(NULL, profile.chunk.bytes, profile.chunk.size);
        if (icc) {
          color = CGColorSpaceCreateWithICCData(icc);
          CFRelease(icc);
        }
        WebPDemuxReleaseChunkIterator(&profile);
      }
      if (color && CGColorSpaceGetModel(color) != kCGColorSpaceModelRGB) {
        CGColorSpaceRelease(color);
        color = NULL;
      }
      if (!color) color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, pixels,
        (size_t)width * height * 4, NULL);
      CGImageRef image = color && provider ? CGImageCreate(width, height, 8, 32,
        (size_t)width * 4, color, kCGImageAlphaLast | kCGBitmapByteOrder32Big,
        provider, NULL, true, kCGRenderingIntentDefault) : NULL;
      if (image) {
        thumbnail = logseq_animation_thumbnail(image, canvas, max_edge);
        CGImageRelease(image);
      }
      if (provider) CGDataProviderRelease(provider);
      if (color) CGColorSpaceRelease(color);
      WebPFree(pixels);
    }
    WebPDemuxReleaseIterator(&frame);
  }
  WebPDemuxDelete(demux);
  return thumbnail;
}

static size_t logseq_encode_webp(CGImageRef image, uint8_t **output) {
  size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
  size_t stride = width * 4;
  uint8_t *pixels = calloc(height, stride);
  if (!pixels) return 0;
  CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = color ? CGBitmapContextCreate(pixels, width, height, 8,
    stride, color, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big) : NULL;
  if (color) CGColorSpaceRelease(color);
  size_t length = 0;
  if (context) {
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    CGContextRelease(context);
    /* libwebp consumes straight RGBA. Core Graphics draws premultiplied RGBA. */
    for (size_t i = 0; i < height * stride; i += 4) {
      unsigned int alpha = pixels[i + 3];
      if (alpha > 0 && alpha < 255)
        for (size_t channel = 0; channel < 3; channel++)
          pixels[i + channel] = (uint8_t)((pixels[i + channel] * 255 + alpha / 2) / alpha);
    }
    length = WebPEncodeRGBA(pixels, (int)width, (int)height, (int)stride, 90., output);
  }
  free(pixels);
  return length;
}

static CFDataRef logseq_encode_imageio(CGImageRef image, CFStringRef type) {
  CFMutableDataRef data = CFDataCreateMutable(NULL, 0);
  if (!data) return NULL;
  CGImageDestinationRef destination = CGImageDestinationCreateWithData(data, type, 1, NULL);
  if (!destination) {
    CFRelease(data);
    return NULL;
  }
  double value = .9;
  CFNumberRef quality = CFNumberCreate(NULL, kCFNumberDoubleType, &value);
  const void *keys[] = {kCGImageDestinationLossyCompressionQuality};
  const void *values[] = {quality};
  CFDictionaryRef options = quality ? CFDictionaryCreate(NULL, keys, values, 1,
    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) : NULL;
  CGImageDestinationAddImage(destination, image, options);
  bool ok = CGImageDestinationFinalize(destination);
  if (options) CFRelease(options);
  if (quality) CFRelease(quality);
  CFRelease(destination);
  if (ok) return data;
  CFRelease(data);
  return NULL;
}
#endif

CAMLprim value logseq_native_clipboard_assets(value unit_v) {
  CAMLparam1(unit_v);
  CAMLlocal4(assets, entry, payload, cell);
  assets = Val_emptylist;
#if defined(__APPLE__)
  void *pool = objc_autoreleasePoolPush();
  id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  id (*send_arg)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
  id clipboard = send((id)objc_getClass("NSPasteboard"), sel_registerName("generalPasteboard"));
  id items = send(clipboard, sel_registerName("pasteboardItems"));
  unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(items, sel_registerName("count"));
  while (count > 0) {
    id item = ((id (*)(id, SEL, unsigned long))objc_msgSend)(items,
      sel_registerName("objectAtIndex:"), --count);
    CFStringRef url = (CFStringRef)send_arg(item, sel_registerName("stringForType:"),
      (id)CFSTR("public.file-url"));
    int tag;
    if (url) {
      CFURLRef file = CFURLCreateWithString(NULL, url, NULL);
      if (!file) continue;
      CFStringRef scheme = CFURLCopyScheme(file);
      CFStringRef host = CFURLCopyHostName(file);
      bool local = scheme && CFEqual(scheme, CFSTR("file"))
        && (!host || CFStringGetLength(host) == 0 || CFEqual(host, CFSTR("localhost")));
      char path[PATH_MAX];
      bool valid = local && CFURLGetFileSystemRepresentation(file, true,
        (UInt8 *)path, sizeof(path)) && path[0] == '/';
      if (scheme) CFRelease(scheme);
      if (host) CFRelease(host);
      CFRelease(file);
      if (!valid) continue;
      tag = 0; /* Clipboard_file */
      payload = caml_copy_string(path);
    } else {
      SEL data_for_type = sel_registerName("dataForType:");
      CFDataRef data = (CFDataRef)send_arg(item, data_for_type, (id)CFSTR("public.png"));
      CFDataRef converted = NULL;
      if (!data) {
        CFDataRef tiff = (CFDataRef)send_arg(item, data_for_type, (id)CFSTR("public.tiff"));
        CGImageSourceRef source = tiff ? CGImageSourceCreateWithData(tiff, NULL) : NULL;
        CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
        if (source) CFRelease(source);
        if (image) {
          converted = logseq_encode_imageio(image, CFSTR("public.png"));
          CGImageRelease(image);
        }
        data = converted;
      }
      if (!data) continue;
      CFIndex size = CFDataGetLength(data);
      if (size == 0) {
        if (converted) CFRelease(converted);
        continue;
      }
      tag = 1; /* Clipboard_png */
      payload = caml_alloc_initialized_string(size, (const char *)CFDataGetBytePtr(data));
      if (converted) CFRelease(converted);
    }
    entry = caml_alloc(1, tag);
    Store_field(entry, 0, payload);
    cell = caml_alloc(2, 0);
    Store_field(cell, 0, entry);
    Store_field(cell, 1, assets);
    assets = cell;
  }
  objc_autoreleasePoolPop(pool);
#endif
  CAMLreturn(assets);
}

CAMLprim value logseq_native_windows_webp_width(value encoded_v) {
#ifdef _WIN32
  int width;
  if (WebPGetInfo((const uint8_t *)Bytes_val(encoded_v),
                  caml_string_length(encoded_v), &width, NULL))
    return Val_int(width);
#else
  (void)encoded_v;
#endif
  return Val_int(0);
}

CAMLprim value logseq_native_publish_image_variant(value mime_v, value size_v, value encoded_v) {
  CAMLparam3(mime_v, size_v, encoded_v);
#if defined(__APPLE__)
  CAMLlocal1(result_v);
  const char *mime = String_val(mime_v);
  CFStringRef type = NULL;
  if (strcmp(mime, "image/png") == 0) type = CFSTR("public.png");
  else if (strcmp(mime, "image/jpeg") == 0) type = CFSTR("public.jpeg");
  else if (strcmp(mime, "image/webp") != 0) caml_invalid_argument("Unsupported publish image type");
  int64_t max_edge = Long_val(size_v);
  if (max_edge < 1 || max_edge > 1600) caml_invalid_argument("Invalid publish image size");
  CFDataRef data = CFDataCreate(NULL, (const UInt8 *)Bytes_val(encoded_v),
    caml_string_length(encoded_v));
  if (!data) caml_raise_out_of_memory();
  CFDataRef encoded = NULL;
  uint8_t *webp = NULL;
  size_t length = 0;
  caml_enter_blocking_section();
  WebPBitstreamFeatures features;
  bool animated_webp =
    WebPGetFeatures(CFDataGetBytePtr(data), (size_t)CFDataGetLength(data),
      &features) == VP8_STATUS_OK && features.has_animation;
  CGImageRef image = NULL;
  if (animated_webp) {
    image = logseq_webp_animation_thumbnail(data, max_edge);
  } else {
    struct logseq_animation_frame canvas = {0};
    bool apng = false;
    CFDataRef frame = logseq_apng_first_frame(data, &canvas, &apng);
    CGImageSourceRef source = (frame || !apng)
      ? CGImageSourceCreateWithData(frame ? frame : data, NULL) : NULL;
    if (source && CGImageSourceGetStatus(source) == kCGImageStatusComplete) {
      if (apng) {
        CGImageRef decoded = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        if (decoded) {
          image = logseq_animation_thumbnail(decoded, canvas, max_edge);
          CGImageRelease(decoded);
        }
      } else if (CGImageSourceGetCount(source) == 1) {
        image = logseq_imageio_thumbnail(source, 0, max_edge);
      }
    }
    if (source) CFRelease(source);
    if (frame) CFRelease(frame);
  }
  if (image) {
    if (type) {
      encoded = logseq_encode_imageio(image, type);
      if (encoded) length = (size_t)CFDataGetLength(encoded);
    } else {
      length = logseq_encode_webp(image, &webp);
    }
    CGImageRelease(image);
  }
  CFRelease(data);
  caml_leave_blocking_section();
  if (length == 0) {
    if (encoded) CFRelease(encoded);
    if (webp) WebPFree(webp);
    caml_failwith("Cannot encode published image");
  }
  const uint8_t *output = encoded ? CFDataGetBytePtr(encoded) : webp;
  result_v = caml_alloc_initialized_string(length, (const char *)output);
  if (encoded) CFRelease(encoded);
  if (webp) WebPFree(webp);
  CAMLreturn(caml_alloc_some(result_v));
#elif defined(_WIN32) || defined(__linux__)
  CAMLlocal1(result_v);
  const char *mime = String_val(mime_v);
  enum logseq_publish_format format;
  if (strcmp(mime, "image/png") == 0) format = LOGSEQ_PUBLISH_PNG;
  else if (strcmp(mime, "image/jpeg") == 0) format = LOGSEQ_PUBLISH_JPEG;
  else if (strcmp(mime, "image/webp") == 0) format = LOGSEQ_PUBLISH_WEBP;
  else caml_invalid_argument("Unsupported publish image type");
  intnat max_edge = Long_val(size_v);
  if (max_edge < 1 || max_edge > 1600) caml_invalid_argument("Invalid publish image size");
  size_t bytes = caml_string_length(encoded_v);
  uint8_t *data = malloc(bytes ? bytes : 1);
  if (!data) caml_raise_out_of_memory();
  memcpy(data, Bytes_val(encoded_v), bytes);
  uint8_t *output = NULL;
  size_t length = 0;
  caml_enter_blocking_section();
#ifdef _WIN32
  enum logseq_publish_status status = logseq_publish_image_windows(
    data, bytes, format, (UINT)max_edge, &output, &length);
#else
  enum logseq_publish_status status = logseq_publish_image_linux(
    data, bytes, format, (int)max_edge, &output, &length);
#endif
  free(data);
  caml_leave_blocking_section();
  if (status == LOGSEQ_PUBLISH_ENCODED)
    result_v = caml_alloc_initialized_string(length, (const char *)output);
#ifdef _WIN32
  if (format == LOGSEQ_PUBLISH_WEBP) {
    if (output) WebPFree(output);
  } else free(output);
#else
  if (output) {
    if (format == LOGSEQ_PUBLISH_WEBP) logseq_webp.free_buffer(output);
    else free(output);
  }
  if (status == LOGSEQ_PUBLISH_ORIGINAL) CAMLreturn(Val_none);
#endif
  if (status != LOGSEQ_PUBLISH_ENCODED) caml_failwith("Cannot encode published image");
  CAMLreturn(caml_alloc_some(result_v));
#else
  caml_failwith("Published image encoding is not supported on this host");
#endif
}

/* The decoder borrows its encoded payload. Both live outside the OCaml
   heap so a worker can release the runtime lock while decoding. */
typedef struct {
  WebPAnimDecoder *decoder;
  uint8_t *encoded;
  uint8_t *oriented;
  size_t canvas_bytes;
  size_t width, height;
  int orientation;
} LogseqWebPAnimation;

#define WebPAnimation_val(v) ((LogseqWebPAnimation *)Data_custom_val(v))

static void logseq_free_webp_animation(value animation_v) {
  LogseqWebPAnimation *animation = WebPAnimation_val(animation_v);
  if (animation->decoder) WebPAnimDecoderDelete(animation->decoder);
  free(animation->encoded);
  free(animation->oriented);
  *animation = (LogseqWebPAnimation){0};
}

static struct custom_operations logseq_webp_animation_ops = {
  "logseq.webp.animation",
  logseq_free_webp_animation,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

CAMLprim value logseq_native_webp_canvas(value encoded_v) {
  CAMLparam1(encoded_v);
  CAMLlocal1(dimensions);
  WebPBitstreamFeatures features;
  if (WebPGetFeatures((const uint8_t *)Bytes_val(encoded_v),
                      caml_string_length(encoded_v), &features) != VP8_STATUS_OK ||
      !features.has_animation)
    caml_failwith("Malformed animated WebP header");
  int orientation = logseq_webp_exif_orientation(
    (const uint8_t *)Bytes_val(encoded_v), caml_string_length(encoded_v));
  dimensions = caml_alloc_tuple(3);
  Store_field(dimensions, 0, Val_int(orientation >= 5 ? features.height : features.width));
  Store_field(dimensions, 1, Val_int(orientation >= 5 ? features.width : features.height));
  Store_field(dimensions, 2, Val_int(orientation));
  CAMLreturn(dimensions);
}

CAMLprim value logseq_native_webp_open(value encoded_v, value canvas_bytes_v, value orientation_v) {
  CAMLparam3(encoded_v, canvas_bytes_v, orientation_v);
  CAMLlocal2(animation_v, result);
  size_t encoded_length = caml_string_length(encoded_v);
  size_t canvas_bytes = Long_val(canvas_bytes_v);
  int orientation = Int_val(orientation_v);
  WebPAnimDecoderOptions options;
  if (!WebPAnimDecoderOptionsInit(&options))
    caml_failwith("Incompatible libwebp animation decoder");
  options.color_mode = MODE_rgbA;

  animation_v = caml_alloc_custom_mem(&logseq_webp_animation_ops,
    sizeof(LogseqWebPAnimation), encoded_length + (orientation == 1 ? 2 : 3) * canvas_bytes);
  *WebPAnimation_val(animation_v) = (LogseqWebPAnimation){0};
  uint8_t *encoded = malloc(encoded_length);
  if (!encoded) caml_failwith("Cannot allocate animated WebP payload");
  memcpy(encoded, Bytes_val(encoded_v), encoded_length);
  WebPAnimation_val(animation_v)->encoded = encoded;
  WebPData data = {encoded, encoded_length};
  caml_enter_blocking_section();
  WebPAnimDecoder *decoder = WebPAnimDecoderNew(&data, &options);
  caml_leave_blocking_section();

  WebPAnimInfo info;
  if (!decoder || !WebPAnimDecoderGetInfo(decoder, &info) ||
      (uint64_t)info.canvas_width * info.canvas_height * 4 != canvas_bytes ||
      info.frame_count == 0) {
    WebPAnimation_val(animation_v)->decoder = decoder;
    logseq_free_webp_animation(animation_v);
    caml_failwith("Cannot open animated WebP");
  }
  WebPAnimation_val(animation_v)->decoder = decoder;
  WebPAnimation_val(animation_v)->canvas_bytes = canvas_bytes;
  WebPAnimation_val(animation_v)->width = info.canvas_width;
  WebPAnimation_val(animation_v)->height = info.canvas_height;
  WebPAnimation_val(animation_v)->orientation = orientation;
  if (orientation != 1) {
    WebPAnimation_val(animation_v)->oriented = malloc(canvas_bytes);
    if (!WebPAnimation_val(animation_v)->oriented) {
      logseq_free_webp_animation(animation_v);
      caml_failwith("Cannot allocate oriented WebP canvas");
    }
  }
  result = caml_alloc_tuple(3);
  Store_field(result, 0, animation_v);
  Store_field(result, 1, Val_long(info.frame_count));
  Store_field(result, 2, Val_long(info.loop_count));
  CAMLreturn(result);
}

CAMLprim value logseq_native_webp_next(value animation_v, value restart_v) {
  CAMLparam2(animation_v, restart_v);
  CAMLlocal2(pixels_v, result);
  const LogseqWebPAnimation animation = *WebPAnimation_val(animation_v);
  WebPAnimDecoder *decoder = animation.decoder;
  if (!decoder) caml_invalid_argument("Animated WebP decoder is closed");
  uint8_t *pixels = NULL;
  int timestamp = 0;
  bool restart = Bool_val(restart_v);
  caml_enter_blocking_section();
  if (restart) WebPAnimDecoderReset(decoder);
  int ok = WebPAnimDecoderGetNext(decoder, &pixels, &timestamp);
  if (ok && animation.oriented) {
    logseq_copy_rgba_oriented(animation.oriented, pixels, animation.width,
      animation.height, animation.orientation);
    pixels = animation.oriented;
  }
  caml_leave_blocking_section();
  if (!ok) caml_failwith("Cannot decode animated WebP frame");
  pixels_v = caml_alloc_initialized_string(animation.canvas_bytes, (const char *)pixels);
  result = caml_alloc_tuple(2);
  Store_field(result, 0, pixels_v);
  Store_field(result, 1, Val_int(timestamp));
  CAMLreturn(result);
}

CAMLprim value logseq_native_webp_close(value animation_v) {
  logseq_free_webp_animation(animation_v);
  return Val_unit;
}

#if defined(__APPLE__)
#define GifSource_val(v) (*(CGImageSourceRef *)Data_custom_val(v))

static void logseq_free_gif_animation(value animation_v) {
  CGImageSourceRef source = GifSource_val(animation_v);
  if (source) CFRelease(source);
  GifSource_val(animation_v) = NULL;
}

static struct custom_operations logseq_gif_animation_ops = {
  "logseq.gif.animation",
  logseq_free_gif_animation,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

static double logseq_gif_property(CFDictionaryRef properties, CFStringRef key,
                                  double absent) {
  CFDictionaryRef gif = properties ? CFDictionaryGetValue(properties, kCGImagePropertyGIFDictionary) : NULL;
  if (!gif || CFGetTypeID(gif) != CFDictionaryGetTypeID()) return absent;
  CFNumberRef number = CFDictionaryGetValue(gif, key);
  double value;
  return number && CFGetTypeID(number) == CFNumberGetTypeID()
    && CFNumberGetValue(number, kCFNumberDoubleType, &value) && isfinite(value)
    ? value : absent;
}
#elif defined(__linux__)
/* Load the system GIF decoder without requiring GTK headers or a display. */
typedef struct { long seconds, microseconds; } LogseqGifTime;
typedef struct {
  void *animation, *iter;
  long elapsed_ms;
} LogseqLinuxGif;

static struct {
  void *(*loader_new)(const char *, void **);
  int (*write)(void *, const uint8_t *, size_t, void **);
  int (*close)(void *, void **);
  void *(*animation)(void *);
  int (*is_static)(void *);
  void *(*iter)(void *, const LogseqGifTime *);
  int (*advance)(void *, const LogseqGifTime *);
  void *(*pixbuf)(void *);
  int (*delay)(void *);
  uint8_t *(*pixels)(void *);
  int (*width)(void *);
  int (*height)(void *);
  int (*stride)(void *);
  int (*channels)(void *);
  void *(*ref)(void *);
  void (*unref)(void *);
  bool ready;
} logseq_gif;
static pthread_once_t logseq_gif_once = PTHREAD_ONCE_INIT;

static void logseq_load_gif(void) {
  void *library = dlopen("libgdk_pixbuf-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
  if (!library) return;
#define LOAD_GIF(member, symbol) do { \
  if (!(logseq_gif.member = dlsym(library, symbol))) { dlclose(library); return; } \
} while (0)
  LOAD_GIF(loader_new, "gdk_pixbuf_loader_new_with_type");
  LOAD_GIF(write, "gdk_pixbuf_loader_write");
  LOAD_GIF(close, "gdk_pixbuf_loader_close");
  LOAD_GIF(animation, "gdk_pixbuf_loader_get_animation");
  LOAD_GIF(is_static, "gdk_pixbuf_animation_is_static_image");
  LOAD_GIF(iter, "gdk_pixbuf_animation_get_iter");
  LOAD_GIF(advance, "gdk_pixbuf_animation_iter_advance");
  LOAD_GIF(pixbuf, "gdk_pixbuf_animation_iter_get_pixbuf");
  LOAD_GIF(delay, "gdk_pixbuf_animation_iter_get_delay_time");
  LOAD_GIF(pixels, "gdk_pixbuf_get_pixels");
  LOAD_GIF(width, "gdk_pixbuf_get_width");
  LOAD_GIF(height, "gdk_pixbuf_get_height");
  LOAD_GIF(stride, "gdk_pixbuf_get_rowstride");
  LOAD_GIF(channels, "gdk_pixbuf_get_n_channels");
  LOAD_GIF(ref, "g_object_ref");
  LOAD_GIF(unref, "g_object_unref");
#undef LOAD_GIF
  logseq_gif.ready = true;
}

#define LinuxGif_val(v) ((LogseqLinuxGif *)Data_custom_val(v))

static void logseq_free_linux_gif(value animation_v) {
  LogseqLinuxGif *gif = LinuxGif_val(animation_v);
  if (gif->iter) logseq_gif.unref(gif->iter);
  if (gif->animation) logseq_gif.unref(gif->animation);
  *gif = (LogseqLinuxGif){0};
}

static struct custom_operations logseq_linux_gif_ops = {
  "logseq.gif.linux",
  logseq_free_linux_gif,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};
#endif

CAMLprim value logseq_native_gif_open(value encoded_v) {
  CAMLparam1(encoded_v);
#if defined(__APPLE__)
  CAMLlocal2(animation_v, result_v);
  size_t length = caml_string_length(encoded_v);
  animation_v = caml_alloc_custom_mem(&logseq_gif_animation_ops, sizeof(CGImageSourceRef), length);
  GifSource_val(animation_v) = NULL;
  CFDataRef data = CFDataCreate(NULL, (const UInt8 *)Bytes_val(encoded_v), length);
  if (!data) caml_raise_out_of_memory();
  caml_enter_blocking_section();
  CGImageSourceRef source = CGImageSourceCreateWithData(data, NULL);
  CFRelease(data);
  size_t frames = source ? CGImageSourceGetCount(source) : 0;
  double plays = 1;
  bool complete = true;
  if (frames > 1) {
    complete = CGImageSourceGetStatus(source) == kCGImageStatusComplete;
    if (complete) {
      CFDictionaryRef properties = CGImageSourceCopyProperties(source, NULL);
      /* ImageIO reports total plays, with zero meaning unlimited. */
      plays = logseq_gif_property(properties, kCGImagePropertyGIFLoopCount, 1);
      if (properties) CFRelease(properties);
    }
  }
  caml_leave_blocking_section();
  GifSource_val(animation_v) = source;
  if (frames <= 1) {
    logseq_free_gif_animation(animation_v);
    CAMLreturn(Val_none);
  }
  if (!complete || frames > Max_long || plays < 0 || plays > 65536) {
    logseq_free_gif_animation(animation_v);
    caml_failwith("Cannot open animated GIF");
  }
  result_v = caml_alloc_tuple(3);
  Store_field(result_v, 0, animation_v);
  Store_field(result_v, 1, Val_long(frames));
  Store_field(result_v, 2, Val_long((int)plays));
  CAMLreturn(caml_alloc_some(result_v));
#else
  CAMLreturn(Val_none);
#endif
}

CAMLprim value logseq_native_gif_open_linux(value encoded_v) {
  CAMLparam1(encoded_v);
#if defined(__linux__)
  CAMLlocal1(animation_v);
  size_t length = caml_string_length(encoded_v);
  animation_v = caml_alloc_custom_mem(&logseq_linux_gif_ops, sizeof(LogseqLinuxGif), length);
  *LinuxGif_val(animation_v) = (LogseqLinuxGif){0};
  uint8_t *data = malloc(length);
  if (!data) caml_raise_out_of_memory();
  memcpy(data, Bytes_val(encoded_v), length);
  void *animation = NULL;
  caml_enter_blocking_section();
  if (pthread_once(&logseq_gif_once, logseq_load_gif) == 0 && logseq_gif.ready) {
    void *loader = logseq_gif.loader_new("gif", NULL);
    if (loader) {
      bool wrote = logseq_gif.write(loader, data, length, NULL);
      if (logseq_gif.close(loader, NULL) && wrote) {
        void *borrowed = logseq_gif.animation(loader);
        if (borrowed && !logseq_gif.is_static(borrowed))
          animation = logseq_gif.ref(borrowed);
      }
      logseq_gif.unref(loader);
    }
  }
  free(data);
  caml_leave_blocking_section();
  if (!animation) CAMLreturn(Val_none);
  LinuxGif_val(animation_v)->animation = animation;
  CAMLreturn(caml_alloc_some(animation_v));
#else
  CAMLreturn(Val_none);
#endif
}

CAMLprim value logseq_native_gif_frame(value animation_v, value index_v,
                                     value width_v, value height_v) {
  CAMLparam4(animation_v, index_v, width_v, height_v);
#if defined(__APPLE__)
  CAMLlocal3(result_v, pixels_v, delay_v);
  CGImageSourceRef source = GifSource_val(animation_v);
  if (!source) caml_invalid_argument("Animated GIF decoder is closed");
  size_t index = Long_val(index_v), width = Long_val(width_v), height = Long_val(height_v);
  caml_enter_blocking_section();
  CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, index, NULL);
  double delay = logseq_gif_property(properties, kCGImagePropertyGIFUnclampedDelayTime,
    logseq_gif_property(properties, kCGImagePropertyGIFDelayTime, 0));
  if (properties) CFRelease(properties);
  CFDictionaryRef options = CFDictionaryCreate(NULL,
    (const void *[]){kCGImageSourceShouldCache}, (const void *[]){kCFBooleanFalse}, 1,
    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CGImageRef image = options ? CGImageSourceCreateImageAtIndex(source, index, options) : NULL;
  if (options) CFRelease(options);
  /* ImageIO decodes partial GIF frames onto the full logical canvas. */
  CGContextRef context = image && CGImageGetWidth(image) == width && CGImageGetHeight(image) == height
    ? logseq_srgb_bitmap(width, height) : NULL;
  if (context) {
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
  }
  if (image) CGImageRelease(image);
  caml_leave_blocking_section();
  if (!context) caml_failwith("Cannot decode animated GIF frame");
  pixels_v = caml_alloc_initialized_string(width * height * 4, CGBitmapContextGetData(context));
  CGContextRelease(context);
  delay_v = caml_copy_double(delay);
  result_v = caml_alloc_tuple(2);
  Store_field(result_v, 0, pixels_v);
  Store_field(result_v, 1, delay_v);
  CAMLreturn(result_v);
#elif defined(__linux__)
  CAMLlocal3(result_v, pixels_v, delay_v);
  LogseqLinuxGif *gif = LinuxGif_val(animation_v);
  if (!gif->animation) caml_invalid_argument("Animated GIF decoder is closed");
  int width = Int_val(width_v), height = Int_val(height_v);
  bool restart = Long_val(index_v) == 0;
  void *animation = gif->animation, *iter = gif->iter;
  long elapsed_ms = gif->elapsed_ms;
  uint8_t *pixels = NULL;
  int delay = -1, stride = 0;
  caml_enter_blocking_section();
  if (restart) {
    if (iter) logseq_gif.unref(iter);
    iter = logseq_gif.iter(animation, &(LogseqGifTime){0, 0});
    elapsed_ms = 0;
  } else if (iter) {
    LogseqGifTime time = {elapsed_ms / 1000, (elapsed_ms % 1000) * 1000};
    logseq_gif.advance(iter, &time);
  }
  void *pixbuf = iter ? logseq_gif.pixbuf(iter) : NULL;
  if (pixbuf && logseq_gif.width(pixbuf) == width &&
      logseq_gif.height(pixbuf) == height && logseq_gif.channels(pixbuf) == 4) {
    pixels = logseq_gif.pixels(pixbuf);
    stride = logseq_gif.stride(pixbuf);
    delay = logseq_gif.delay(iter);
  }
  caml_leave_blocking_section();
  gif = LinuxGif_val(animation_v);
  gif->iter = iter;
  if (!pixels || stride < width * 4 || delay <= 0)
    caml_failwith("Cannot decode animated GIF frame");
  gif->elapsed_ms = elapsed_ms + delay;
  size_t row_size = (size_t)width * 4;
  pixels_v = caml_alloc_string(row_size * height);
  for (int y = 0; y < height; y++)
    memcpy(Bytes_val(pixels_v) + (size_t)y * row_size, pixels + (size_t)y * stride, row_size);
  delay_v = caml_copy_double(delay / 1000.0);
  result_v = caml_alloc_tuple(2);
  Store_field(result_v, 0, pixels_v);
  Store_field(result_v, 1, delay_v);
  CAMLreturn(result_v);
#else
  caml_failwith("Animated GIF is not supported on this host");
#endif
}

CAMLprim value logseq_native_gif_close(value animation_v) {
#if defined(__APPLE__)
  logseq_free_gif_animation(animation_v);
#elif defined(__linux__)
  logseq_free_linux_gif(animation_v);
#else
  (void)animation_v;
#endif
  return Val_unit;
}

/* Still image I/O owns its input and decoding objects entirely within the
   worker call. Only a tightly packed, top-left RGBA bitmap crosses into OCaml. */
CAMLprim value logseq_native_decode_platform(value encoded_v, value limit_v) {
  CAMLparam2(encoded_v, limit_v);
  CAMLlocal2(pixels_v, result_v);
#if defined(__APPLE__)
  intnat limit = Long_val(limit_v);
  int64_t natural_width = 0, natural_height = 0;
  CFDataRef data = CFDataCreate(kCFAllocatorDefault,
      (const UInt8 *)Bytes_val(encoded_v), caml_string_length(encoded_v));
  if (!data) caml_raise_out_of_memory();
  CGImageSourceRef source = NULL;
  CFDictionaryRef properties = NULL;
  CGImageRef image = NULL;
  CGColorSpaceRef color = NULL;
  CGContextRef context = NULL;
  unsigned char *pixels = NULL;
  size_t width = 0, height = 0, size = 0;
  const char *error = NULL;
  int out_of_memory = 0;
  caml_enter_blocking_section();
  do {
    source = CGImageSourceCreateWithData(data, NULL);
    if (!source || CGImageSourceGetStatus(source) != kCGImageStatusComplete) {
      error = "Incomplete or malformed image"; break;
    }
    size_t image_index = CGImageSourceGetPrimaryImageIndex(source);
    properties = CGImageSourceCopyPropertiesAtIndex(source, image_index, NULL);
    if (!properties) { error = "Missing image dimensions"; break; }
    CFTypeRef property_width = CFDictionaryGetValue(properties, kCGImagePropertyPixelWidth);
    CFTypeRef property_height = CFDictionaryGetValue(properties, kCGImagePropertyPixelHeight);
    int64_t original_width = 0, original_height = 0;
    if (!property_width || !property_height ||
        CFGetTypeID(property_width) != CFNumberGetTypeID() ||
        CFGetTypeID(property_height) != CFNumberGetTypeID() ||
        !CFNumberGetValue(property_width, kCFNumberSInt64Type, &original_width) ||
        !CFNumberGetValue(property_height, kCFNumberSInt64Type, &original_height) ||
        original_width <= 0 || original_height <= 0) {
      error = "Invalid image dimensions"; break;
    }
    int64_t maximum_dimension = original_width > original_height ? original_width : original_height;
    int orientation = 1;
    CFNumberRef exif = CFDictionaryGetValue(properties, kCGImagePropertyOrientation);
    if (exif && CFGetTypeID(exif) == CFNumberGetTypeID())
      CFNumberGetValue(exif, kCFNumberIntType, &orientation);
    int swap = orientation >= 5 && orientation <= 8;
    natural_width = swap ? original_height : original_width;
    natural_height = swap ? original_width : original_height;
    if (limit > 0 && maximum_dimension > limit) maximum_dimension = limit;
    if (maximum_dimension > 16384) maximum_dimension = 16384;
    image = logseq_imageio_thumbnail(source, image_index, maximum_dimension);
    if (!image) { error = "Cannot decode image"; break; }
    width = CGImageGetWidth(image); height = CGImageGetHeight(image);
    if (!width || !height || width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4) ||
        width > Max_long || height > Max_long) {
      error = "Image bitmap dimensions overflow"; break;
    }
    size = width * height * 4;
    if (size > Max_long) { error = "Image bitmap size overflow"; break; }
    pixels = calloc(1, size);
    if (!pixels) { out_of_memory = 1; break; }
    color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!color) { error = "Cannot create image color space"; break; }
    context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, color,
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!context) { error = "Cannot create image bitmap context"; break; }
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
  } while (0);
  if (context) CGContextRelease(context);
  if (color) CGColorSpaceRelease(color);
  if (image) CGImageRelease(image);
  if (properties) CFRelease(properties);
  if (source) CFRelease(source);
  CFRelease(data);
  caml_leave_blocking_section();
  if (out_of_memory || error) {
    free(pixels);
    if (out_of_memory) caml_raise_out_of_memory();
    caml_failwith(error);
  }
  pixels_v = caml_alloc_initialized_string(size, (const char *)pixels);
  free(pixels);
  result_v = caml_alloc_tuple(5);
  Store_field(result_v, 0, Val_long(width));
  Store_field(result_v, 1, Val_long(height));
  Store_field(result_v, 2, pixels_v);
  Store_field(result_v, 3, Val_long(natural_width));
  Store_field(result_v, 4, Val_long(natural_height));
  CAMLreturn(result_v);
#elif defined(__linux__)
  unsigned char *pixels = NULL;
  size_t width = 0, height = 0, size = 0;
  size_t encoded_length = caml_string_length(encoded_v);
  unsigned char *encoded = malloc(encoded_length ? encoded_length : 1);
  if (!encoded) caml_raise_out_of_memory();
  memcpy(encoded, Bytes_val(encoded_v), encoded_length);
  char error[JMSG_LENGTH_MAX];
  error[0] = '\0';
  caml_enter_blocking_section();
  int status = logseq_decode_platform_linux(
    encoded, encoded_length,
    &pixels, &width, &height, &size, error, sizeof(error));
  caml_leave_blocking_section();
  free(encoded);
  if (status != 0) caml_failwith(error[0] ? error : "Cannot decode image");
  pixels_v = caml_alloc_initialized_string(size, (const char *)pixels);
  free(pixels);
  result_v = caml_alloc_tuple(5);
  Store_field(result_v, 0, Val_long(width));
  Store_field(result_v, 1, Val_long(height));
  Store_field(result_v, 2, pixels_v);
  Store_field(result_v, 3, Val_long(width));
  Store_field(result_v, 4, Val_long(height));
  CAMLreturn(result_v);
#elif defined(_WIN32)
  size_t encoded_length = caml_string_length(encoded_v);
  if (!encoded_length || encoded_length > UINT32_MAX) caml_failwith("Invalid encoded image size");
  BYTE *encoded = malloc(encoded_length);
  if (!encoded) caml_raise_out_of_memory();
  memcpy(encoded, Bytes_val(encoded_v), encoded_length);
  BYTE *pixels = NULL;
  UINT width = 0, height = 0, size = 0;
  caml_enter_blocking_section();
  HRESULT status = logseq_decode_wic(encoded, (DWORD)encoded_length, &pixels,
                                    &width, &height, &size);
  caml_leave_blocking_section();
  free(encoded);
  if (FAILED(status)) {
    free(pixels);
    if (status == E_OUTOFMEMORY) caml_raise_out_of_memory();
    char error[72];
    snprintf(error, sizeof error, "Windows Imaging Component decode failed (0x%08lx)",
             (unsigned long)status);
    caml_failwith(error);
  }
  pixels_v = caml_alloc_initialized_string(size, (const char *)pixels);
  free(pixels);
  result_v = caml_alloc_tuple(5);
  Store_field(result_v, 0, Val_long(width));
  Store_field(result_v, 1, Val_long(height));
  Store_field(result_v, 2, pixels_v);
  Store_field(result_v, 3, Val_long(width));
  Store_field(result_v, 4, Val_long(height));
  CAMLreturn(result_v);
#else
  caml_failwith("Platform image decoding is unsupported on this platform");
#endif
}

/* Pictures of moving panes: premultiplied RGBA, tightly packed. */
CAMLprim value logseq_native_halve_image(value source_v, value w_v, value h_v) {
  CAMLparam1(source_v);
  CAMLlocal1(result);
  const long w = Long_val(w_v), h = Long_val(h_v), hw = w / 2, hh = h / 2;
  if (hw <= 0 || hh <= 0 || caml_string_length(source_v) < (size_t)(w * h * 4))
    caml_invalid_argument("Cannot halve this image");
  result = caml_alloc_string(hw * hh * 4);
  const unsigned char *source = Bytes_val(source_v);
  unsigned char *out = Bytes_val(result);
  for (long y = 0; y < hh; y++) {
    const unsigned char *a = source + 2 * y * w * 4, *b = a + w * 4;
    for (long x = 0; x < hw * 4; x++) {
      long i = (x / 4) * 8 + x % 4;
      *out++ = (unsigned char)((a[i] + a[i + 4] + b[i] + b[i + 4] + 2) >> 2);
    }
  }
  CAMLreturn(result);
}

/* Bilinear affine copy. Pixels outside the source are transparent, which
   also smooths the edges. */
CAMLprim value logseq_native_warp_image(value target_v, value source_v, value matrix_v) {
  CAMLparam3(target_v, source_v, matrix_v);
  const long tw = Long_val(Field(target_v, 1)), th = Long_val(Field(target_v, 2));
  const long sw = Long_val(Field(source_v, 1)), sh = Long_val(Field(source_v, 2));
  if (caml_string_length(Field(target_v, 0)) < (size_t)(tw * th * 4)
      || caml_string_length(Field(source_v, 0)) < (size_t)(sw * sh * 4)
      || Wosize_val(matrix_v) < 6 * Double_wosize)
    caml_invalid_argument("Cannot copy this image");
  unsigned char *target = Bytes_val(Field(target_v, 0));
  const uint32_t *source = (const uint32_t *)Bytes_val(Field(source_v, 0));
  const double a = Double_field(matrix_v, 0), b = Double_field(matrix_v, 1), c = Double_field(matrix_v, 2);
  const double d = Double_field(matrix_v, 3), e = Double_field(matrix_v, 4), f = Double_field(matrix_v, 5);
  for (long y = 0; y < th; y++) {
    uint32_t *row = (uint32_t *)(target + y * tw * 4);
    double u = (a * 0.5 + b * (y + 0.5) + c - 0.5) * 256., v = (d * 0.5 + e * (y + 0.5) + f - 0.5) * 256.;
    const double du = a * 256., dv = d * 256.;
    for (long x = 0; x < tw; x++, u += du, v += dv) {
      if (u < -256. || v < -256. || u >= sw * 256. || v >= sh * 256.) { row[x] = 0; continue; }
      const long iu = (long)(u + 256.) - 256, iv = (long)(v + 256.) - 256;
      const long sx = iu >> 8, sy = iv >> 8;
      const uint32_t fx = iu & 255, fy = iv & 255;
      const bool left = sx >= 0, right = sx + 1 < sw, top = sy >= 0, bottom = sy + 1 < sh;
      const uint32_t p00 = left && top ? source[sy * sw + sx] : 0;
      const uint32_t p10 = right && top ? source[sy * sw + sx + 1] : 0;
      const uint32_t p01 = left && bottom ? source[(sy + 1) * sw + sx] : 0;
      const uint32_t p11 = right && bottom ? source[(sy + 1) * sw + sx + 1] : 0;
      /* Two channels at a time. */
#define MIX(p, q, t) (((p) * (256 - (t)) + (q) * (t)) >> 8)
      const uint32_t even = 0x00ff00ff;
      const uint32_t t0 = MIX(p00 & even, p10 & even, fx) & even;
      const uint32_t t1 = MIX((p00 >> 8) & even, (p10 >> 8) & even, fx) & even;
      const uint32_t b0 = MIX(p01 & even, p11 & even, fx) & even;
      const uint32_t b1 = MIX((p01 >> 8) & even, (p11 >> 8) & even, fx) & even;
      row[x] = (MIX(t0, b0, fy) & even) | ((MIX(t1, b1, fy) & even) << 8);
#undef MIX
    }
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_webview_press_point(value id_v) {
  CAMLparam1(id_v);
  CAMLlocal1(point);
#if defined(__APPLE__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id_v));
  LogseqWindowState *state = logseq_get_window_data(window, logseq_window_key);
  point = caml_alloc_tuple(2);
  Store_field(point, 0, caml_copy_double(state->webview_x));
  Store_field(point, 1, caml_copy_double(state->webview_y));
  CAMLreturn(point);
#else
  caml_failwith("WebKit press requires a Cocoa window");
#endif
}
