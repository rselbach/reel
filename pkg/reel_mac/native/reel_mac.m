#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <sys/statvfs.h>
#import <sys/xattr.h>
#import <unistd.h>

#define RM_WAIT(sec, block) do { \
    dispatch_semaphore_t _sem = dispatch_semaphore_create(0); \
    block; \
    dispatch_semaphore_wait(_sem, (sec) < 0 ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec) * NSEC_PER_SEC)); \
} while (0)

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t g_next_h = 1;
static NSMutableDictionary<NSNumber *, id> *g_handles = nil;
static NSMutableArray<NSData *> *g_events = nil;
static int g_pipe[2] = {-1, -1};

static NSString *rm_str(const uint8_t *p, size_t n) {
    return (p && n) ? ([[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"") : @"";
}
static uint64_t rm_copy(NSData *d, uint8_t *out, size_t cap) {
    if (!d) return 0;
    if (out && d.length <= cap && d.length > 0) memcpy(out, d.bytes, d.length);
    return (uint64_t)d.length;
}
static int32_t rm_err(NSString *msg, uint8_t *err, size_t cap) {
    if (!err || !cap || !msg) return -1;
    NSData *d = [msg dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = d.length < cap ? d.length : cap;
    if (n) memcpy(err, d.bytes, n);
    return n ? -(int32_t)n : -1;
}
static NSData *rm_to_json(id o) {
    return (o && [NSJSONSerialization isValidJSONObject:o]) ? [NSJSONSerialization dataWithJSONObject:o options:NSJSONWritingWithoutEscapingSlashes error:nil] : nil;
}
static id rm_from_json(const uint8_t *p, size_t n) {
    return (p && n) ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:p length:n] options:0 error:nil] : nil;
}
static void rm_main(dispatch_block_t b) { if (NSThread.isMainThread) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
static NSDictionary *rm_aac(void) {
    return @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000};
}
static void rm_pipe_locked(void) {
    if (g_pipe[0] >= 0) return;
    if (pipe(g_pipe) == 0) for (int i = 0; i < 2; i++) {
        fcntl(g_pipe[i], F_SETFL, fcntl(g_pipe[i], F_GETFL, 0) | O_NONBLOCK);
        fcntl(g_pipe[i], F_SETFD, fcntl(g_pipe[i], F_GETFD, 0) | FD_CLOEXEC);
    }
    if (!g_events) g_events = [NSMutableArray new];
}
static void rm_push(NSDictionary *ev) {
    NSData *d = rm_to_json(ev); if (!d) return;
    os_unfair_lock_lock(&g_lock);
    rm_pipe_locked();
    if (g_events.count < 4096) [g_events addObject:d];
    int wfd = g_pipe[1];
    os_unfair_lock_unlock(&g_lock);
    if (wfd >= 0) { uint8_t b = '!'; (void)write(wfd, &b, 1); }
}
static uint64_t rm_put(id o) {
    if (!o) return 0;
    os_unfair_lock_lock(&g_lock);
    if (!g_handles) g_handles = [NSMutableDictionary new];
    uint64_t h = g_next_h++; g_handles[@(h)] = o;
    os_unfair_lock_unlock(&g_lock);
    return h;
}
static id rm_get(uint64_t h) {
    if (!h) return nil;
    os_unfair_lock_lock(&g_lock); id o = g_handles[@(h)]; os_unfair_lock_unlock(&g_lock); return o;
}
static id rm_take(uint64_t h) {
    if (!h) return nil;
    os_unfair_lock_lock(&g_lock); id o = g_handles[@(h)]; [g_handles removeObjectForKey:@(h)]; os_unfair_lock_unlock(&g_lock); return o;
}

uint32_t reel_mac_version(void) { return 1u; }
int32_t reel_mac_wake_fd(void) {
    os_unfair_lock_lock(&g_lock); rm_pipe_locked(); int fd = g_pipe[0]; os_unfair_lock_unlock(&g_lock); return (int32_t)fd;
}
uint64_t reel_mac_poll_event(uint8_t *out, size_t cap) {
    os_unfair_lock_lock(&g_lock);
    uint8_t sink[64];
    if (!g_events.count) {
        if (g_pipe[0] >= 0) while (read(g_pipe[0], sink, sizeof(sink)) > 0) {}
        os_unfair_lock_unlock(&g_lock); return 0;
    }
    NSData *head = g_events.firstObject; uint64_t need = (uint64_t)head.length;
    if (out && need <= cap) {
        memcpy(out, head.bytes, head.length); [g_events removeObjectAtIndex:0];
        if (!g_events.count && g_pipe[0] >= 0) while (read(g_pipe[0], sink, sizeof(sink)) > 0) {}
    }
    os_unfair_lock_unlock(&g_lock);
    return need;
}

// --- Status Bar, Native Menus & Sound Cues ---

static NSStatusItem *g_status = nil;
static NSMenu *g_status_menu = nil;
static uint32_t g_status_state = 0;

@interface RMMenuTarget : NSObject @end
@implementation RMMenuTarget
- (void)onMenu:(NSMenuItem *)s { rm_push(@{@"kind": @"menu_action", @"id": [s.representedObject isKindOfClass:NSString.class] ? s.representedObject : @""}); }
- (void)onStatus:(id)s {
    (void)s; NSEvent *ev = NSApp.currentEvent;
    BOOL right = ev.type == NSEventTypeRightMouseUp || (ev.modifierFlags & NSEventModifierFlagControl) != 0;
    BOOL mouse = ev.type == NSEventTypeLeftMouseUp || ev.type == NSEventTypeRightMouseUp;
    if (g_status_state == 1 && mouse && !right) { rm_push(@{@"kind": @"status_left_click"}); return; }
    if (g_status && g_status_menu) { g_status.menu = g_status_menu; [g_status.button performClick:nil]; g_status.menu = nil; }
}
@end
static RMMenuTarget *g_target = nil;

static NSMenu *rm_menu(NSArray *specs, NSString *title) {
    if (!g_target) g_target = [RMMenuTarget new];
    NSMenu *m = [[NSMenu alloc] initWithTitle:title ?: @""]; m.autoenablesItems = NO;
    for (id raw in specs) {
        if (![raw isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = raw;
        if ([d[@"separator"] boolValue]) { [m addItem:NSMenuItem.separatorItem]; continue; }
        NSString *t = [d[@"title"] isKindOfClass:NSString.class] ? d[@"title"] : @"";
        NSString *k = [d[@"shortcut"] isKindOfClass:NSString.class] ? d[@"shortcut"] : @"";
        NSString *aid = [d[@"id"] isKindOfClass:NSString.class] ? d[@"id"] : @"";
        NSArray *sub = [d[@"submenu"] isKindOfClass:NSArray.class] ? d[@"submenu"] : nil;
        SEL act = (!sub.count && aid.length) ? @selector(onMenu:) : nil;
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:act keyEquivalent:k];
        it.target = act ? g_target : nil; it.representedObject = aid;
        it.enabled = d[@"enabled"] ? [d[@"enabled"] boolValue] : YES;
        it.state = [d[@"checked"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        if (d[@"modifiers"]) it.keyEquivalentModifierMask = (NSEventModifierFlags)[d[@"modifiers"] unsignedLongValue];
        if (sub.count) it.submenu = rm_menu(sub, t);
        [m addItem:it];
    }
    return m;
}
int32_t reel_mac_status_init(void) {
    rm_main(^{
        if (!g_target) g_target = [RMMenuTarget new];
        if (!g_status) {
            g_status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
            g_status.button.imagePosition = NSImageLeft; g_status.button.target = g_target; g_status.button.action = @selector(onStatus:);
            [g_status.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
        }
    });
    return 0;
}
int32_t reel_mac_status_set_state(uint32_t state, const uint8_t *title, size_t len) {
    NSString *t = rm_str(title, len);
    rm_main(^{
        g_status_state = state; if (!g_status) return;
        NSString *sym = state == 1 ? @"record.circle.fill" : (state == 2 ? @"pause.circle.fill" : @"record.circle");
        NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Reel"];
        if (state == 1 || state == 2) {
            img = [img imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:state == 1 ? NSColor.systemRedColor : NSColor.systemOrangeColor]] ?: img;
            img.template = NO;
        } else img.template = YES;
        g_status.button.image = img; g_status.button.title = t;
    });
    return 0;
}
int32_t reel_mac_status_set_menu(const uint8_t *w, size_t n) {
    id p = rm_from_json(w, n); if (![p isKindOfClass:NSArray.class]) return -1;
    rm_main(^{ g_status_menu = rm_menu(p, @"Reel"); }); return 0;
}
int32_t reel_mac_app_set_menu(const uint8_t *w, size_t n) {
    id p = rm_from_json(w, n); if (![p isKindOfClass:NSArray.class]) return -1;
    rm_main(^{ NSApp.mainMenu = rm_menu(p, @"MainMenu"); }); return 0;
}
int32_t reel_mac_play_sound(uint32_t kind) {
    static NSString *const names[6] = {@"Pop", @"Tink", @"Bottle", @"Funk", @"Pop", @"Purr"};
    if (kind >= 6) return -1;
    rm_main(^{ [[NSSound soundNamed:names[kind]] play]; }); return 0;
}

// --- Permissions & System Integration ---

uint32_t reel_mac_perm_screen_preflight(void) { return CGPreflightScreenCaptureAccess() ? 1u : 0u; }
uint32_t reel_mac_perm_mic_status(void) { return (uint32_t)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]; }
uint32_t reel_mac_perm_cam_status(void) { return (uint32_t)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]; }
int32_t reel_mac_perm_request_mic(void) {
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL g) { rm_push(@{@"kind": @"perm_changed", @"perm": @"mic", @"granted": @(g)}); }]; return 0;
}
int32_t reel_mac_perm_request_cam(void) {
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL g) { rm_push(@{@"kind": @"perm_changed", @"perm": @"cam", @"granted": @(g)}); }]; return 0;
}
uint32_t reel_mac_probe_screen_sck(void) {
    __block uint32_t ok = 0;
    RM_WAIT(3, [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *c, NSError *e) {
        ok = (c && !e) ? 1u : 0u; dispatch_semaphore_signal(_sem);
    }]);
    return ok;
}
uint32_t reel_mac_relaunch_self(void) {
    if (!NSBundle.mainBundle.bundleIdentifier) return 0u;
    __block uint32_t ok = 0;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration]; cfg.createsNewApplicationInstance = YES;
    RM_WAIT(3, [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:cfg completionHandler:^(NSRunningApplication *a, NSError *e) {
        ok = (a && !e) ? 1u : 0u; dispatch_semaphore_signal(_sem);
    }]);
    return ok;
}
int32_t reel_mac_trash_file(const uint8_t *p, size_t n, uint8_t *err, size_t cap) {
    NSError *e = nil;
    return [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:rm_str(p, n)] resultingItemURL:nil error:&e] ? 0 : rm_err(e.localizedDescription ?: @"Trash failed", err, cap);
}
int64_t reel_mac_xattr_get(const uint8_t *p, size_t pn, const uint8_t *k, size_t kn, uint8_t *out, size_t cap) {
    NSString *ps = rm_str(p, pn), *ks = rm_str(k, kn);
    const char *fp = ps.fileSystemRepresentation, *fk = ks.UTF8String;
    ssize_t sz = getxattr(fp, fk, NULL, 0, 0, 0);
    if (sz < 0) return (errno == ENOATTR || errno == ENOTSUP) ? -1 : -2;
    if (out && (size_t)sz <= cap && sz > 0) { ssize_t g = getxattr(fp, fk, out, (size_t)sz, 0, 0); return g < 0 ? -2 : (int64_t)g; }
    return (int64_t)sz;
}
int32_t reel_mac_xattr_set(const uint8_t *p, size_t pn, const uint8_t *k, size_t kn, const uint8_t *v, size_t vn) {
    return setxattr(rm_str(p, pn).fileSystemRepresentation, rm_str(k, kn).UTF8String, v, vn, 0, 0) == 0 ? 0 : -1;
}
int32_t reel_mac_xattr_remove(const uint8_t *p, size_t pn, const uint8_t *k, size_t kn) {
    return (removexattr(rm_str(p, pn).fileSystemRepresentation, rm_str(k, kn).UTF8String, 0) == 0 || errno == ENOATTR || errno == ENOTSUP) ? 0 : -1;
}
int32_t reel_mac_disk_free_bytes(const uint8_t *p, size_t n, uint64_t *out) {
    if (!out) return -1;
    NSURL *u = [NSURL fileURLWithPath:rm_str(p, n)].URLByStandardizingPath;
    while (![NSFileManager.defaultManager fileExistsAtPath:u.path]) {
        NSURL *par = u.URLByDeletingLastPathComponent.URLByStandardizingPath;
        if ([par isEqual:u]) break;
        u = par;
    }
    id val = nil;
    if ([u getResourceValue:&val forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil] && [val isKindOfClass:NSNumber.class]) {
        int64_t v = [val longLongValue]; *out = v > 0 ? (uint64_t)v : 0; return 0;
    }
    struct statvfs st;
    if (statvfs(u.fileSystemRepresentation, &st) == 0) { *out = (uint64_t)st.f_bavail * (uint64_t)st.f_frsize; return 0; }
    return -1;
}
uint32_t reel_mac_launch_at_login_status(void) { return (uint32_t)SMAppService.mainAppService.status; }
int32_t reel_mac_launch_at_login_set(uint32_t en, uint8_t *err, size_t cap) {
    NSError *e = nil;
    return (en ? [SMAppService.mainAppService registerAndReturnError:&e] : [SMAppService.mainAppService unregisterAndReturnError:&e])
        ? 0 : rm_err(e.localizedDescription ?: @"Launch at login failed", err, cap);
}
@interface RMDragSource : NSObject <NSDraggingSource>
@property (weak) NSWindow *win;
@end
static BOOL g_drag_in_flight = NO;
static RMDragSource *g_drag_source = nil;
@implementation RMDragSource
- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c {
    (void)s; (void)c; return NSDragOperationCopy;
}
- (void)draggingSession:(NSDraggingSession *)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)op {
    (void)s; (void)p; (void)op; g_drag_in_flight = NO;
    NSWindow *w = self.win;
    if (w) {
        NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:w.mouseLocationOutsideOfEventStream
            modifierFlags:NSEvent.modifierFlags timestamp:NSProcessInfo.processInfo.systemUptime
            windowNumber:w.windowNumber context:nil eventNumber:0 clickCount:1 pressure:0.0];
        if (up) [NSApp postEvent:up atStart:YES];
    }
}
@end
static NSWindow *rm_resolve_window(uint64_t ui_host) {
    if (ui_host) {
        typedef void *(*NsWinFn)(uint64_t);
        NsWinFn fn = (NsWinFn)dlsym(RTLD_DEFAULT, "blood_mac_nswindow");
        if (fn) { void *ptr = fn(ui_host); if (ptr) return (__bridge NSWindow *)ptr; }
    }
    return NSApp.keyWindow ?: NSApp.mainWindow;
}
int32_t reel_mac_begin_file_drag(uint64_t ui_host, const uint8_t *p, size_t n) {
    NSURL *u = (p && n) ? [NSURL fileURLWithPath:rm_str(p, n)] : (NSBundle.mainBundle.bundleURL ?: NSBundle.mainBundle.executableURL);
    if (!u) return -1;
    __block int32_t rc = -1;
    rm_main(^{
        if (g_drag_in_flight || ([NSEvent pressedMouseButtons] & 1u) == 0u) { rc = 0; return; }
        NSWindow *w = rm_resolve_window(ui_host); NSView *v = w.contentView;
        if (!w || !v) return;
        NSEvent *ev = NSApp.currentEvent;
        if (!ev || ev.window != w || (ev.type != NSEventTypeLeftMouseDown && ev.type != NSEventTypeLeftMouseDragged)) {
            ev = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged location:w.mouseLocationOutsideOfEventStream
                modifierFlags:NSEvent.modifierFlags timestamp:NSProcessInfo.processInfo.systemUptime
                windowNumber:w.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1.0];
        }
        if (!ev) return;
        if (!g_drag_source) g_drag_source = [RMDragSource new];
        g_drag_source.win = w;
        NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:u];
        NSImage *img = (n == 0 ? NSApp.applicationIconImage : nil) ?: [NSWorkspace.sharedWorkspace iconForFile:u.path];
        NSPoint pt = [v convertPoint:ev.locationInWindow fromView:nil];
        [item setDraggingFrame:NSMakeRect(pt.x - 32.0, pt.y - 32.0, 64.0, 64.0) contents:img];
        g_drag_in_flight = YES;
        NSDraggingSession *sess = [v beginDraggingSessionWithItems:@[item] event:ev source:g_drag_source];
        if (!sess) { g_drag_in_flight = NO; return; }
        sess.animatesToStartingPositionsOnCancelOrFail = YES;
        rc = 0;
    });
    return rc;
}
int32_t reel_mac_share_file(uint64_t win_ptr, const uint8_t *p, size_t n) {
    NSURL *u = [NSURL fileURLWithPath:rm_str(p, n)]; __block int32_t rc = -1;
    rm_main(^{
        NSWindow *w = rm_resolve_window(win_ptr);
        if (!w.contentView) return;
        NSSharingServicePicker *pk = [[NSSharingServicePicker alloc] initWithItems:@[u]];
        [pk showRelativeToRect:NSMakeRect(NSMidX(w.contentView.bounds), NSMidY(w.contentView.bounds), 1, 1) ofView:w.contentView preferredEdge:NSRectEdgeMinY];
        rc = 0;
    });
    return rc;
}
static id g_updater = nil;
int32_t reel_mac_check_updates(void) {
    Class cls = NSClassFromString(@"SPUStandardUpdaterController");
    if (!cls || !NSBundle.mainBundle.bundleIdentifier) return -1;
    __block int32_t rc = -1;
    rm_main(^{
        SEL isel = NSSelectorFromString(@"initWithStartingUpdater:updaterDelegate:userDriverDelegate:"), csel = NSSelectorFromString(@"checkForUpdates:");
        if (!g_updater && [cls instancesRespondToSelector:isel]) {
            typedef id (*IFn)(id, SEL, BOOL, id, id); id r = [cls alloc]; g_updater = ((IFn)[r methodForSelector:isel])(r, isel, YES, nil, nil);
        }
        if (g_updater && [g_updater respondsToSelector:csel]) {
            typedef void (*CFn)(id, SEL, id); ((CFn)[g_updater methodForSelector:csel])(g_updater, csel, nil); rc = 0;
        }
    });
    return rc;
}
uint64_t reel_mac_bundle_info(uint8_t *out, size_t cap) {
    NSBundle *b = NSBundle.mainBundle;
    NSString *fmt = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:NSLocale.currentLocale] ?: @"";
    return rm_copy(rm_to_json(@{
        @"version": [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.8.0",
        @"git_commit": [b objectForInfoDictionaryKey:@"GitCommit"] ?: @"dev",
        @"bundle_path": b.bundlePath ?: @"", @"bundle_id": b.bundleIdentifier ?: @"",
        @"uses_24h_clock": @((BOOL)([fmt rangeOfString:@"a"].location == NSNotFound)),
        @"reduce_motion": @(NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion),
    }), out, cap);
}

