#include "sqlite3.h"
#include "sqlite-vec.h"

int logseq_sqlite_vec_core_init(const char *unused) {
  (void)unused;
  return sqlite3_auto_extension((void (*)(void))sqlite3_vec_init);
}
