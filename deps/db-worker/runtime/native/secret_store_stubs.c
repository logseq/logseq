/* Linux Secret Service credential access for the native worker.

   libsecret is dlopened so CLI installations without a secret service can
   still run and fall back to the worker's kv store. Other platforms report
   unsupported here; the OCaml caller then uses the same kv fallback. */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__linux__)
#include <dlfcn.h>
#include <pthread.h>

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
  void *(*collection_for_alias)(void *, const char *, int32_t, void *, void **);
  int (*collection_get_locked)(void *);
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
#define LOGSEQ_SECRET_COLLECTION_NONE 0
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
  logseq_secret.collection_for_alias =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_collection_for_alias_sync", &ok);
  logseq_secret.collection_get_locked =
    logseq_secret_symbol(logseq_secret.libsecret, "secret_collection_get_locked", &ok);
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

static int logseq_secret_default_collection_locked(void *service, int *locked) {
  void *error = NULL;
  void *collection = logseq_secret.collection_for_alias(service, "default",
    LOGSEQ_SECRET_COLLECTION_NONE, NULL, &error);
  if (!collection) {
    if (error) return logseq_secret_error_status(error);
    return 4;
  }
  *locked = logseq_secret.collection_get_locked(collection);
  logseq_secret.object_unref(collection);
  return 0;
}

static int logseq_secret_require_unlocked_default(void *service) {
  int locked = 0;
  int status = logseq_secret_default_collection_locked(service, &locked);
  if (status == 0 && locked) return 5;
  return status;
}

static int logseq_secret_write(const char *service_name, const char *account,
                               const unsigned char *input, size_t input_size,
                               int interactive) {
  int status = 0;
  void *service = logseq_secret_open_service(&status);
  if (!service) return status;
  if (!interactive) {
    status = logseq_secret_require_unlocked_default(service);
    if (status != 0) {
      logseq_secret.object_unref(service);
      return status;
    }
  }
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
  status = logseq_secret_require_unlocked_default(service);
  if (status != 0) {
    logseq_secret.object_unref(service);
    return status;
  }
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

static int logseq_secret_delete(const char *service_name, const char *account,
                                int interactive) {
  int status = 0;
  void *service = logseq_secret_open_service(&status);
  if (!service) return status;
  if (!interactive) {
    status = logseq_secret_require_unlocked_default(service);
    if (status != 0) {
      logseq_secret.object_unref(service);
      return status;
    }
  }
  void *attributes = logseq_secret_attributes(service_name, account);
  if (!attributes) {
    logseq_secret.object_unref(service);
    return 3;
  }
  void *error = NULL;
  logseq_glist *items = logseq_secret.service_search(service,
    logseq_secret.schema, attributes,
    interactive
      ? LOGSEQ_SECRET_SEARCH_ALL | LOGSEQ_SECRET_SEARCH_UNLOCK
      : LOGSEQ_SECRET_SEARCH_ALL,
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
  } else if (operation == 1) {
    result = logseq_secret_write(service, account, input, input_size, interactive);
  } else if (operation == 2) {
    result = logseq_secret_delete(service, account, interactive);
  }
  pthread_mutex_unlock(&logseq_secret_mutex);
  return result;
}
#endif

/* Result tags used by secret_store.ml: success, absent, OS error,
   unsupported, access needed for a silent read. */
CAMLprim value logseq_native_worker_credential(value operation_v, value service_v,
                                               value account_v, value input_v,
                                               value interactive_v) {
  CAMLparam5(operation_v, service_v, account_v, input_v, interactive_v);
  CAMLlocal4(result_v, option_v, text_v, some_v);
  int result = 4;
  option_v = Val_none;
#if defined(__linux__)
  int operation = Int_val(operation_v);
  if (operation < 0 || operation > 2)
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