// --- Source Enumeration & Thumbnails ---

static SCShareableContent *rm_shareable(void) {
    __block SCShareableContent *res = nil;
    RM_WAIT(5, [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO completionHandler:^(SCShareableContent *c, NSError *e) {
        (void)e; res = c; dispatch_semaphore_signal(_sem);
    }]);
    return res;
}
static SCContentFilter *rm_filter(SCShareableContent *sc, BOOL is_win, uint32_t tid, CGSize *sz) {
    if (is_win) {
        for (SCWindow *w in sc.windows) if (w.windowID == tid) { if (sz) *sz = w.frame.size; return [[SCContentFilter alloc] initWithDesktopIndependentWindow:w]; }
        return nil;
    }
    NSMutableArray *ex = [NSMutableArray new]; pid_t me = getpid();
    for (SCRunningApplication *a in sc.applications) if (a.processID == me) [ex addObject:a];
    for (SCDisplay *d in sc.displays) if (d.displayID == tid) {
        if (sz) *sz = CGSizeMake(d.width, d.height);
        return [[SCContentFilter alloc] initWithDisplay:d excludingApplications:ex exceptingWindows:@[]];
    }
    return nil;
}
static int32_t rm_cg_pixels(CGImageRef img, BOOL bgra, uint8_t *out, size_t cap, uint32_t *ow, uint32_t *oh) {
    if (!img || !ow || !oh) return -1;
    uint32_t w = (uint32_t)CGImageGetWidth(img), h = (uint32_t)CGImageGetHeight(img); *ow = w; *oh = h;
    if (!out || cap < (size_t)w * (size_t)h * 4) return -2;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bi = bgra ? (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little) : (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(out, w, h, 8, (size_t)w * 4, cs, bi);
    CGColorSpaceRelease(cs); if (!ctx) return -1;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img); CGContextRelease(ctx); return 0;
}
// Read just the selected window, in the same Quartz coordinates as SCWindow.frame.
int32_t reel_mac_window_bounds(uint32_t wid, double *out, size_t cap) {
    if (!out || cap < 4) return 0;
    @autoreleasepool {
        NSArray *rows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
        NSDictionary *bounds = [rows.firstObject objectForKey:(__bridge NSString *)kCGWindowBounds];
        CGRect r;
        if (!bounds || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &r) || CGRectIsEmpty(r)) return 0;
        out[0] = r.origin.x; out[1] = r.origin.y; out[2] = r.size.width; out[3] = r.size.height;
        return 1;
    }
}
uint64_t reel_mac_enum_sources(uint8_t *out, size_t cap) {
    SCShareableContent *sc = rm_shareable();
    NSMutableArray *disp = [NSMutableArray new], *wins = [NSMutableArray new], *aud = [NSMutableArray new], *cams = [NSMutableArray new];
    __block NSMutableDictionary *smap = [NSMutableDictionary new];
    rm_main(^{ for (NSScreen *s in NSScreen.screens) if (s.deviceDescription[@"NSScreenNumber"]) smap[s.deviceDescription[@"NSScreenNumber"]] = @{@"n": s.localizedName ?: @"Display", @"s": @(s.backingScaleFactor)}; });
    for (SCDisplay *d in sc.displays) {
        NSDictionary *sm = smap[@(d.displayID)];
        [disp addObject:@{@"id": @(d.displayID), @"name": sm[@"n"] ?: @"Display", @"width": @(d.width), @"height": @(d.height),
                          @"x": @(d.frame.origin.x), @"y": @(d.frame.origin.y), @"frame_w": @(d.frame.size.width), @"frame_h": @(d.frame.size.height), @"scale": sm[@"s"] ?: @1.0}];
    }
    for (SCWindow *w in sc.windows)
        [wins addObject:@{@"id": @(w.windowID), @"title": w.title ?: @"", @"app_name": w.owningApplication.applicationName ?: @"",
                          @"bundle_id": w.owningApplication.bundleIdentifier ?: @"", @"pid": @(w.owningApplication.processID), @"layer": @(w.windowLayer),
                          @"x": @(w.frame.origin.x), @"y": @(w.frame.origin.y), @"w": @(w.frame.size.width), @"h": @(w.frame.size.height), @"on_screen": @(w.isOnScreen)}];
    NSString *dm = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio].uniqueID ?: @"";
    for (AVCaptureDevice *d in [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeMicrophone, AVCaptureDeviceTypeExternal] mediaType:AVMediaTypeAudio position:AVCaptureDevicePositionUnspecified].devices)
        [aud addObject:@{@"uid": d.uniqueID ?: @"", @"name": d.localizedName ?: @"", @"is_default": @([d.uniqueID isEqualToString:dm])}];
    NSString *dc = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo].uniqueID ?: @"";
    for (AVCaptureDevice *d in [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal, AVCaptureDeviceTypeContinuityCamera] mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified].devices)
        [cams addObject:@{@"uid": d.uniqueID ?: @"", @"name": d.localizedName ?: @"", @"is_front": @((BOOL)(d.position == AVCaptureDevicePositionFront)), @"is_default": @([d.uniqueID isEqualToString:dc])}];
    return rm_copy(rm_to_json(@{@"displays": disp, @"windows": wins, @"audio_devices": aud, @"cameras": cams}), out, cap);
}
int32_t reel_mac_capture_thumbnail(uint32_t is_disp, uint32_t tid, uint32_t mw, uint32_t mh, uint8_t *out, size_t cap, uint32_t *ow, uint32_t *oh) {
    SCShareableContent *sc = (mw && mh) ? rm_shareable() : nil; CGSize src = CGSizeZero;
    SCContentFilter *f = sc ? rm_filter(sc, !is_disp, tid, &src) : nil;
    if (!f || src.width <= 0 || src.height <= 0) return -1;
    CGFloat scf = fmin((CGFloat)mw / src.width, (CGFloat)mh / src.height);
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.width = MAX(1, (size_t)llround(src.width * scf)); cfg.height = MAX(1, (size_t)llround(src.height * scf));
    cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = NO;
    __block CGImageRef img = NULL;
    RM_WAIT(5, [SCScreenshotManager captureImageWithFilter:f configuration:cfg completionHandler:^(CGImageRef im, NSError *e) { (void)e; if (im) img = CGImageRetain(im); dispatch_semaphore_signal(_sem); }]);
    if (!img) return -1;
    int32_t rc = rm_cg_pixels(img, NO, out, cap, ow, oh); CGImageRelease(img); return rc;
}

