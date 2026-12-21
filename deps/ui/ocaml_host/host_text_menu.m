#ifdef __APPLE__
#import <AppKit/AppKit.h>

/* Look Up and Speech use the displayed text. Copy uses the same source
   selection as the keyboard shortcut once menu tracking finishes. */
@interface LogseqSelectionView : NSTextView
@property(nonatomic) BOOL copyRequested;
@end

@implementation LogseqSelectionView
- (void)copy:(id)sender { self.copyRequested = YES; }
@end

/* Both block surfaces draw their own text. Give AppKit the actual selection
   so it can supply its own localized actions and Services. */
int logseq_popup_text_menu(void *windowPtr, double x, double y, CFStringRef selection,
                            void *editMenuPtr) {
  @autoreleasepool {
    NSWindow *window = (__bridge NSWindow *)windowPtr;
    NSView *content = window.contentView;
    NSResponder *previous = window.firstResponder;
    NSPoint location = NSMakePoint(x, y);
    NSPoint point = [content convertPoint:location fromView:nil];
    NSRect frame = NSMakeRect(point.x - 6, point.y - 10, NSWidth(content.bounds), 20);
    LogseqSelectionView *text = [[LogseqSelectionView alloc] initWithFrame:frame];
    text.editable = NO;
    text.richText = NO;
    text.selectable = YES;
    text.alphaValue = 0;
    text.string = (__bridge NSString *)selection;
    [content addSubview:text];
    @try {
      [window makeFirstResponder:text];
      [text selectAll:nil];
      NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
        location:location modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
        windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
      NSMenu *menu = [text menuForEvent:event];
      for (NSMenuItem *item in menu.itemArray) {
        SEL action = item.action;
        if (action == @selector(cut:) || action == @selector(paste:) ||
            action == @selector(pasteAsPlainText:) || action == @selector(selectAll:))
          [menu removeItem:item];
      }
      if (editMenuPtr) {
        NSMenu *edit = (__bridge NSMenu *)editMenuPtr;
        /* Keep mutations in the real editor, including structured paste and undo. */
        NSInteger index = [menu indexOfItemWithTarget:nil andAction:@selector(copy:)];
        if (index >= 0) {
          [menu insertItem:[[edit itemAtIndex:0] copy] atIndex:index];
          [menu insertItem:[[edit itemAtIndex:1] copy] atIndex:index + 2];
          [menu insertItem:[[edit itemAtIndex:2] copy] atIndex:index + 3];
        }
      }
      [NSMenu popUpContextMenu:menu withEvent:event forView:text];
    } @finally {
      if (window.firstResponder == text) [window makeFirstResponder:previous];
      [text removeFromSuperview];
    }
    return text.copyRequested;
  }
}
#endif
