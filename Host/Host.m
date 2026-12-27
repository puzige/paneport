#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ImageIO/ImageIO.h>
#include "IPC.h"
#include <fcntl.h>
#include <signal.h>
#include <sys/file.h>

extern void sendVideo(int fd, SCContentFilter *filter, SCStreamConfiguration *config);

static NSData *snapshot(SCContentFilter *filter, SCStreamConfiguration *config) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *png = nil;
    [SCScreenshotManager captureImageWithFilter:filter configuration:config
                            completionHandler:^(CGImageRef image, NSError *error) {
        if (!error && image && CGImageGetWidth(image) == config.width &&
            CGImageGetHeight(image) == config.height) {
            NSMutableData *data = [NSMutableData data];
            CGImageDestinationRef dest = CGImageDestinationCreateWithData(
                (__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
            if (dest) {
                CGImageDestinationAddImage(dest, image, NULL);
                if (CGImageDestinationFinalize(dest)) png = data;
                CFRelease(dest);
            }
        }
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC)))
        return nil;
    return png;
}

static SCShareableContent *windowList(void) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SCShareableContent *content = nil;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *value, NSError *error) {
            if (!error) content = value;
            dispatch_semaphore_signal(done);
        }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC))) return nil;
    return content;
}

static BOOL visibleChromeWindow(SCWindow *window) {
    return window.isOnScreen && !CGRectIsEmpty(window.frame)
        && [window.owningApplication.bundleIdentifier isEqualToString:@"com.google.Chrome"];
}

static BOOL chromeWindow(SCWindow *window) {
    return window.windowLayer == 0 && visibleChromeWindow(window);
}

static SCStreamConfiguration *configuration(SCContentFilter *selected) {
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = llround(selected.contentRect.size.width * selected.pointPixelScale);
    config.height = llround(selected.contentRect.size.height * selected.pointPixelScale);
    if (!config.width || !config.height || config.width > 20000000/config.height) {
        return nil;
    }
    config.captureResolution = SCCaptureResolutionBest;
    config.ignoreShadowsSingleWindow = YES;
    config.ignoreGlobalClipSingleWindow = YES;
    config.includeChildWindows = NO;
    config.showsCursor = NO;
    return config;
}

#ifdef PANEPORT_EMBEDDED
// Called on a worker thread, after HostService checked the authenticated peer's
// scope. This private socketpair carries raw image bytes, with EOF on error.
void paneportCapture(int fd, uint32_t number, int32_t pid, int mode, const char *expectedBundle) {
    @autoreleasepool {
        if (!number || pid <= 0 || mode < 0 || mode > 6 || !CGPreflightScreenCaptureAccess()) return;
        // Embedded capture modes: Chrome still/video/menu = 0/1/2,
        // catalog-bound application still/video/menu/IME strip = 3/4/5/6.
        BOOL popup = mode == 2 || mode == 5 || mode == 6;
        struct timeval timeout = {3, 0};
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        SCContentFilter *filter = nil;
        for (SCWindow *window in windowList().windows) {
            if (window.windowID != number || window.owningApplication.processID != pid) continue;
            // Pin the bundle to the catalog entry as well as the PID and
            // WindowServer number. Never substitute another running app.
            NSString *bundle = window.owningApplication.bundleIdentifier;
            if (!expectedBundle || !bundle.length ||
                ![bundle isEqualToString:[NSString stringWithUTF8String:expectedBundle]]) return;
            if (mode == 2) {
                if (!visibleChromeWindow(window) || window.windowLayer < 0 || window.windowLayer > 200 ||
                    window.frame.size.width > 1920 || window.frame.size.height > 1080 ||
                    !CGRectIntersectsRect(window.frame, CGRectMake(0, 0, 1920, 1080))) return;
            } else if (mode >= 3) {
                if (popup) {
                    if (mode == 6) {
                        if (window.windowLayer != 200 || window.frame.size.height != 28 ||
                            window.frame.size.width < 64 || window.frame.size.width > 900 ||
                            !CGRectContainsRect(CGRectMake(0, 0, 1920, 1080), window.frame)) return;
                    } else if (window.windowLayer < 101 || window.windowLayer > 104) return;
                    if (window.frame.size.width > 1920 || window.frame.size.height > 1080 ||
                        !CGRectIntersectsRect(window.frame, CGRectMake(0, 0, 1920, 1080))) return;
                } else if (window.windowLayer != 0) return;
                if (!window.isOnScreen || CGRectIsEmpty(window.frame) ||
                    [bundle isEqualToString:@"com.google.Chrome"]) return;
            } else if (!chromeWindow(window)) {
                return;
            }
            // Never substitute the display or another window if a menu vanished.
            filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
            break;
        }
        if (!filter) return;
        SCStreamConfiguration *config = configuration(filter);
        if (!config) return;
        if (mode == 1 || mode == 4) {
            sendVideo(fd, filter, config);
        } else {
            if (popup) {
                config.shouldBeOpaque = NO;
                config.pixelFormat = kCVPixelFormatType_32BGRA;
            }
            NSData *png = snapshot(filter, config);
            if (png.length) writeAll(fd, png.bytes, png.length);
        }
    }
}
#else
static void reply(int fd, NSData *data) {
    if (!data.length) {
        dprintf(fd, "ERR No frame or data available\n");
    } else if (dprintf(fd, "OK %zu\n", (size_t)data.length) > 0) {
        writeAll(fd, data.bytes, data.length);
    }
}