// --- Live Audio Meter & Camera Preview ---

static AVCaptureSession *rm_cap(AVMediaType mt, NSString *uid, AVCaptureOutput *out, id del, dispatch_queue_t q, AVCaptureSessionPreset pre) {
    AVCaptureDevice *dev = uid.length ? ([AVCaptureDevice deviceWithUniqueID:uid] ?: [AVCaptureDevice defaultDeviceWithMediaType:mt]) : [AVCaptureDevice defaultDeviceWithMediaType:mt];
    AVCaptureDeviceInput *inp = dev ? [AVCaptureDeviceInput deviceInputWithDevice:dev error:nil] : nil;
    AVCaptureSession *s = [AVCaptureSession new];
    if (!inp || ![s canAddInput:inp] || ![s canAddOutput:out]) return nil;
    if ([out isKindOfClass:AVCaptureAudioDataOutput.class]) [(AVCaptureAudioDataOutput *)out setSampleBufferDelegate:del queue:q];
    else if ([out isKindOfClass:AVCaptureVideoDataOutput.class]) {
        ((AVCaptureVideoDataOutput *)out).videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
        [(AVCaptureVideoDataOutput *)out setSampleBufferDelegate:del queue:q];
    }
    [s beginConfiguration]; if (pre) s.sessionPreset = pre; [s addInput:inp]; [s addOutput:out]; [s commitConfiguration];
    return s;
}

@interface RMMeter : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic) uint64_t handle; @property (nonatomic, strong) AVCaptureSession *sess; @property (nonatomic, strong) AVCaptureAudioDataOutput *out;
@property (nonatomic, strong) dispatch_queue_t q; @property (nonatomic, strong) dispatch_source_t timer;
@end
@implementation RMMeter @end

uint64_t reel_mac_meter_start(const uint8_t *uid, size_t n) {
    RMMeter *m = [RMMeter new]; m.q = dispatch_queue_create("com.rselbach.reel.meter", DISPATCH_QUEUE_SERIAL); m.out = [AVCaptureAudioDataOutput new];
    if (!(m.sess = rm_cap(AVMediaTypeAudio, rm_str(uid, n), m.out, m, m.q, nil))) return 0;
    uint64_t h = rm_put(m); m.handle = h;
    dispatch_async(m.q, ^{ [m.sess startRunning]; });
    m.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, m.q);
    dispatch_source_set_timer(m.timer, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), 50 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    __weak RMMeter *wm = m;
    dispatch_source_set_event_handler(m.timer, ^{
        RMMeter *sm = wm; if (!sm) return;
        float db = -160.f, pk = -160.f; BOOL any = NO;
        for (AVCaptureAudioChannel *c in [sm.out connectionWithMediaType:AVMediaTypeAudio].audioChannels) {
            if (isfinite(c.averagePowerLevel)) { db = fmaxf(db, c.averagePowerLevel); any = YES; }
            if (isfinite(c.peakHoldLevel)) pk = fmaxf(pk, c.peakHoldLevel);
        }
        rm_push(@{@"kind": @"audio_level", @"handle": @(sm.handle), @"rms": @(any ? fminf(1.f, fmaxf(0.f, (db + 60.f) / 60.f)) : 0.f), @"peak": @(any ? fminf(1.f, fmaxf(0.f, (pk + 60.f) / 60.f)) : 0.f)});
    });
    dispatch_resume(m.timer);
    return h;
}
int32_t reel_mac_meter_stop(uint64_t h) {
    RMMeter *m = rm_take(h); if (!m) return -1;
    if (m.timer) { dispatch_source_cancel(m.timer); m.timer = nil; }
    AVCaptureSession *s = m.sess; m.sess = nil; if (s) dispatch_async(m.q, ^{ [s stopRunning]; }); return 0;
}

