#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>

#ifdef __APPLE__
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
static char pendingDrop, windowKey;
extern bool logseq_notify_pane_drop(int windowID);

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
    NSMutableArray *queue = objc_getAssociatedObject(window, &pendingDrop);
    if (!queue) {
        queue = [NSMutableArray array];
        objc_setAssociatedObject(window, &pendingDrop, queue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [queue addObject:@[[NSValue valueWithPoint:location], image ?: text, source.string ?: @""]];
    if (logseq_notify_pane_drop([objc_getAssociatedObject(window, &windowKey) intValue])) return YES;
    [queue removeLastObject];
    return NO;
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
        drop.draggingSource = testWebView(window.contentView);
        if (!drop.draggingSource) return Val_false;
        BOOL externalText = Is_block(content) && Tag_val(content) == 2;
        if (externalText) drop.draggingSource = nil;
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

CAMLprim value logseq_take_pane_drop(value windowID) {
    CAMLparam1(windowID);
    CAMLlocal1(result);
#ifdef __APPLE__
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)logseq_pane_window(Int_val(windowID));
        NSMutableArray *queue = objc_getAssociatedObject(window, &pendingDrop);
        NSArray *drop = queue.firstObject;
        if (!drop) CAMLreturn(Val_none);
        [queue removeObjectAtIndex:0];
        NSPoint point = [drop[0] pointValue];
        BOOL image = [drop[1] isKindOfClass:NSData.class];
        NSData *data = image ? drop[1] : [drop[1] dataUsingEncoding:NSUTF8StringEncoding];
        result = caml_alloc_tuple(5);
        Store_field(result, 0, caml_copy_double(point.x));
        Store_field(result, 1, caml_copy_double(point.y));
        Store_field(result, 2, Val_bool(image));
        Store_field(result, 3, caml_alloc_initialized_string(data.length, data.bytes));
        Store_field(result, 4, caml_copy_string([drop[2] UTF8String]));
        CAMLreturn(caml_alloc_some(result));
    }
#else
    CAMLreturn(Val_none);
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