static void serve(int fd) {
    if (!sameUser(fd)) return;
    struct timeval timeout = {3, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    char line[64];
    if (!readLine(fd, line, sizeof line)) return;
    BOOL granted = CGPreflightScreenCaptureAccess();
    if (!strcmp(line,"permission")) {
        reply(fd, [(granted ? @"true\n" : @"false\n") dataUsingEncoding:NSUTF8StringEncoding]);
        return;
    }
    if (!granted) {
        dprintf(fd,"ERR Grant Screen Recording to Paneport Host and reopen it\n");
        return;
    }
    BOOL list = !strcmp(line, "list");
    BOOL video = !strncmp(line, "stream ", 7);
    SCShareableContent *content = windowList();
    if (!content) {
        dprintf(fd, "ERR Cannot enumerate windows\n");
        return;
    }

    NSMutableArray *items = [NSMutableArray array];
    SCContentFilter *selected = nil;
    for (SCWindow *window in content.windows) {
        SCRunningApplication *app = window.owningApplication;
        if (!chromeWindow(window)) continue;
        if (!list) {
            NSString *expected = video
                ? [NSString stringWithFormat:@"stream %u %d", window.windowID, app.processID]
                : [NSString stringWithFormat:@"frame %u", window.windowID];
            if (strcmp(line, expected.UTF8String)) continue;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
        CGSize size = filter.contentRect.size;
        if (size.width <= 0 || size.height <= 0 || filter.pointPixelScale <= 0) continue;
        if (!list) { selected = filter; break; }
        [items addObject:@{@"id":@(window.windowID), @"pid":@(app.processID),
                           @"width":@(size.width), @"height":@(size.height),
                           @"scale":@(filter.pointPixelScale)}];
    }
    content = nil;
    if (list) {
        NSMutableData *json = [[NSJSONSerialization dataWithJSONObject:items
                                                               options:0 error:NULL] mutableCopy];
        [json appendBytes:"\n" length:1];
        reply(fd, json);
        return;
    }
    if (!selected) {
        dprintf(fd, "ERR No matching Chrome window\n");
        return;
    }
    SCStreamConfiguration *config = configuration(selected);
    if (!config) {
        dprintf(fd, "ERR Unsupported native dimensions\n");
        return;
    }
    if (video) sendVideo(fd, selected, config);
    else reply(fd, snapshot(selected, config));
}

static BOOL startServer(void) {
    if (!privateDirectory()) return NO;
    int lock = open("paneport.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return NO;
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    unlink(address.sun_path);
    if (listener < 0 || bind(listener, (const struct sockaddr *)&address, sizeof address)
        || listen(listener, 16)) return NO;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_async(queue, ^{
        for (;;) {
            int fd = accept(listener, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR) continue;
                exit(1);
            }
            dispatch_async(queue, ^{ @autoreleasepool {
                serve(fd);
                close(fd);
            }});
        }
    });
    return YES;
}

@interface HostDelegate : NSObject <NSApplicationDelegate>
@property(strong) NSStatusItem *item;
@end

@implementation HostDelegate
- (void)requestPermission:(id)sender {
    if (!CGPreflightScreenCaptureAccess()) CGRequestScreenCaptureAccess();
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.item.button.title = @"Paneport Host";
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Request Screen Recording…" action:@selector(requestPermission:)
             keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Quit Paneport Host" action:@selector(terminate:)
             keyEquivalent:@"q"].target = NSApp;
    self.item.menu = menu;
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--request"])
        [self requestPermission:nil];
}
@end

int main(void) {
    @autoreleasepool {
        umask(077);
        signal(SIGPIPE, SIG_IGN);
        [NSApplication sharedApplication];
        NSString *dir = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent;
        if (chdir(dir.fileSystemRepresentation) || !startServer()) return 1;
        __attribute__((objc_precise_lifetime)) HostDelegate *delegate = [HostDelegate new];
        NSApp.delegate = delegate;
        [NSApp run];
        unlink(address.sun_path);
        return 0;
    }
}
#endif
