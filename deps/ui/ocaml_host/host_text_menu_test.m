#import <AppKit/AppKit.h>
#include <assert.h>

extern void logseq_popup_text_menu(void *, double, double, CFStringRef, void **);

int main(void) {
  @autoreleasepool {
    [NSApplication sharedApplication];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 250)
      styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    NSResponder *previous = window.firstResponder;
    NSString *sample = @"hey 中文😀";
    __block int tracked = 0;
    NSArray *commands = @[@"Cut", @"Paste", @"Select All"];
    __attribute__((objc_precise_lifetime)) NSMutableArray *items = [NSMutableArray array];
    void *editItems[3];
    for (NSInteger i = 0; i < 3; ++i) {
      NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:commands[i] action:@selector(testEdit:)
                                             keyEquivalent:@""];
      item.tag = i + 1;
      [items addObject:item];
      editItems[i] = (__bridge void *)item;
    }
    NSNotificationCenter *notifications = NSNotificationCenter.defaultCenter;
    id observer = [notifications addObserverForName:NSMenuDidBeginTrackingNotification
      object:nil queue:nil usingBlock:^(NSNotification *note) {
        NSMenu *menu = note.object;
        NSTextView *text = (NSTextView *)window.firstResponder;
        assert([text isKindOfClass:NSTextView.class]);
        assert(!text.editable);
        NSInteger index = [menu indexOfItemWithTarget:nil andAction:@selector(copy:)];
        assert(index >= 0);
        assert([menu indexOfItemWithTarget:nil andAction:@selector(cut:)] == -1);
        assert([menu indexOfItemWithTarget:nil andAction:@selector(paste:)] == -1);
        if (tracked == 0) {
          assert([menu indexOfItemWithTarget:nil andAction:@selector(testEdit:)] == -1);
        } else {
          assert([menu itemAtIndex:index - 1].tag == 1);
          assert([menu itemAtIndex:index + 1].tag == 2);
          assert([menu itemAtIndex:index + 2].tag == 3);
        }
        assert(NSEqualRanges(text.selectedRange, NSMakeRange(0, sample.length)));
        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        assert([text writeSelectionToPasteboard:board types:text.writablePasteboardTypes]);
        assert([[board stringForType:NSPasteboardTypeString] isEqualToString:sample]);
        [board releaseGlobally];
        tracked++;
        dispatch_async(dispatch_get_main_queue(), ^{ [menu cancelTracking]; });
      }];
    logseq_popup_text_menu((__bridge void *)window, 110., 130., (__bridge CFStringRef)sample, NULL);
    assert(tracked == 1 && window.firstResponder == previous);
    logseq_popup_text_menu((__bridge void *)window, 110., 130., (__bridge CFStringRef)sample, editItems);
    [notifications removeObserver:observer];
    assert(tracked == 2 && window.firstResponder == previous);
  }
}
