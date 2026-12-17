#include <caml/mlvalues.h>
#if defined(__APPLE__)
#import <Foundation/Foundation.h>

// The standalone test executables run without the bundled framework.
@protocol NativeUpdater
@property(nonatomic) BOOL automaticallyChecksForUpdates;
- (BOOL)startUpdater:(NSError **)error;
- (void)checkForUpdates;
@end
@protocol NativeController
- (instancetype)initWithStartingUpdater:(BOOL)start updaterDelegate:(id)delegate userDriverDelegate:(id)driver;
@property(nonatomic, readonly) id<NativeUpdater> updater;
@end
static id<NativeController> controller;
#endif

CAMLprim value logseq_updater_start(value unit) {
#if defined(__APPLE__)
    NSBundle *app = NSBundle.mainBundle;
    if (![app objectForInfoDictionaryKey:@"SUFeedURL"]) return Val_int(0);
    NSURL *url = [app.privateFrameworksURL URLByAppendingPathComponent:@"Sparkle.framework"];
    NSBundle *framework = [NSBundle bundleWithURL:url];
    NSError *error = nil;
    if ([framework loadAndReturnError:&error]) {
        Class cls = [framework classNamed:@"SPUStandardUpdaterController"];
        controller = [(id<NativeController>)[cls alloc] initWithStartingUpdater:NO
                         updaterDelegate:nil userDriverDelegate:nil];
        if ([controller.updater startUpdater:&error])
            return Val_int(controller.updater.automaticallyChecksForUpdates ? 2 : 1);
    }
    NSLog(@"Unable to start Sparkle at %@: %@", url, error);
#endif
    return Val_int(0);
}

CAMLprim value logseq_updater_check(value unit) {
#if defined(__APPLE__)
    dispatch_async(dispatch_get_main_queue(), ^{ [controller.updater checkForUpdates]; });
#endif
    return Val_unit;
}

CAMLprim value logseq_updater_auto(value enabled) {
#if defined(__APPLE__)
    BOOL automatic = Bool_val(enabled);
    dispatch_async(dispatch_get_main_queue(), ^{
        controller.updater.automaticallyChecksForUpdates = automatic;
    });
#endif
    return Val_unit;
}
