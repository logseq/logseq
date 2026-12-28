#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>

#ifdef __APPLE__
#include <caml/callback.h>
#include <caml/domain_state.h>
#include <caml/printexc.h>
#include <caml/threads.h>
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

/* WebKit's native drag contains the original text or image. SDL flattens
   a text drop to separate lines and loses both images and provenance. */
static WKWebView *webViewFor(id source) {
    if (![source isKindOfClass:NSView.class]) return nil;
    for (NSView *view = source; view; view = view.superview) {
        if ([view isKindOfClass:WKWebView.class]) return (WKWebView *)view;
    }
    return nil;
}

static NSData *dragImage(NSPasteboard *board) {
    NSPasteboardType type = [board availableTypeFromArray:
        @[NSPasteboardTypePNG, NSPasteboardTypeTIFF, @"public.jpeg"]];
    if (!type) return nil;
    NSData *data = [board dataForType:type];
    if (!data.length || data.length > 64 * 1024 * 1024) return nil;
    NSBitmapImageRep *image = [NSBitmapImageRep imageRepWithData:data];
    if (!image || (double)image.pixelsWide * image.pixelsHigh > 64000000) return nil;
    return [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

static IMP originalDrop;
static char windowKey;

static BOOL deliverDrop(int windowID, NSPoint point, BOOL image, NSData *data, NSString *source) {
    CAMLparam0();
    CAMLlocal2(drop, result);
    const value *callback = caml_named_value("logseq_pane_drop");
    if (!callback) CAMLreturnT(BOOL, NO);
    drop = caml_alloc_tuple(6);
    Store_field(drop, 0, Val_int(windowID));
    Store_field(drop, 1, caml_copy_double(point.x));
    Store_field(drop, 2, caml_copy_double(point.y));
    Store_field(drop, 3, Val_bool(image));
    Store_field(drop, 4, caml_alloc_initialized_string(data.length, data.bytes));
    Store_field(drop, 5, caml_copy_string(source.UTF8String));
    result = caml_callback_exn(*callback, drop);
    if (Is_exception_result(result)) {
        char *message = caml_format_exception(Extract_exception(result));
        fprintf(stderr, "Native pane drop failed: %s\n", message);
        caml_stat_free(message);
        CAMLreturnT(BOOL, NO);
    }
    CAMLreturnT(BOOL, Bool_val(result));
}

static BOOL performDrop(NSWindow *window, SEL selector, id<NSDraggingInfo> sender) {
    WKWebView *view = webViewFor(sender.draggingSource);
    NSPasteboard *board = sender.draggingPasteboard;
    // AppKit supplies no source object for drags from another process.
    // Leave files and other local drag sources to SDL.
    if ((sender.draggingSource && view.window != window) ||
        (!view && [board.types containsObject:NSPasteboardTypeFileURL]))
        return ((BOOL (*)(id, SEL, id))originalDrop)(window, selector, sender);

    NSData *image = dragImage(board);
    NSString *text = image ? nil : [board stringForType:NSPasteboardTypeString];
    if (!image && !text.length) text = [board stringForType:NSPasteboardTypeURL];
    if (!image.length && !text.length) return NO;
    NSURLComponents *source = view.URL ? [NSURLComponents componentsWithURL:view.URL resolvingAgainstBaseURL:NO] : nil;
    source.user = nil;
    source.password = nil;
    NSPoint location = sender.draggingLocation;
    location.y = NSHeight(window.contentView.bounds) - location.y;
    NSData *data = image ?: [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return NO;
    // AppKit needs the destination's answer before the drag ends. SDL can
    // dispatch this callback while its event wait has released the runtime.
    bool acquire = Caml_state_opt == NULL;
    if (acquire) caml_acquire_runtime_system();
    BOOL accepted = deliverDrop([objc_getAssociatedObject(window, &windowKey) intValue],
                                location, image != nil, data, source.string ?: @"");
    if (acquire) caml_release_runtime_system();
    return accepted;
}

void logseq_install_pane_drop(void *ptr, int windowID, Class cls) {
    NSWindow *window = (__bridge NSWindow *)ptr;
    objc_setAssociatedObject(window, &windowKey, @(windowID), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!originalDrop) {
        SEL selector = @selector(performDragOperation:);
        Method method = class_getInstanceMethod(cls, selector);
        originalDrop = method_getImplementation(method);
        class_replaceMethod(cls, selector, (IMP)performDrop, method_getTypeEncoding(method));
    }
    [window registerForDraggedTypes:@[NSPasteboardTypeString, NSPasteboardTypeURL, NSPasteboardTypeFileURL,
        NSPasteboardTypePNG, NSPasteboardTypeTIFF, @"public.jpeg"]];
}

extern void *logseq_pane_window(int windowID);

/* Exercise AppKit drop delivery without touching the system clipboard. */
static WKWebView *testWebView(NSView *root) {
    if ([root isKindOfClass:WKWebView.class]) return (WKWebView *)root;
    for (NSView *child in root.subviews) {
        WKWebView *view = testWebView(child);
        if (view) return view;
    }
    return nil;
}

@interface LogseqTestDrop : NSObject
@property(nonatomic, strong) WKWebView *draggingSource;
@property(nonatomic, strong) NSPasteboard *draggingPasteboard;
@property(nonatomic) NSPoint draggingLocation;
@end
@implementation LogseqTestDrop
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy; }
@end
#endif

CAMLprim value logseq_native_test_webview_drop(value windowID, value x, value y, value content) {
#ifdef __APPLE__
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)logseq_pane_window(Int_val(windowID));
        LogseqTestDrop *drop = [LogseqTestDrop new];
        if (Is_long(content) || Tag_val(content) != 2) {
            drop.draggingSource = testWebView(window.contentView);
            if (!drop.draggingSource) return Val_false;
        }
        drop.draggingLocation = NSMakePoint(Double_val(x), NSHeight(window.contentView.bounds) - Double_val(y));
        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        drop.draggingPasteboard = board;
        NSPasteboardType type = Is_long(content) ? NSPasteboardTypeTIFF :
            Tag_val(content) == 1 ? NSPasteboardTypeURL : NSPasteboardTypeString;
        [board declareTypes:@[type] owner:nil];
        if (Is_block(content)) {
            [board setString:[NSString stringWithUTF8String:String_val(Field(content, 0))] forType:type];
        } else {
            NSBitmapImageRep *pixel = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                pixelsWide:1 pixelsHigh:1 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:4 bitsPerPixel:32];
            [pixel setColor:NSColor.redColor atX:0 y:0];
            [board setData:pixel.TIFFRepresentation forType:NSPasteboardTypeTIFF];
        }
        id<NSDraggingDestination> destination = (id<NSDraggingDestination>)window;
        id<NSDraggingInfo> info = (id<NSDraggingInfo>)drop;
        BOOL accepted = [destination draggingEntered:info] != NSDragOperationNone &&
            [destination draggingUpdated:info] != NSDragOperationNone &&
            [destination performDragOperation:info];
        [board releaseGlobally];
        return Val_bool(accepted);
    }
#else
    return Val_false;
#endif
}

CAMLprim value logseq_webview_edit(value windowID, value command) {
#ifdef __APPLE__
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)logseq_pane_window(Int_val(windowID));
        NSResponder *target = window.firstResponder;
        if (!webViewFor(target)) return Val_false;
        SEL action = sel_registerName(String_val(command));
        [target tryToPerform:action with:nil];
        return Val_true;
    }
#else
    return Val_false;
#endif
}