@interface RMCamera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate> { os_unfair_lock _lk; CVPixelBufferRef _latest; }
@property (nonatomic) uint64_t handle; @property (nonatomic, strong) AVCaptureSession *sess; @property (nonatomic, strong) dispatch_queue_t q;
@end
@implementation RMCamera
- (instancetype)init { if ((self = [super init])) _lk = OS_UNFAIR_LOCK_INIT; return self; }
- (void)dealloc { if (_latest) CVPixelBufferRelease(_latest); }
- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)c {
    (void)o; (void)c; CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb); if (!pb) return;
    CVPixelBufferRetain(pb); os_unfair_lock_lock(&_lk); if (_latest) CVPixelBufferRelease(_latest); _latest = pb; os_unfair_lock_unlock(&_lk);
    rm_push(@{@"kind": @"camera_frame", @"handle": @(self.handle), @"width": @(CVPixelBufferGetWidth(pb)), @"height": @(CVPixelBufferGetHeight(pb))});
}
- (int32_t)copyBGRA:(uint8_t *)out cap:(size_t)cap w:(uint32_t *)ow h:(uint32_t *)oh {
    os_unfair_lock_lock(&_lk); CVPixelBufferRef pb = _latest ? CVPixelBufferRetain(_latest) : NULL; os_unfair_lock_unlock(&_lk);
    if (!pb) return 1;
    uint32_t w = (uint32_t)CVPixelBufferGetWidth(pb), h = (uint32_t)CVPixelBufferGetHeight(pb); *ow = w; *oh = h;
    size_t rb = (size_t)w * 4; if (!out || cap < rb * h) { CVPixelBufferRelease(pb); return -2; }
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t *src = CVPixelBufferGetBaseAddress(pb); size_t stride = CVPixelBufferGetBytesPerRow(pb);
    for (uint32_t y = 0; y < h; y++) memcpy(out + y * rb, src + y * stride, rb);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(pb); return 0;
}
@end

uint64_t reel_mac_camera_start(const uint8_t *uid, size_t n) {
    RMCamera *c = [RMCamera new]; c.q = dispatch_queue_create("com.rselbach.reel.cam", DISPATCH_QUEUE_SERIAL);
    if (!(c.sess = rm_cap(AVMediaTypeVideo, rm_str(uid, n), [AVCaptureVideoDataOutput new], c, c.q, AVCaptureSessionPresetHigh))) return 0;
    uint64_t h = rm_put(c); c.handle = h; dispatch_async(c.q, ^{ [c.sess startRunning]; }); return h;
}
int32_t reel_mac_camera_copy_frame(uint64_t h, uint8_t *out, size_t cap, uint32_t *ow, uint32_t *oh) {
    RMCamera *c = rm_get(h); return (c && ow && oh) ? [c copyBGRA:out cap:cap w:ow h:oh] : -1;
}
int32_t reel_mac_camera_stop(uint64_t h) {
    RMCamera *c = rm_take(h); if (!c) return -1;
    AVCaptureSession *s = c.sess; c.sess = nil; if (s) dispatch_async(c.q, ^{ [s stopRunning]; }); return 0;
}

// --- Screen Capture, Compositing, Recording & Audio Mix ---

static CIImage *rm_rrect(CGSize sz, CGFloat r, CIColor *col) {
    CIFilter *f = [CIFilter filterWithName:@"CIRoundedRectangleGenerator"];
    [f setValue:[CIVector vectorWithCGRect:CGRectMake(0, 0, sz.width, sz.height)] forKey:@"inputExtent"];
    [f setValue:@(fmin(r, fmin(sz.width, sz.height) / 2.0)) forKey:@"inputRadius"]; [f setValue:col forKey:@"inputColor"];
    return [f.outputImage imageByCroppingToRect:CGRectMake(0, 0, sz.width, sz.height)];
}
static CIImage *rm_mask(CIImage *img, CIImage *mask) {
    return [img imageByApplyingFilter:@"CIBlendWithMask" withInputParameters:@{kCIInputBackgroundImageKey: CIImage.emptyImage, kCIInputMaskImageKey: mask}];
}
static CIImage *rm_tx(CIImage *img, CGFloat x, CGFloat y) { return [img imageByApplyingTransform:CGAffineTransformMakeTranslation(x, y)]; }
static CIImage *rm_watermark(NSString *text, CGFloat w, CGFloat h) {
    CGFloat fs = fmax(18.0, fmin(w, h) * 0.045);
    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, fs, NULL); if (!font) return nil;
    CGColorRef fg = CGColorCreateGenericRGB(1, 1, 1, 0.95);
    CFAttributedStringRef as = CFAttributedStringCreate(kCFAllocatorDefault, (__bridge CFStringRef)text, (__bridge CFDictionaryRef)@{(id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)fg});
    CTFramesetterRef fsr = CTFramesetterCreateWithAttributedString(as);
    CGFloat px = ceil(fs * 0.6), py = ceil(fs * 0.35);
    CGSize lim = CGSizeMake(fmax(1, w * 0.85 - px * 2), fmax(fs, h * 0.35 - py * 2));
    CGSize sug = CTFramesetterSuggestFrameSizeWithConstraints(fsr, CFRangeMake(0, 0), NULL, lim, NULL);
    CGSize sz = CGSizeMake(ceil(fmin(lim.width, fmax(1, sug.width)) + px * 2), ceil(fmin(lim.height, fmax(fs * 1.25, sug.height)) + py * 2));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)sz.width, (size_t)sz.height, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs); CIImage *res = nil;
    if (ctx) {
        CGPathRef bg = CGPathCreateWithRoundedRect(CGRectMake(0, 0, sz.width, sz.height), fs * 0.3, fs * 0.3, NULL);
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 0.55); CGContextAddPath(ctx, bg); CGContextFillPath(ctx); CGPathRelease(bg);
        CGPathRef tp = CGPathCreateWithRect(CGRectMake(px, py, sz.width - px * 2, sz.height - py * 2), NULL);
        CTFrameRef fr = CTFramesetterCreateFrame(fsr, CFRangeMake(0, 0), tp, NULL);
        CGContextSetTextMatrix(ctx, CGAffineTransformIdentity); CTFrameDraw(fr, ctx); CFRelease(fr); CGPathRelease(tp);
        CGImageRef cgi = CGBitmapContextCreateImage(ctx); if (cgi) { res = [CIImage imageWithCGImage:cgi]; CGImageRelease(cgi); }
        CGContextRelease(ctx);
    }
    CFRelease(fsr); CFRelease(as); CGColorRelease(fg); CFRelease(font); return res;
}
static AVTimedMetadataGroup *rm_cursor_grp(BOOL ib, double x, double y, uint64_t btn, CMTime t) {
    AVMutableMetadataItem *it = [AVMutableMetadataItem metadataItem];
    it.identifier = @"mdta/com.rselbach.reel.cursor.v1"; it.dataType = (NSString *)kCMMetadataBaseDataType_JSON;
    it.value = @{@"version": @1, @"position": ib ? @{@"x": @(x), @"y": @(y)} : NSNull.null, @"pressedButtons": @(btn)};
    return [[AVTimedMetadataGroup alloc] initWithItems:@[it] timeRange:CMTimeRangeMake(t, kCMTimeInvalid)];
}
static AVAssetWriterInput *rm_add_in(AVAssetWriter *w, AVMediaType mt, NSDictionary *set, CMFormatDescriptionRef hint) {
    AVAssetWriterInput *in = [AVAssetWriterInput assetWriterInputWithMediaType:mt outputSettings:set sourceFormatHint:hint];
    in.expectsMediaDataInRealTime = YES;
    if (![w canAddInput:in]) return nil;
    [w addInput:in]; return in;
}

@interface RMRecorder : NSObject <SCStreamDelegate, SCStreamOutput, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureVideoDataOutputSampleBufferDelegate> {
    os_unfair_lock _lk; CVPixelBufferRef _camBuf;
    BOOL _stopped, _started, _paused, _hasPausedAt, _hasResumedAt, _writeFailed, _camVis, _camMir, _hlClicks, _curIn, _bgGrad;
    CMTime _pausedAt, _resumedAt, _pausedDur, _startT, _lastV, _lastM, _lastS, _lastMeta;
    double _camX, _camY, _camSz, _curX, _curY, _pad, _cornerR, _shadow, _r0, _g0, _b0, _r1, _g1, _b1;
    uint32_t _camShape, _wmPos; uint64_t _curBtn; size_t _outW, _outH;
}
@property (nonatomic) uint64_t handle; @property (nonatomic, copy) NSString *outPath, *wmText;
@property (nonatomic, strong) SCStream *stream; @property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *vidIn, *micIn, *sysIn, *metaIn;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property (nonatomic, strong) AVAssetWriterInputMetadataAdaptor *metaAdaptor;
@property (nonatomic, strong) AVCaptureSession *micSess, *camSess;
@property (nonatomic, strong) dispatch_queue_t q; @property (nonatomic, strong) CIContext *ci; @property (nonatomic, strong) CIImage *wmImg;
@end

