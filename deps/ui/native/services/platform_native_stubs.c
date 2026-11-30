#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

#ifdef _WIN32
#include <windows.h>
#endif

#if defined(__linux__) || defined(__APPLE__)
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
#if defined(__linux__) || defined(__APPLE__)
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
