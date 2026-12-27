#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/fail.h>

#ifdef __APPLE__
#import <WebKit/WebKit.h>

/* Only the lifetime test requests a weak census of the native views. */
static NSHashTable<WKWebView *> *observedViews;

CAMLprim value logseq_webview_live_count(value unit) {
  if (!observedViews) observedViews = [NSHashTable weakObjectsHashTable];
  @autoreleasepool {
    return Val_int(observedViews.allObjects.count);
  }
}

/* The top document cannot inspect a cross-origin iframe. Ask WebKit about
   playback across the entire page without waiting on the content process. */
@interface LogseqPlaybackCheck : NSObject <WKScriptMessageHandler>
@property(nonatomic, weak) WKWebView *view;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) BOOL pending;
@property(nonatomic) BOOL videoPlaying;
@property(nonatomic) NSInteger videoEvent;
@property(nonatomic) BOOL idle;
@property(nonatomic) NSTimeInterval nextCheck;
@end

@implementation LogseqPlaybackCheck
/* An isolated world observes child frames too, without exposing playback
   control to page scripts. Dispatch only transitions to the SDL loop. */
- (void)observeVideo {
  WKUserContentController *scripts = self.view.configuration.userContentController;
  WKContentWorld *world = WKContentWorld.defaultClientWorld;
  [scripts addScriptMessageHandler:self contentWorld:world name:@"logseqVideo"];
  NSString *source =
    @"let active;"
     "document.addEventListener('play', e => {"
       "if (!(e.target instanceof HTMLVideoElement)) return;"
       "if (active && active !== e.target) active.pause();"
       "active = e.target;"
       "webkit.messageHandlers.logseqVideo.postMessage(true);"
     "}, true);"
     "document.addEventListener('pause', e => {"
       "if (e.target !== active || !active.paused) return;"
       "active = null;"
       "webkit.messageHandlers.logseqVideo.postMessage(false);"
     "}, true);";
  [scripts addUserScript:[[WKUserScript alloc] initWithSource:source
      injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO
      inContentWorld:world]];
}
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message {
  static NSInteger order;
  _videoPlaying = [message.body boolValue];
  _videoEvent = _videoPlaying ? ++order : -1;
  [self cancel];
}
- (BOOL)canRelease {
  if (_idle || !_view) return YES;
  if (_pending || NSProcessInfo.processInfo.systemUptime < _nextCheck) return NO;
  _pending = YES;
  NSUInteger generation = _generation;
  __weak LogseqPlaybackCheck *weakSelf = self;
  void (^reply)(WKMediaPlaybackState) = ^(WKMediaPlaybackState state) {
    LogseqPlaybackCheck *check = weakSelf;
    if (!check || check.generation != generation) return;
    check.pending = NO;
    check.idle = state == WKMediaPlaybackStateNone || state == WKMediaPlaybackStatePaused;
    check.nextCheck = NSProcessInfo.processInfo.systemUptime + 0.5;
  };
  if (@available(macOS 12.0, *)) {
    [_view requestMediaPlaybackStateWithCompletionHandler:reply];
  } else if (@available(macOS 11.3, *)) {
    [_view requestMediaPlaybackState:reply];
  } else {
    _pending = NO;
    return !_videoPlaying;
  }
  return NO;
}
- (void)cancel {
  _generation++;
  _pending = NO;
  _idle = NO;
  _nextCheck = 0;
}
@end

static WKWebView *newlyAttachedWebView(value host) {
  /* LUI synchronously appends a clip containing the new WKWebView. Bind it
     once, before the next view can be created or the player goes fullscreen. */
  NSWindow *window = (__bridge NSWindow *)(void *)Nativeint_val(host);
  NSView *clip = window.contentView.subviews.lastObject;
  NSView *view = clip.subviews.firstObject;
  if (![view isKindOfClass:WKWebView.class])
    caml_failwith("Expected a newly attached WKWebView");
  return (WKWebView *)view;
}

/* WebKit moves to the adjacent AppKit key view only when traversal
   leaves the document. The toolbar itself is drawn by the host. */
@interface LogseqBrowserToolbar : NSView
@property(nonatomic) BOOL backward;
@property(nonatomic, weak) WKWebView *web;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) BOOL presented;
@end

@implementation LogseqBrowserToolbar
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder {
  self.backward = self.window.keyViewSelectionDirection == NSSelectingPrevious;
  return YES;
}
@end
#endif

