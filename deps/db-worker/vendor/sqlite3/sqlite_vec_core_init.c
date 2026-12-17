#include "sqlite3.h"
#include "sqlite-vec.h"

#include <caml/fail.h>
#include <caml/mlvalues.h>

int logseq_sqlite_vec_core_init(const char *unused) {
  (void)unused;
  return sqlite3_auto_extension((void (*)(void))sqlite3_vec_init);
}

/* Explicitly referencing this entry point pulls the vendored sqlite-vec
   objects into executables whose other sqlite references may already have
   been satisfied by a system sqlite shared library. Registering an auto
   extension twice is a documented no-op. */
CAMLprim value logseq_sqlite_vec_register(value unit) {
  int rc;
  (void)unit;
  rc = logseq_sqlite_vec_core_init(0);
  if (rc != SQLITE_OK)
    caml_failwith("sqlite-vec auto-extension registration failed");
  return Val_unit;
}
