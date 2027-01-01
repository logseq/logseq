#include <caml/mlvalues.h>
#ifdef __APPLE__
#include <fcntl.h>
#endif

/* Darwin can deliver SIGPIPE outside the thread that wrote to the pipe. */
CAMLprim value herdr_protect_pipe(value fd) {
#ifdef __APPLE__
  return Val_bool(fcntl(Int_val(fd), F_SETNOSIGPIPE, 1) != -1);
#else
  (void)fd;
  return Val_true;
#endif
}
