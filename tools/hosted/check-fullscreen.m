// SPDX-License-Identifier: GPL-2.0-only
// Run as the logged-in user on an idle hosted desktop. See docs/cloud-arm.md.
// Only the Did notifications mean that AppKit finished the transition. The
// style mask can change even when the transition stalls indefinitely.
#import <AppKit/AppKit.h>

static NSWindow *window;
static BOOL entered;

static void later(double seconds, dispatch_block_t block)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_main_queue(), block);
}

static void exerciseWindow(void)
{
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(50, 50, 500, 300)
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                 NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                         backing:NSBackingStoreBuffered defer:NO];
    window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:NSWindowDidEnterFullScreenNotification object:window queue:nil usingBlock:^(NSNotification *note) {
        entered = YES;
        later(0.5, ^{ [window toggleFullScreen:nil]; });
    }];
    [center addObserverForName:NSWindowDidExitFullScreenNotification object:window queue:nil usingBlock:^(NSNotification *note) {
        if (entered) {
            puts("Fullscreen entry and exit completed");
            exit(0);
        }
    }];
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    later(1, ^{
        if (!window.keyWindow) {
            fprintf(stderr, "Window did not become key. Check the desktop session.\n");
            exit(1);
        }
        [window toggleFullScreen:nil];
    });
    later(15, ^{
        fprintf(stderr, "Timed out waiting for fullscreen %s\n", entered ? "exit" : "entry");
        exit(2);
    });
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        later(0.1, ^{ exerciseWindow(); });
        [NSApp run];
    }
    return 1;
}
