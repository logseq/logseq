#include <caml/mlvalues.h>
#include <caml/fail.h>

#ifdef __APPLE__
#include <fcntl.h>
#include <sys/socket.h>
#endif

/* Darwin can deliver SIGPIPE to a different thread. Keep protection local
   to the write descriptor instead of changing application signal handlers. */
CAMLprim value logseq_channel_prepare_write(value fd, value socket) {
#ifdef __APPLE__
  int enabled = 1;
  int result = Bool_val(socket)
    ? setsockopt(Int_val(fd), SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled))
    : fcntl(Int_val(fd), F_SETNOSIGPIPE, enabled);
  if (result == -1) caml_failwith("Cannot configure local channel");
  return Val_true;
#else
  (void)fd;
  (void)socket;
  return Val_false;
#endif
}