@implementation RMRecorder
- (instancetype)init {
    if ((self = [super init])) {
        _lk = OS_UNFAIR_LOCK_INIT; _pausedDur = kCMTimeZero; _lastV = _lastM = _lastS = _lastMeta = kCMTimeInvalid;
        _ci = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
    }
    return self;
}
- (void)dealloc { if (_camBuf) CVPixelBufferRelease(_camBuf); }
- (CMTime)retime:(CMTime)pts {
    if (_paused || (_hasPausedAt && CMTimeCompare(pts, _pausedAt) >= 0) || (_hasResumedAt && CMTimeCompare(pts, _resumedAt) < 0)) return kCMTimeInvalid;
    return CMTimeSubtract(pts, _pausedDur);
}
- (CIImage *)composite:(CVPixelBufferRef)src cam:(CVPixelBufferRef)cam {
    CIImage *img = [CIImage imageWithCVPixelBuffer:src]; CGSize ss = img.extent.size; CGRect cr = CGRectMake(0, 0, ss.width, ss.height);
    if (_pad > 0) {
        CGRect cv = CGRectMake(0, 0, _outW, _outH); CIColor *c0 = [CIColor colorWithRed:_r0 green:_g0 blue:_b0 alpha:1]; CIImage *bg = nil;
        if (_bgGrad) {
            CIFilter *g = [CIFilter filterWithName:@"CILinearGradient"];
            [g setValue:[CIVector vectorWithX:0 Y:0] forKey:@"inputPoint0"]; [g setValue:[CIVector vectorWithX:_outW Y:_outH] forKey:@"inputPoint1"];
            [g setValue:c0 forKey:@"inputColor0"]; [g setValue:[CIColor colorWithRed:_r1 green:_g1 blue:_b1 alpha:1] forKey:@"inputColor1"];
            bg = [g.outputImage imageByCroppingToRect:cv];
        } else bg = [[CIImage imageWithColor:c0] imageByCroppingToRect:cv];
        CGFloat ox = round(((CGFloat)_outW - ss.width) / 2.0), oy = round(((CGFloat)_outH - ss.height) / 2.0);
        if (_shadow > 0) {
            CIImage *sh = [[rm_tx(rm_rrect(ss, _cornerR, [CIColor colorWithRed:0 green:0 blue:0 alpha:0.45]), ox, oy - _shadow * 0.4)
                imageByApplyingFilter:@"CIGaussianBlur" withInputParameters:@{kCIInputRadiusKey: @(_shadow)}] imageByCroppingToRect:cv];
            bg = [sh imageByCompositingOverImage:bg];
        }
        img = [[rm_tx(rm_mask(img, rm_rrect(ss, _cornerR, CIColor.whiteColor)), ox, oy) imageByCompositingOverImage:bg] imageByCroppingToRect:cv];
        cr = CGRectMake(ox, oy, ss.width, ss.height);
    }
    if (_camVis && cam && _camSz > 1) {
        CIImage *ci = [CIImage imageWithCVPixelBuffer:cam];
        CGFloat cw = CVPixelBufferGetWidth(cam), ch = CVPixelBufferGetHeight(cam), side = fmin(cw, ch);
        if (_camMir) ci = rm_tx([ci imageByApplyingTransform:CGAffineTransformMakeScale(-1, 1)], cw, 0);
        CGRect sq = CGRectMake(floor((cw - side) / 2), floor((ch - side) / 2), side, side);
        ci = [rm_tx([ci imageByCroppingToRect:sq], -sq.origin.x, -sq.origin.y) imageByApplyingTransform:CGAffineTransformMakeScale(_camSz / side, _camSz / side)];
        ci = rm_mask(ci, rm_rrect(CGSizeMake(_camSz, _camSz), _camShape == 0 ? _camSz / 2.0 : _camSz * 0.22, CIColor.whiteColor));
        img = [rm_tx(ci, round(cr.origin.x + _camX * fmax(0, cr.size.width - _camSz)), round(cr.origin.y + _camY * fmax(0, cr.size.height - _camSz))) imageByCompositingOverImage:img];
    }
    if (_hlClicks && _curIn && _curBtn) {
        CGFloat d = fmax(24.0, round(cr.size.height * 0.055)), r = d / 2.0;
        CIFilter *g = [CIFilter filterWithName:@"CIRadialGradient"];
        [g setValue:[CIVector vectorWithX:r Y:r] forKey:@"inputCenter"]; [g setValue:@(r * 0.35) forKey:@"inputRadius0"]; [g setValue:@(r) forKey:@"inputRadius1"];
        [g setValue:[CIColor colorWithRed:1 green:0.85 blue:0.2 alpha:0.55] forKey:@"inputColor0"]; [g setValue:CIColor.clearColor forKey:@"inputColor1"];
        img = [rm_tx([g.outputImage imageByCroppingToRect:CGRectMake(0, 0, d, d)], round(cr.origin.x + _curX * cr.size.width - r), round(cr.origin.y + _curY * cr.size.height - r)) imageByCompositingOverImage:img];
    }
    if (self.wmText.length) {
        if (!self.wmImg) self.wmImg = rm_watermark(self.wmText, cr.size.width, cr.size.height);
        if (self.wmImg) {
            CGFloat m = fmax(24.0, fmin(cr.size.width, cr.size.height) * 0.04), ww = self.wmImg.extent.size.width, wh = self.wmImg.extent.size.height;
            CGFloat wx = (_wmPos == 0 || _wmPos == 4) ? m : ((_wmPos == 2 || _wmPos == 6) ? cr.size.width - ww - m : (cr.size.width - ww) / 2.0);
            CGFloat wy = (_wmPos <= 2) ? cr.size.height - wh - m : (_wmPos == 3 ? (cr.size.height - wh) / 2.0 : m);
            img = [rm_tx(self.wmImg, cr.origin.x + wx, cr.origin.y + wy) imageByCompositingOverImage:img];
        }
    }
    return img;
}
- (void)appendAudio:(CMSampleBufferRef)sb mic:(BOOL)mic {
    if (!CMSampleBufferIsValid(sb)) return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb), dur = CMSampleBufferGetDuration(sb);
    os_unfair_lock_lock(&_lk);
    AVAssetWriterInput *inp = mic ? self.micIn : self.sysIn; CMTime *last = mic ? &_lastM : &_lastS; CMTime ot = [self retime:pts];
    if (!_stopped && !_writeFailed && _started && inp.isReadyForMoreMediaData && CMTIME_IS_NUMERIC(ot) && CMTimeCompare(ot, _startT) >= 0 && (!CMTIME_IS_VALID(*last) || CMTimeCompare(ot, *last) > 0)) {
        CMSampleTimingInfo ti = {.duration = dur, .presentationTimeStamp = ot, .decodeTimeStamp = kCMTimeInvalid}; CMSampleBufferRef cp = NULL;
        if (CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sb, 1, &ti, &cp) == noErr && cp) { if ([inp appendSampleBuffer:cp]) *last = ot; CFRelease(cp); }
    }
    os_unfair_lock_unlock(&_lk);
}
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    (void)s;
    @autoreleasepool {
        if (type == SCStreamOutputTypeAudio) { [self appendAudio:sb mic:NO]; return; }
        if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sb)) return;
        NSArray *att = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false);
        CVPixelBufferRef pb = ([att.firstObject[SCStreamFrameInfoStatus] integerValue] == SCFrameStatusComplete) ? CMSampleBufferGetImageBuffer(sb) : NULL;
        if (!pb) return;
        os_unfair_lock_lock(&_lk);
        CMTime ot = [self retime:CMSampleBufferGetPresentationTimeStamp(sb)];
        if (_stopped || _writeFailed || !self.vidIn.isReadyForMoreMediaData || !CMTIME_IS_NUMERIC(ot) || (CMTIME_IS_VALID(_lastV) && CMTimeCompare(ot, _lastV) <= 0)) { os_unfair_lock_unlock(&_lk); return; }
        if (!_started) { [self.writer startSessionAtSourceTime:ot]; _startT = ot; _started = YES; }
        CVPixelBufferRef outPb = pb, compPb = NULL;
        if (((_pad > 0) || (_camVis && _camBuf) || (_hlClicks && _curIn && _curBtn) || self.wmText.length) && self.adaptor.pixelBufferPool) {
            CVPixelBufferRef cs = _camBuf ? CVPixelBufferRetain(_camBuf) : NULL;
            CIImage *comp = [self composite:pb cam:cs]; if (cs) CVPixelBufferRelease(cs);
            if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, self.adaptor.pixelBufferPool, &compPb) == kCVReturnSuccess && compPb) { [self.ci render:comp toCVPixelBuffer:compPb]; outPb = compPb; }
        }
        BOOL ok = [self.adaptor appendPixelBuffer:outPb withPresentationTime:ot];
        if (compPb) CVPixelBufferRelease(compPb);
        if (ok) _lastV = ot; else { _writeFailed = YES; rm_push(@{@"kind": @"stream_stopped", @"handle": @(self.handle), @"error": self.writer.error.localizedDescription ?: @"Write failed"}); }
        os_unfair_lock_unlock(&_lk);
    }
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)e { (void)s; rm_push(@{@"kind": @"stream_stopped", @"handle": @(self.handle), @"error": e.localizedDescription ?: @"Stream stopped"}); }
- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)c {
    (void)c; if ([o isKindOfClass:AVCaptureAudioDataOutput.class]) { [self appendAudio:sb mic:YES]; return; }
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb); if (!pb) return;
    CVPixelBufferRetain(pb); os_unfair_lock_lock(&_lk); if (_camBuf) CVPixelBufferRelease(_camBuf); _camBuf = pb; os_unfair_lock_unlock(&_lk);
}
- (void)setPaused:(BOOL)p {
    CMTime now = CMClockGetTime(CMClockGetHostTimeClock()); os_unfair_lock_lock(&_lk);
    if (p && !_paused) { _paused = YES; _pausedAt = now; _hasPausedAt = YES; }
    else if (!p && _paused) { if (_hasPausedAt) _pausedDur = CMTimeAdd(_pausedDur, CMTimeMaximum(kCMTimeZero, CMTimeSubtract(now, _pausedAt))); _paused = NO; _hasPausedAt = NO; _resumedAt = now; _hasResumedAt = YES; }
    os_unfair_lock_unlock(&_lk);
}
- (void)updateCamX:(double)x y:(double)y sz:(double)sz sh:(uint32_t)sh vis:(BOOL)vis {
    os_unfair_lock_lock(&_lk); _camX = x; _camY = y; _camSz = sz; _camShape = sh; _camVis = vis; os_unfair_lock_unlock(&_lk);
}
- (void)pushCursor:(double)t x:(double)x y:(double)y ib:(BOOL)ib btn:(uint64_t)btn {
    os_unfair_lock_lock(&_lk); _curX = x; _curY = y; _curIn = ib; _curBtn = btn;
    if (!_stopped && !_paused && _started && self.metaIn.isReadyForMoreMediaData) {
        CMTime mt = CMTimeAdd(_startT, CMTimeMakeWithSeconds(fmax(0, t), 600));
        if ((!CMTIME_IS_VALID(_lastMeta) || CMTimeCompare(mt, _lastMeta) > 0) && [self.metaAdaptor appendTimedMetadataGroup:rm_cursor_grp(ib, x, y, btn, mt)]) _lastMeta = mt;
    }
    os_unfair_lock_unlock(&_lk);
}
- (int32_t)stopDiscard:(BOOL)disc outPath:(uint8_t *)out cap:(size_t)cap {
    os_unfair_lock_lock(&_lk); _stopped = YES; BOOL hasF = _started && !_writeFailed; os_unfair_lock_unlock(&_lk);
    [self.micSess stopRunning]; [self.camSess stopRunning];
    if (self.stream) RM_WAIT(3, [self.stream stopCaptureWithCompletionHandler:^(NSError *e) { (void)e; dispatch_semaphore_signal(_sem); }]);
    if (disc || !hasF) { [self.writer cancelWriting]; if (self.outPath.length) [NSFileManager.defaultManager removeItemAtPath:self.outPath error:nil]; return 0; }
    [self.vidIn markAsFinished]; [self.micIn markAsFinished]; [self.sysIn markAsFinished]; [self.metaIn markAsFinished];
    RM_WAIT(15, [self.writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(_sem); }]);
    if (self.writer.status != AVAssetWriterStatusCompleted) { [NSFileManager.defaultManager removeItemAtPath:self.outPath error:nil]; return -1; }
    return (int32_t)rm_copy([self.outPath dataUsingEncoding:NSUTF8StringEncoding], out, cap);
}
- (BOOL)startWith:(NSDictionary *)c {
    NSString *mode = c[@"mode"] ?: @"display"; size_t w = [c[@"width"] unsignedLongValue], h = [c[@"height"] unsignedLongValue];
    self.outPath = c[@"output_path"] ?: @""; if (w < 2 || h < 2 || !self.outPath.length) return NO;
    _pad = [c[@"pad"] doubleValue]; _cornerR = [c[@"corner_radius"] doubleValue]; _shadow = [c[@"shadow_blur"] doubleValue];
    _r0 = [c[@"bg_r0"] doubleValue]; _g0 = [c[@"bg_g0"] doubleValue]; _b0 = [c[@"bg_b0"] doubleValue];
    _r1 = [c[@"bg_r1"] doubleValue]; _g1 = [c[@"bg_g1"] doubleValue]; _b1 = [c[@"bg_b1"] doubleValue]; _bgGrad = [c[@"bg_gradient"] boolValue];
    _outW = (w + (size_t)llround(_pad * 2)) & ~(size_t)1; _outH = (h + (size_t)llround(_pad * 2)) & ~(size_t)1;
    _camX = [c[@"cam_x"] doubleValue]; _camY = [c[@"cam_y"] doubleValue]; _camSz = [c[@"cam_size_px"] doubleValue];
    _camShape = [c[@"cam_shape"] unsignedIntValue]; _camVis = [c[@"cam_visible"] boolValue]; _camMir = [c[@"cam_mirrored"] boolValue];
    _hlClicks = [c[@"highlight_clicks"] boolValue]; self.wmText = c[@"watermark_text"] ?: @""; _wmPos = [c[@"watermark_pos"] unsignedIntValue];
    SCShareableContent *sc = rm_shareable(); SCContentFilter *f = sc ? rm_filter(sc, [mode isEqualToString:@"window"], [c[@"target_id"] unsignedIntValue], NULL) : nil;
    if (!f) return NO;
    SCStreamConfiguration *scfg = [SCStreamConfiguration new];
    scfg.width = w; scfg.height = h; scfg.minimumFrameInterval = CMTimeMake(1, MAX(1, [c[@"fps"] intValue]));
    scfg.pixelFormat = kCVPixelFormatType_32BGRA; scfg.showsCursor = [c[@"show_cursor"] boolValue];
    if ([mode isEqualToString:@"area"]) scfg.sourceRect = CGRectMake([c[@"crop_x"] doubleValue], [c[@"crop_y"] doubleValue], [c[@"crop_w"] doubleValue], [c[@"crop_h"] doubleValue]);
    BOOL capSys = [c[@"capture_system_audio"] boolValue];
    if (capSys) { scfg.capturesAudio = YES; scfg.excludesCurrentProcessAudio = YES; scfg.sampleRate = 48000; scfg.channelCount = 2; }
    [NSFileManager.defaultManager removeItemAtPath:self.outPath error:nil];
    if (!(self.writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:self.outPath] fileType:AVFileTypeMPEG4 error:nil])) return NO;
    AVVideoCodecType codec = [[c[@"codec"] lowercaseString] isEqualToString:@"hevc"] ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264;
    double q = [c[@"quality"] doubleValue]; NSInteger bps = [c[@"bitrate"] integerValue];
    NSDictionary *vs = @{AVVideoCodecKey: codec, AVVideoWidthKey: @(_outW), AVVideoHeightKey: @(_outH), AVVideoCompressionPropertiesKey: @{AVVideoQualityKey: @(q > 0 ? q : 0.7)}};
    if (![self.writer canApplyOutputSettings:vs forMediaType:AVMediaTypeVideo])
        vs = @{AVVideoCodecKey: codec, AVVideoWidthKey: @(_outW), AVVideoHeightKey: @(_outH), AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(bps > 0 ? bps : 8000000)}};
    if (!(self.vidIn = rm_add_in(self.writer, AVMediaTypeVideo, vs, NULL))) return NO;
    self.adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:self.vidIn
        sourcePixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(_outW), (id)kCVPixelBufferHeightKey: @(_outH)}];
    self.q = dispatch_queue_create("com.rselbach.reel.rec", DISPATCH_QUEUE_SERIAL);
    if ([c[@"capture_mic"] boolValue]) {
        AVCaptureAudioDataOutput *mo = [AVCaptureAudioDataOutput new];
        if ((self.micSess = rm_cap(AVMediaTypeAudio, c[@"mic_uid"] ?: @"", mo, self, self.q, nil)))
            self.micIn = rm_add_in(self.writer, AVMediaTypeAudio, [mo recommendedAudioSettingsForAssetWriterWithOutputFileType:AVFileTypeMPEG4] ?: rm_aac(), NULL);
    }
    if (capSys) self.sysIn = rm_add_in(self.writer, AVMediaTypeAudio, rm_aac(), NULL);
    CMFormatDescriptionRef mfd = [rm_cursor_grp(NO, 0, 0, 0, kCMTimeZero) copyFormatDescription];
    if (mfd) { self.metaIn = rm_add_in(self.writer, AVMediaTypeMetadata, nil, mfd); CFRelease(mfd); if (self.metaIn) self.metaAdaptor = [AVAssetWriterInputMetadataAdaptor assetWriterInputMetadataAdaptorWithAssetWriterInput:self.metaIn]; }
    if ([c[@"capture_camera"] boolValue]) self.camSess = rm_cap(AVMediaTypeVideo, c[@"camera_uid"] ?: @"", [AVCaptureVideoDataOutput new], self, self.q, AVCaptureSessionPresetHigh);
    if (![self.writer startWriting]) return NO;
    self.stream = [[SCStream alloc] initWithFilter:f configuration:scfg delegate:self];
    if (![self.stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.q error:nil]) return NO;
    if (capSys && ![self.stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self.q error:nil]) return NO;
    [self.micSess startRunning]; [self.camSess startRunning];
    __block BOOL ok = NO;
    RM_WAIT(5, [self.stream startCaptureWithCompletionHandler:^(NSError *se) { ok = (se == nil); dispatch_semaphore_signal(_sem); }]);
    if (!ok) { [self.micSess stopRunning]; [self.camSess stopRunning]; [self.writer cancelWriting]; }
    return ok;
}
@end

