#include <caml/mlvalues.h>

#if defined(__GLIBC__)
#include <malloc.h>
#endif

#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#include <stdio.h>
#else
#include <unistd.h>
#endif

#ifdef _WIN32
/* GUI-subsystem processes start without standard handles. The CRT reserves
   descriptors 0/1/2 even when their handles are invalid, while the OCaml
   runtime expects the Unix-style standard descriptors themselves to be valid. */
static void logseq_worker_standard_fix(int fd, DWORD standard) {
  if (GetStdHandle(standard) != NULL) return;
  int nul = _open("NUL", _O_RDWR);
  if (nul < 0) return;
  if (_dup2(nul, fd) == 0) {
    HANDLE handle = (HANDLE)_get_osfhandle(fd);
    if (handle && handle != INVALID_HANDLE_VALUE) SetStdHandle(standard, handle);
  }
  _close(nul);
}

static void logseq_worker_stream_fix(FILE *stream, const char *mode) {
  if (_fileno(stream) < 0) freopen("NUL", mode, stream);
}

__attribute__((constructor)) static void logseq_worker_stdio_init(void) {
  logseq_worker_standard_fix(0, STD_INPUT_HANDLE);
  logseq_worker_standard_fix(1, STD_OUTPUT_HANDLE);
  logseq_worker_standard_fix(2, STD_ERROR_HANDLE);
  logseq_worker_stream_fix(stdin, "r");
  logseq_worker_stream_fix(stdout, "w");
  logseq_worker_stream_fix(stderr, "w");
}
#endif

/* Unix.getpid on win32unix returns a duplicated self HANDLE value (a
   small slot number), not the OS process id. The lifecycle protocol
   compares pids against Node's child.pid / tasklist / OpenProcess, all
   of which use real OS pids. */
CAMLprim value caml_logseq_process_id(value unit)
{
#ifdef _WIN32
  return Val_int((intnat)GetCurrentProcessId());
#else
  return Val_int((intnat)getpid());
#endif
}

CAMLprim value logseq_macos_arm64(value unit)
{
#if defined(__APPLE__) && defined(__aarch64__)
  return Val_true;
#else
  return Val_false;
#endif
}

/* Native graph work runs on several short-lived socket threads. glibc
   gives those threads separate arenas and keeps their free memory mapped
   after allocation bursts; expose the platform trim hook so the worker can
   return that memory when the graph is idle. */
CAMLprim value caml_logseq_malloc_trim(value unit)
{
#if defined(__GLIBC__)
  return Val_bool(malloc_trim(0) != 0);
#else
  return Val_false;
#endif
}
