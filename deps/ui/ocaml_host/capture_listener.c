/* The shortcut must outlive the last document window. This process owns
   only the Carbon registration and a pipe to the on-demand editor. */
#include <Carbon/Carbon.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static const UInt32 signature = 0x4c535143;
static EventHotKeyRef binding;
static UInt32 generation;
static int chord, last_chord;
static bool held, reopen;
static char *host;
static int control = -1;

static void open_capture(void) {
  if (control >= 0) {
    if (write(control, "!", 1) < 0 && errno == EPIPE) reopen = true;
    return;
  }
  int fd[2];
  if (pipe(fd)) { perror("capture pipe"); return; }
  fcntl(fd[1], F_SETNOSIGPIPE, 1);
  char *args[] = {host, "--capture-parent-pipe", "--quick-capture", NULL};
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, fd[0], STDIN_FILENO);
  posix_spawn_file_actions_addclose(&actions, fd[0]);
  posix_spawn_file_actions_addclose(&actions, fd[1]);
  pid_t pid;
  int status = posix_spawn(&pid, host, &actions, NULL, args, environ);
  posix_spawn_file_actions_destroy(&actions);
  close(fd[0]);
  if (status) {
    close(fd[1]);
    fprintf(stderr, "Quick capture launch failed: %d\n", status);
    return;
  }
  control = fd[1];
  dispatch_source_t child = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC,
      pid, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
  dispatch_source_set_event_handler(child, ^{
    int result;
    while (waitpid(pid, &result, 0) < 0 && errno == EINTR) {}
    close(control);
    control = -1;
    dispatch_source_cancel(child);
    dispatch_release(child);
    if (reopen) { reopen = false; open_capture(); }
  });
  dispatch_resume(child);
}

static OSStatus pressed(EventHandlerCallRef next, EventRef event, void *context) {
  EventHotKeyID key;
  if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                        NULL, sizeof(key), NULL, &key) != noErr ||
      key.signature != signature || key.id != generation)
    return eventNotHandledErr;
  if (GetEventKind(event) == kEventHotKeyReleased) held = false;
  else if (!held) { held = true; open_capture(); }
  return noErr;
}

/* Positive requests encode the modifier mask and virtual key. Zero
   suspends the chord for recording. A negative request disables it. */
static OSStatus set_chord(int requested) {
  if (requested == chord) return noErr;
  EventHotKeyRef replacement = NULL;
  if (requested > 0) {
    int mask = requested >> 8;
    UInt32 modifiers = ((mask & 1) ? cmdKey : 0) | ((mask & 2) ? controlKey : 0) |
                       ((mask & 4) ? optionKey : 0) | ((mask & 8) ? shiftKey : 0);
    EventHotKeyID identifier = {signature, generation + 1};
    OSStatus status = RegisterEventHotKey(requested & 255, modifiers, identifier,
                                          GetApplicationEventTarget(), kEventHotKeyExclusive,
                                          &replacement);
    if (status != noErr) return status;
    last_chord = requested;
  }
  if (binding) UnregisterEventHotKey(binding);
  binding = replacement;
  chord = requested;
  generation++;
  held = false;
  return noErr;
}

static CFDataRef configure(CFMessagePortRef port, SInt32 request, CFDataRef data, void *info) {
  OSStatus status = set_chord(request);
  UInt8 ok = status == noErr;
  if (!ok && !binding && last_chord) set_chord(last_chord);
  if (request < 0) QuitEventLoop(GetMainEventLoop());
  if (!ok) return CFDataCreate(NULL, (const UInt8 *)&status, sizeof(status));
  return CFDataCreate(NULL, &ok, 1);
}

int main(int argc, char **argv) {
  if (argc != 3 && argc != 4) return 2;
  host = argv[2];
  ProcessSerialNumber self = {0, kCurrentProcess};
  TransformProcessType(&self, kProcessTransformToBackgroundApplication);
  CFStringRef name = CFStringCreateWithCString(NULL, argv[1], kCFStringEncodingUTF8);
  CFMessagePortRef port = CFMessagePortCreateLocal(NULL, name, configure, NULL, NULL);
  CFRelease(name);
  if (!port) return 1;
  CFRunLoopSourceRef source = CFMessagePortCreateRunLoopSource(NULL, port, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
  const EventTypeSpec events[] = {
    {kEventClassKeyboard, kEventHotKeyPressed},
    {kEventClassKeyboard, kEventHotKeyReleased}
  };
  if (InstallApplicationEventHandler(pressed, 2, events, NULL, NULL) != noErr) return 1;
  if (argc == 4) {
    FILE *file = fopen(argv[3], "r");
    int saved;
    if (!file) return 1;
    bool valid = fscanf(file, "%d", &saved) == 1 && saved > 0 && saved < 4096 &&
                 ((saved >> 8) & 7) != 0 && (saved & 255) < 128;
    fclose(file);
    if (!valid) return 2;
    if (set_chord(saved) != noErr) fprintf(stderr, "Quick Capture shortcut is unavailable\n");
  }
  while (chord >= 0) {
    EventRef event;
    OSStatus status = ReceiveNextEvent(0, NULL, kEventDurationForever, true, &event);
    if (status == eventLoopQuitErr) break;
    if (status != noErr) return 1;
    SendEventToEventTarget(event, GetEventDispatcherTarget());
    ReleaseEvent(event);
  }
  return 0;
}