uint64_t reel_mac_recorder_start(const uint8_t *cfg, size_t len) {
    id p = rm_from_json(cfg, len); if (![p isKindOfClass:NSDictionary.class]) return 0;
    RMRecorder *r = [RMRecorder new]; uint64_t h = rm_put(r); r.handle = h;
    if (![r startWith:p]) { (void)rm_take(h); return 0; } return h;
}
int32_t reel_mac_recorder_set_paused(uint64_t h, uint32_t p) { RMRecorder *r = rm_get(h); if (!r) return -1; [r setPaused:p != 0]; return 0; }
int32_t reel_mac_recorder_update_camera(uint64_t h, double nx, double ny, double sz, uint32_t sh, uint32_t vis) { RMRecorder *r = rm_get(h); if (!r) return -1; [r updateCamX:nx y:ny sz:sz sh:sh vis:vis != 0]; return 0; }
int32_t reel_mac_recorder_push_cursor(uint64_t h, double t, double nx, double ny, uint32_t ib, uint64_t btn) { RMRecorder *r = rm_get(h); if (!r) return -1; [r pushCursor:t x:nx y:ny ib:ib != 0 btn:btn]; return 0; }
int32_t reel_mac_recorder_stop(uint64_t h, uint32_t disc, uint8_t *out, size_t cap) { RMRecorder *r = rm_take(h); return r ? [r stopDiscard:disc != 0 outPath:out cap:cap] : -1; }