CAMLprim value logseq_browser_toolbar(value host) {
#ifdef __APPLE__
  WKWebView *web = newlyAttachedWebView(host);
  LogseqBrowserToolbar *toolbar = [[LogseqBrowserToolbar alloc] initWithFrame:NSZeroRect];
  [web.superview addSubview:toolbar];
  toolbar.nextKeyView = web;
  web.nextKeyView = toolbar;
  toolbar.web = web;
  toolbar.superview.layer.opacity = 0;
  return caml_copy_nativeint((intnat)CFBridgingRetain(toolbar));
#else
  caml_failwith("WKWebView is only available on macOS");
#endif
}

#ifdef __APPLE__
static LogseqBrowserToolbar *browserToolbar(value token) {
  return (__bridge LogseqBrowserToolbar *)(void *)Nativeint_val(token);
}
#endif

CAMLprim value logseq_browser_toolbar_direction(value token) {
#ifdef __APPLE__
  LogseqBrowserToolbar *toolbar = browserToolbar(token);
  if (toolbar.window.firstResponder == toolbar)
    return Val_int(toolbar.backward ? -1 : 1);
#endif
  return Val_int(0);
}

CAMLprim value logseq_browser_present(value token) {
#ifdef __APPLE__
  LogseqBrowserToolbar *toolbar = browserToolbar(token);
  if (toolbar.presented) return Val_unit;
  NSUInteger generation = ++toolbar.generation;
  /* A hidden WKWebView suspends animation frames. Keep its clip transparent
     while WebKit paints the first document, including streaming responses. */
  [toolbar.web callAsyncJavaScript:
      @"return new Promise(resolve => {"
       "  const ready = () => {"
       "    if (document.readyState === 'loading' && !document.body?.firstChild) return;"
       "    observer.disconnect();"
       "    document.removeEventListener('DOMContentLoaded', ready);"
       "    requestAnimationFrame(() => requestAnimationFrame(() => resolve(true)));"
       "  };"
       "  const observer = new MutationObserver(ready);"
       "  observer.observe(document, {childList:true, subtree:true});"
       "  document.addEventListener('DOMContentLoaded', ready);"
       "  ready();"
       "});"
    arguments:@{} inFrame:nil inContentWorld:WKContentWorld.defaultClientWorld
    completionHandler:^(id result, NSError *error) {
      if (toolbar.generation != generation) return;
      toolbar.superview.layer.opacity = 1;
      toolbar.presented = YES;
    }];
#endif
  return Val_unit;
}

CAMLprim value logseq_browser_presented(value token) {
#ifdef __APPLE__
  return Val_bool(browserToolbar(token).presented);
#else
  return Val_false;
#endif
}

CAMLprim value logseq_webview_track(value host) {
#ifdef __APPLE__
  LogseqPlaybackCheck *check = [LogseqPlaybackCheck new];
  check.view = newlyAttachedWebView(host);
  [observedViews addObject:check.view];
  [check observeVideo];
  return caml_copy_nativeint((intnat)CFBridgingRetain(check));
#else
  caml_failwith("WKWebView is only available on macOS");
#endif
}

CAMLprim value logseq_webview_idle(value token) {
#ifdef __APPLE__
  LogseqPlaybackCheck *check = (__bridge LogseqPlaybackCheck *)(void *)Nativeint_val(token);
  return Val_bool([check canRelease]);
#else
  return Val_false;
#endif
}

CAMLprim value logseq_webview_cancel(value token) {
#ifdef __APPLE__
  LogseqPlaybackCheck *check = (__bridge LogseqPlaybackCheck *)(void *)Nativeint_val(token);
  [check cancel];
#endif
  return Val_unit;
}

CAMLprim value logseq_webview_untrack(value token) {
#ifdef __APPLE__
  CFBridgingRelease((void *)Nativeint_val(token));
#endif
  return Val_unit;
}

CAMLprim value logseq_webview_video_event(value token) {
#ifdef __APPLE__
  LogseqPlaybackCheck *check = (__bridge LogseqPlaybackCheck *)(void *)Nativeint_val(token);
  NSInteger event = check.videoEvent;
  check.videoEvent = 0;
  return Val_int(event);
#else
  return Val_int(0);
#endif
}

CAMLprim value logseq_webview_pause(value token) {
#ifdef __APPLE__
  LogseqPlaybackCheck *check = (__bridge LogseqPlaybackCheck *)(void *)Nativeint_val(token);
  if (@available(macOS 12.0, *)) {
    [check.view pauseAllMediaPlaybackWithCompletionHandler:nil];
  } else if (@available(macOS 11.3, *)) {
    [check.view pauseAllMediaPlayback:nil];
  }
#endif
  return Val_unit;
}
