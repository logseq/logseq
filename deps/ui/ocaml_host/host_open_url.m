#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

#ifdef __APPLE__
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

// AppKit can deliver Get URL during SDL's wait with the OCaml runtime
// unlocked. Keep delivery and consumption on the main thread.
static NSMutableArray<NSString *> *pendingURLs;

@interface LogseqURLHandler : NSObject
@end

@implementation LogseqURLHandler
+ (void)openURL:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    NSString *url = [event paramDescriptorForKeyword:keyDirectObject].stringValue;
    if (url) [pendingURLs addObject:url];
}
@end
#endif

CAMLprim value logseq_install_url_handler(value unit) {
#ifdef __APPLE__
    pendingURLs = [NSMutableArray array];
    [[NSAppleEventManager sharedAppleEventManager]
        setEventHandler:LogseqURLHandler.class andSelector:@selector(openURL:withReplyEvent:)
        forEventClass:kInternetEventClass andEventID:kAEGetURL];
#endif
    return Val_unit;
}

CAMLprim value logseq_url_pending(value unit) {
#ifdef __APPLE__
    return Val_bool(pendingURLs.count > 0);
#else
    return Val_false;
#endif
}

CAMLprim value logseq_take_url(value unit) {
#ifdef __APPLE__
    NSString *url = pendingURLs.firstObject;
    [pendingURLs removeObjectAtIndex:0];
    return caml_copy_string(url.UTF8String);
#else
    caml_failwith("Get URL events require macOS");
#endif
}