static NSArray<AVAssetTrack *> *rm_tracks(AVAsset *a, AVMediaType mt) {
    __block NSArray<AVAssetTrack *> *ts = @[];
    RM_WAIT(10, [a loadTracksWithMediaType:mt completionHandler:^(NSArray<AVAssetTrack *> *t, NSError *e) { (void)e; if (t) ts = t; dispatch_semaphore_signal(_sem); }]);
    return ts;
}
static void rm_pipe_track(AVAssetReaderOutput *ro, AVAssetWriterInput *wi, AVAssetReader *r, AVAssetWriter *w) {
    __block BOOL done = NO; dispatch_queue_t q = dispatch_queue_create("com.rselbach.reel.mix", DISPATCH_QUEUE_SERIAL);
    RM_WAIT(-1, [wi requestMediaDataWhenReadyOnQueue:q usingBlock:^{
        if (done) return;
        while (wi.isReadyForMoreMediaData) {
            CMSampleBufferRef sb = (r.status == AVAssetReaderStatusReading && w.status == AVAssetWriterStatusWriting) ? [ro copyNextSampleBuffer] : NULL;
            if (!sb || ![wi appendSampleBuffer:sb]) { if (sb) CFRelease(sb); done = YES; [wi markAsFinished]; dispatch_semaphore_signal(_sem); return; }
            CFRelease(sb);
        }
    }]);
}
int32_t reel_mac_mix_audio(const uint8_t *in_p, size_t in_n, const uint8_t *out_p, size_t out_n, float mg, float sg, uint8_t *err, size_t cap) {
    NSURL *inURL = [NSURL fileURLWithPath:rm_str(in_p, in_n)], *outURL = [NSURL fileURLWithPath:rm_str(out_p, out_n)];
    AVURLAsset *asset = [AVURLAsset assetWithURL:inURL]; NSArray<AVAssetTrack *> *at = rm_tracks(asset, AVMediaTypeAudio);
    if (at.count <= 1) return 0;
    NSError *e = nil; [NSFileManager.defaultManager removeItemAtURL:outURL error:nil];
    AVAssetReader *rd = [AVAssetReader assetReaderWithAsset:asset error:&e]; AVAssetWriter *wr = [AVAssetWriter assetWriterWithURL:outURL fileType:AVFileTypeMPEG4 error:&e];
    if (!rd || !wr) return rm_err(e.localizedDescription ?: @"Mixer init failed", err, cap);
    NSMutableArray *pairs = [NSMutableArray new];
    for (AVMediaType mt in @[AVMediaTypeVideo, AVMediaTypeMetadata]) for (AVAssetTrack *t in rm_tracks(asset, mt)) {
        AVAssetReaderTrackOutput *ro = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:t outputSettings:nil]; ro.alwaysCopiesSampleData = NO;
        AVAssetWriterInput *wi = [AVAssetWriterInput assetWriterInputWithMediaType:mt outputSettings:nil sourceFormatHint:(__bridge CMFormatDescriptionRef)t.formatDescriptions.firstObject];
        wi.transform = t.preferredTransform;
        if (![rd canAddOutput:ro] || ![wr canAddInput:wi]) return rm_err(@"Cannot copy track", err, cap);
        [rd addOutput:ro]; [wr addInput:wi]; [pairs addObject:@[ro, wi]];
    }
    AVAssetReaderAudioMixOutput *mo = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:at audioSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO}];
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix]; NSMutableArray *ps = [NSMutableArray new];
    for (NSUInteger i = 0; i < at.count; i++) {
        AVMutableAudioMixInputParameters *ip = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:at[i]];
        float g = i == 0 ? mg : sg; [ip setVolume:isfinite(g) ? fminf(fmaxf(g, 0.f), 2.f) : 1.f atTime:kCMTimeZero]; [ps addObject:ip];
    }
    mix.inputParameters = ps; mo.audioMix = mix;
    AVAssetWriterInput *ai = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:rm_aac()];
    if (![rd canAddOutput:mo] || ![wr canAddInput:ai]) return rm_err(@"Cannot add audio mix", err, cap);
    [rd addOutput:mo]; [wr addInput:ai]; [pairs addObject:@[mo, ai]];
    if (![rd startReading] || ![wr startWriting]) { [rd cancelReading]; return rm_err(@"Cannot start mix", err, cap); }
    [wr startSessionAtSourceTime:kCMTimeZero];
    dispatch_group_t grp = dispatch_group_create();
    for (NSArray *p in pairs) dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ rm_pipe_track(p[0], p[1], rd, wr); });
    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    RM_WAIT(30, [wr finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(_sem); }]);
    if (rd.status == AVAssetReaderStatusFailed || wr.status != AVAssetWriterStatusCompleted) {
        [NSFileManager.defaultManager removeItemAtURL:outURL error:nil]; return rm_err(wr.error.localizedDescription ?: rd.error.localizedDescription ?: @"Mix failed", err, cap);
    }
    return 0;
}

// --- Playback & Export ---

static AVAssetImageGenerator *rm_gen(AVAsset *a) {
    AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:a];
    g.appliesPreferredTrackTransform = YES; g.requestedTimeToleranceBefore = g.requestedTimeToleranceAfter = kCMTimeZero; return g;
}
static CGImageRef rm_gen_frame(AVAssetImageGenerator *g, double t_s) {
    __block CGImageRef cgi = NULL;
    RM_WAIT(5, [g generateCGImageAsynchronouslyForTime:CMTimeMakeWithSeconds(fmax(0.0, t_s), 600) completionHandler:^(CGImageRef im, CMTime at, NSError *e) {
        (void)at; (void)e; if (im) cgi = CGImageRetain(im); dispatch_semaphore_signal(_sem);
    }]);
    if (!cgi && t_s <= 0.05) {
        g.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.5, 600);
        RM_WAIT(5, [g generateCGImageAsynchronouslyForTime:kCMTimeZero completionHandler:^(CGImageRef im, CMTime at, NSError *e) {
            (void)at; (void)e; if (im) cgi = CGImageRetain(im); dispatch_semaphore_signal(_sem);
        }]);
        g.requestedTimeToleranceAfter = kCMTimeZero;
    }
    return cgi;
}

@interface RMPlayer : NSObject
@property (nonatomic, strong) AVAssetImageGenerator *gen; @property (nonatomic, strong) AVPlayer *player; @property (nonatomic, strong) CIContext *ci;
@end
@implementation RMPlayer @end

static NSArray *rm_load_cursor(AVURLAsset *asset) {
    NSMutableArray *out = [NSMutableArray new];
    for (AVAssetTrack *t in rm_tracks(asset, AVMediaTypeMetadata)) {
        AVAssetReader *r = [AVAssetReader assetReaderWithAsset:asset error:nil];
        AVAssetReaderTrackOutput *o = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:t outputSettings:nil];
        if (!r || ![r canAddOutput:o]) continue;
        [r addOutput:o]; AVAssetReaderOutputMetadataAdaptor *ad = [AVAssetReaderOutputMetadataAdaptor assetReaderOutputMetadataAdaptorWithAssetReaderTrackOutput:o];
        if (![r startReading]) continue;
        for (AVTimedMetadataGroup *g = [ad nextTimedMetadataGroup]; g; g = [ad nextTimedMetadataGroup])
            for (AVMetadataItem *it in g.items) {
                if (![it.identifier isEqualToString:@"mdta/com.rselbach.reel.cursor.v1"] || ![it.value isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *dv = (NSDictionary *)it.value; double ts = CMTimeGetSeconds(g.timeRange.start); if (!isfinite(ts)) continue;
                id pos = dv[@"position"]; BOOL ib = [pos isKindOfClass:NSDictionary.class];
                [out addObject:@{@"t_s": @(ts), @"in_bounds": @(ib), @"x": ib ? (pos[@"x"] ?: @0.5) : @0.0, @"y": ib ? (pos[@"y"] ?: @0.5) : @0.0, @"buttons": dv[@"pressedButtons"] ?: @0}];
            }
    }
    return out;
}
uint64_t reel_mac_player_open(const uint8_t *p, size_t n, uint8_t *out_meta, size_t cap, uint64_t *out_meta_len) {
    NSURL *url = [NSURL fileURLWithPath:rm_str(p, n)];
    if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) return 0;
    AVURLAsset *asset = [AVURLAsset assetWithURL:url]; AVAssetTrack *vt = rm_tracks(asset, AVMediaTypeVideo).firstObject;
    if (!vt) return 0;
    CGSize nat = CGSizeApplyAffineTransform(vt.naturalSize, vt.preferredTransform); double dur = CMTimeGetSeconds(asset.duration);
    RMPlayer *pl = [RMPlayer new]; pl.gen = rm_gen(asset); pl.player = [AVPlayer playerWithURL:url];
    pl.ci = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
    uint64_t ml = rm_copy(rm_to_json(@{@"duration_s": @(isfinite(dur) ? dur : 0.0), @"width": @((uint32_t)llround(fabs(nat.width))),
        @"height": @((uint32_t)llround(fabs(nat.height))), @"fps": @(vt.nominalFrameRate > 0 ? vt.nominalFrameRate : 30.0),
        @"has_audio": @((BOOL)(rm_tracks(asset, AVMediaTypeAudio).count > 0)), @"cursor_samples": rm_load_cursor(asset)}), out_meta, cap);
    if (out_meta_len) *out_meta_len = ml;
    return rm_put(pl);
}
int32_t reel_mac_player_seek_and_frame(uint64_t h, double t_s, double zx, double zy, double zw, double zh, uint8_t *out, size_t cap, uint32_t *ow, uint32_t *oh) {
    RMPlayer *pl = rm_get(h); CGImageRef cgi = (pl && ow && oh) ? rm_gen_frame(pl.gen, t_s) : NULL;
    if (!cgi) return -1;
    if (zw > 0.0 && zh > 0.0 && (zw < 0.9999 || zh < 0.9999)) {
        CIImage *src = [CIImage imageWithCGImage:cgi]; CGSize sz = src.extent.size;
        CGRect crop = CGRectMake(zx * sz.width, zy * sz.height, zw * sz.width, zh * sz.height);
        CIImage *z = [rm_tx([[src imageByClampingToExtent] imageByCroppingToRect:crop], -crop.origin.x, -crop.origin.y)
                      imageByApplyingTransform:CGAffineTransformMakeScale(sz.width / crop.size.width, sz.height / crop.size.height)];
        CGImageRef sc = [pl.ci createCGImage:z fromRect:CGRectMake(0, 0, sz.width, sz.height)];
        CGImageRelease(cgi); cgi = sc; if (!cgi) return -1;
    }
    int32_t rc = rm_cg_pixels(cgi, YES, out, cap, ow, oh); CGImageRelease(cgi); return rc;
}
int32_t reel_mac_player_set_audio(uint64_t h, uint32_t play, float rate, float vol, uint32_t muted, double seek_t) {
    RMPlayer *pl = rm_get(h); if (!pl) return -1;
    if (seek_t >= 0.0) [pl.player seekToTime:CMTimeMakeWithSeconds(seek_t, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    pl.player.volume = vol; pl.player.muted = muted != 0; if (play) pl.player.rate = rate; else [pl.player pause]; return 0;
}
int32_t reel_mac_player_close(uint64_t h) { RMPlayer *pl = rm_take(h); if (!pl) return -1; [pl.player pause]; [pl.gen cancelAllCGImageGeneration]; return 0; }

static CIImage *rm_zoom_ci(CIImage *src, double t, NSArray *spans, CGSize target) {
    CGSize sz = src.extent.size; CGRect outR = CGRectMake(0, 0, target.width, target.height);
    CIImage *norm = rm_tx(src, -src.extent.origin.x, -src.extent.origin.y);
    for (NSDictionary *sp in spans) {
        double os = [sp[@"out_start"] doubleValue], oe = [sp[@"out_end"] doubleValue]; if (t < os || t >= oe) continue;
        double ss = [sp[@"src_start"] doubleValue], se = [sp[@"src_end"] doubleValue], dur = se - ss; if (dur <= 0) continue;
        double st = [sp[@"src_at_start"] doubleValue] + (t - os), ramp = fmin([sp[@"ramp_s"] doubleValue], dur / 2.0);
        double p = fmax(0, fmin(1, fmin((st - ss) / fmax(ramp, 1e-4), (se - st) / fmax(ramp, 1e-4))));
        double sc = 1.0 + ([sp[@"scale"] doubleValue] - 1.0) * (p * p * (3.0 - 2.0 * p));
        double cw = sz.width / sc, ch = sz.height / sc;
        double cx = fmin(fmax([sp[@"focus_x"] doubleValue] * sz.width - cw / 2.0, 0.0), sz.width - cw);
        double cy = fmin(fmax([sp[@"focus_y"] doubleValue] * sz.height - ch / 2.0, 0.0), sz.height - ch);
        CGAffineTransform tr = CGAffineTransformConcat(CGAffineTransformMakeTranslation(-cx, -cy), CGAffineTransformMakeScale(target.width / cw, target.height / ch));
        return [[[norm imageByClampingToExtent] imageByApplyingTransform:tr] imageByCroppingToRect:outR];
    }
    return [[[norm imageByClampingToExtent] imageByApplyingTransform:CGAffineTransformMakeScale(target.width / fmax(1, sz.width), target.height / fmax(1, sz.height))] imageByCroppingToRect:outR];
}

@interface RMExporter : NSObject { @public atomic_bool _cancelled; }
@property (nonatomic) uint64_t handle; @property (nonatomic, strong) AVAssetExportSession *session;
@end
@implementation RMExporter @end

uint64_t reel_mac_export_start(const uint8_t *pj, size_t n) {
    id parsed = rm_from_json(pj, n); if (![parsed isKindOfClass:NSDictionary.class]) return 0;
    NSDictionary *plan = parsed;
    NSString *srcP = plan[@"source_path"] ?: @"", *outP = plan[@"output_path"] ?: @"", *mode = plan[@"mode"] ?: @"edited";
    if (!srcP.length || !outP.length) return 0;
    RMExporter *ex = [RMExporter new]; uint64_t h = rm_put(ex); ex.handle = h;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *srcURL = [NSURL fileURLWithPath:srcP], *outURL = [NSURL fileURLWithPath:outP];
        AVURLAsset *asset = [AVURLAsset assetWithURL:srcURL];
        NSArray *spans = [plan[@"zoom_spans"] isKindOfClass:NSArray.class] ? plan[@"zoom_spans"] : @[];
        if ([mode isEqualToString:@"gif"]) {
            NSArray *times = [plan[@"gif_times"] isKindOfClass:NSArray.class] ? plan[@"gif_times"] : @[];
            double delay = [plan[@"gif_delay_s"] doubleValue] > 0 ? [plan[@"gif_delay_s"] doubleValue] : 1.0 / 12.0;
            double maxDim = [plan[@"gif_max_dim"] doubleValue] > 0 ? [plan[@"gif_max_dim"] doubleValue] : 800.0;
            AVAssetImageGenerator *gen = rm_gen(asset); if (!spans.count) gen.maximumSize = CGSizeMake(maxDim, maxDim);
            CIContext *ci = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}]; NSMutableData *buf = [NSMutableData new];
            CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)buf, (__bridge CFStringRef)UTTypeGIF.identifier, times.count, NULL);
            if (!dst) { rm_push(@{@"kind": @"export_failed", @"handle": @(h), @"message": @"Cannot create GIF"}); return; }
            CGImageDestinationSetProperties(dst, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFLoopCount: @0}});
            NSDictionary *fp = @{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFDelayTime: @(delay)}};
            for (NSUInteger i = 0; i < times.count; i++) {
                if (atomic_load(&ex->_cancelled)) { CFRelease(dst); rm_push(@{@"kind": @"export_cancelled", @"handle": @(h)}); return; }
                double ts = [times[i] doubleValue]; CGImageRef cgi = rm_gen_frame(gen, ts);
                if (!cgi) { CFRelease(dst); rm_push(@{@"kind": @"export_failed", @"handle": @(h), @"message": @"GIF frame failed"}); return; }
                if (spans.count) {
                    CIImage *im = [CIImage imageWithCGImage:cgi];
                    double sc = fmin(1.0, fmin(maxDim / fmax(1, im.extent.size.width), maxDim / fmax(1, im.extent.size.height)));
                    CGSize tsz = CGSizeMake(fmax(1, round(im.extent.size.width * sc)), fmax(1, round(im.extent.size.height * sc)));
                    CGImageRef zi = [ci createCGImage:rm_zoom_ci(im, ts, spans, tsz) fromRect:CGRectMake(0, 0, tsz.width, tsz.height)];
                    CGImageRelease(cgi); cgi = zi;
                }
                if (cgi) { CGImageDestinationAddImage(dst, cgi, (__bridge CFDictionaryRef)fp); CGImageRelease(cgi); }
                rm_push(@{@"kind": @"export_progress", @"handle": @(h), @"fraction": @(0.95 * (double)(i + 1) / fmax(1, (double)times.count))});
            }
            BOOL ok = !atomic_load(&ex->_cancelled) && CGImageDestinationFinalize(dst) && [buf writeToURL:outURL atomically:YES]; CFRelease(dst);
            if (atomic_load(&ex->_cancelled)) rm_push(@{@"kind": @"export_cancelled", @"handle": @(h)});
            else if (ok) { rm_push(@{@"kind": @"export_progress", @"handle": @(h), @"fraction": @1.0}); rm_push(@{@"kind": @"export_done", @"handle": @(h), @"path": outP}); }
            else rm_push(@{@"kind": @"export_failed", @"handle": @(h), @"message": @"GIF write failed"});
            return;
        }
        NSArray *ranges = [plan[@"kept_ranges"] isKindOfClass:NSArray.class] ? plan[@"kept_ranges"] : @[];
        AVAsset *ea = asset; CMTimeRange single = kCMTimeRangeInvalid;
        if (ranges.count == 1 && !spans.count) single = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds([ranges[0][0] doubleValue], 600), CMTimeMakeWithSeconds([ranges[0][1] doubleValue], 600));
        else if (ranges.count > 0) {
            AVMutableComposition *comp = [AVMutableComposition composition]; CMTime cur = kCMTimeZero;
            for (NSArray *r in ranges) {
                CMTimeRange tr = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds([r[0] doubleValue], 600), CMTimeMakeWithSeconds([r[1] doubleValue], 600));
                RM_WAIT(10, [comp insertTimeRange:tr ofAsset:asset atTime:cur completionHandler:^(NSError *e) { (void)e; dispatch_semaphore_signal(_sem); }]);
                cur = CMTimeAdd(cur, tr.duration);
            }
            ea = comp;
        }
        NSString *preset = [mode isEqualToString:@"passthrough"] ? AVAssetExportPresetPassthrough : ([mode isEqualToString:@"1080p"] ? AVAssetExportPreset1920x1080 : ([mode isEqualToString:@"720p"] ? AVAssetExportPreset1280x720 : AVAssetExportPresetHighestQuality));
        AVAssetExportSession *sess = [AVAssetExportSession exportSessionWithAsset:ea presetName:preset];
        if (!sess) { rm_push(@{@"kind": @"export_failed", @"handle": @(h), @"message": @"Preset unavailable"}); return; }
        ex.session = sess; [NSFileManager.defaultManager removeItemAtURL:outURL error:nil];
        sess.outputURL = outURL; sess.outputFileType = AVFileTypeMPEG4;
        if (CMTIMERANGE_IS_VALID(single)) sess.timeRange = single;
        if (spans.count) {
            __block AVVideoComposition *vc = nil;
            RM_WAIT(10, [AVVideoComposition videoCompositionWithAsset:ea applyingCIFiltersWithHandler:^(AVAsynchronousCIImageFilteringRequest *req) {
                [req finishWithImage:rm_zoom_ci(req.sourceImage, CMTimeGetSeconds(req.compositionTime), spans, req.sourceImage.extent.size) context:nil];
            } completionHandler:^(AVVideoComposition *v, NSError *e) { (void)e; vc = v; dispatch_semaphore_signal(_sem); }]);
            sess.videoComposition = vc;
        }
        dispatch_semaphore_t dsem = dispatch_semaphore_create(0);
        [sess exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(dsem); }];
        while (dispatch_semaphore_wait(dsem, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0) {
            if (atomic_load(&ex->_cancelled)) [sess cancelExport];
            rm_push(@{@"kind": @"export_progress", @"handle": @(h), @"fraction": @(sess.progress)});
        }
        if (sess.status == AVAssetExportSessionStatusCompleted) { rm_push(@{@"kind": @"export_progress", @"handle": @(h), @"fraction": @1.0}); rm_push(@{@"kind": @"export_done", @"handle": @(h), @"path": outP}); }
        else if (sess.status == AVAssetExportSessionStatusCancelled || atomic_load(&ex->_cancelled)) { [NSFileManager.defaultManager removeItemAtURL:outURL error:nil]; rm_push(@{@"kind": @"export_cancelled", @"handle": @(h)}); }
        else { [NSFileManager.defaultManager removeItemAtURL:outURL error:nil]; rm_push(@{@"kind": @"export_failed", @"handle": @(h), @"message": sess.error.localizedDescription ?: @"Export failed"}); }
    });
    return h;
}
int32_t reel_mac_export_cancel(uint64_t h) { RMExporter *e = rm_get(h); if (!e) return -1; atomic_store(&e->_cancelled, true); [e.session cancelExport]; return 0; }
int32_t reel_mac_export_close(uint64_t h) { RMExporter *e = rm_take(h); if (!e) return -1; atomic_store(&e->_cancelled, true); [e.session cancelExport]; return 0; }
