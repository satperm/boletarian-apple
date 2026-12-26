// The game's window on macOS (lib.rs): Cocoa on the main thread, a CAMetalLayer-backed view, its
// events as Win32 messages.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <CoreAudio/CoreAudio.h>
#include <stdatomic.h>
#include <pthread.h>

typedef void (*msg_fn)(uint32_t, uintptr_t, intptr_t);
typedef void (*raw_fn)(int32_t, int32_t, uint32_t, uint32_t, int32_t);

enum {
    WM_SIZE = 0x0005, WM_ACTIVATE = 0x0006, WM_KILLFOCUS = 0x0008, WM_CLOSE = 0x0010,
    WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_CHAR = 0x0102, WM_SYSKEYDOWN = 0x0104, WM_SYSKEYUP = 0x0105,
    WM_MOUSEMOVE = 0x0200, WM_LBUTTONDOWN = 0x0201, WM_LBUTTONUP = 0x0202, WM_RBUTTONDOWN = 0x0204,
    WM_RBUTTONUP = 0x0205, WM_MBUTTONDOWN = 0x0207, WM_MBUTTONUP = 0x0208, WM_MOUSEWHEEL = 0x020A,
    WM_XBUTTONDOWN = 0x020B, WM_XBUTTONUP = 0x020C,
};

static msg_fn g_msg;
static raw_fn g_raw;
static NSWindow *g_win;
static CAMetalLayer *g_layer;
static BOOL g_captured;
static uint32_t g_mods; // device-dependent modifier bits down

static void post(uint32_t m, uintptr_t wp, intptr_t lp) {
    if (g_msg) g_msg(m, wp, lp);
}

// A Mac key code's Windows virtual key, scan code and extended bit.
typedef struct {
    uint8_t vk, scan, ext;
} Key;

static Key key_of(unsigned short code) {
    static const uint8_t VK[128] = {
        [0x00] = 'A', [0x01] = 'S', [0x02] = 'D', [0x03] = 'F', [0x04] = 'H', [0x05] = 'G', [0x06] = 'Z', [0x07] = 'X',
        [0x08] = 'C', [0x09] = 'V', [0x0B] = 'B', [0x0C] = 'Q', [0x0D] = 'W', [0x0E] = 'E', [0x0F] = 'R', [0x10] = 'Y',
        [0x11] = 'T', [0x12] = '1', [0x13] = '2', [0x14] = '3', [0x15] = '4', [0x16] = '6', [0x17] = '5', [0x18] = 0xBB,
        [0x19] = '9', [0x1A] = '7', [0x1B] = 0xBD, [0x1C] = '8', [0x1D] = '0', [0x1E] = 0xDD, [0x1F] = 'O', [0x20] = 'U',
        [0x21] = 0xDB, [0x22] = 'I', [0x23] = 'P', [0x24] = 0x0D, [0x25] = 'L', [0x26] = 'J', [0x27] = 0xDE, [0x28] = 'K',
        [0x29] = 0xBA, [0x2A] = 0xDC, [0x2B] = 0xBC, [0x2C] = 0xBF, [0x2D] = 'N', [0x2E] = 'M', [0x2F] = 0xBE, [0x30] = 0x09,
        [0x31] = 0x20, [0x32] = 0xC0, [0x33] = 0x08, [0x35] = 0x1B, [0x36] = 0x5C, [0x37] = 0x5B, [0x38] = 0x10, [0x39] = 0x14,
        [0x3A] = 0x12, [0x3B] = 0x11, [0x3C] = 0x10, [0x3D] = 0x12, [0x3E] = 0x11,
        [0x41] = 0x6E, [0x43] = 0x6A, [0x45] = 0x6B, [0x4B] = 0x6F, [0x4C] = 0x0D, [0x4E] = 0x6D,
        [0x52] = 0x60, [0x53] = 0x61, [0x54] = 0x62, [0x55] = 0x63, [0x56] = 0x64, [0x57] = 0x65, [0x58] = 0x66, [0x59] = 0x67,
        [0x5B] = 0x68, [0x5C] = 0x69,
        [0x60] = 0x74, [0x61] = 0x75, [0x62] = 0x76, [0x63] = 0x72, [0x64] = 0x77, [0x65] = 0x78, [0x67] = 0x7A, [0x6D] = 0x79,
        [0x6F] = 0x7B, [0x73] = 0x24, [0x74] = 0x21, [0x75] = 0x2E, [0x76] = 0x73, [0x77] = 0x23, [0x78] = 0x71, [0x79] = 0x22,
        [0x7A] = 0x70, [0x7B] = 0x25, [0x7C] = 0x27, [0x7D] = 0x28, [0x7E] = 0x26,
    };
    Key k = {code < 128 ? VK[code] : 0, 0, 0};
    switch (code) {
    case 0x38: k.scan = 0x2A; break;                // left shift
    case 0x3C: k.scan = 0x36; break;                // right shift
    case 0x3E: case 0x3D: case 0x4C: k.ext = 1; break; // right ctrl, right option, keypad enter
    case 0x7B: case 0x7C: case 0x7D: case 0x7E: case 0x73: case 0x74: case 0x75: case 0x77: case 0x79: k.ext = 1; break;
    }
    return k;
}

static intptr_t key_lp(Key k, BOOL up, BOOL repeat) {
    intptr_t lp = 1 | ((intptr_t)k.scan << 16) | ((intptr_t)k.ext << 24);
    if (repeat || up) lp |= (intptr_t)1 << 30;
    if (up) lp |= (intptr_t)1 << 31;
    return lp;
}

static BOOL alt_down(void) { return (g_mods & (0x20 | 0x40)) != 0; }

static void key(NSEvent *e, BOOL up) {
    Key k = key_of(e.keyCode);
    if (!k.vk) return;
    uint32_t m = alt_down() ? (up ? WM_SYSKEYUP : WM_SYSKEYDOWN) : (up ? WM_KEYUP : WM_KEYDOWN);
    post(m, k.vk, key_lp(k, up, !up && e.isARepeat));
    if (!up && !alt_down()) {
        // (Typed text for the system text box.)
        NSString *s = e.characters;
        for (NSUInteger i = 0; i < s.length; i++) {
            unichar ch = [s characterAtIndex:i];
            if (ch >= 0x20 && ch < 0xF700) post(WM_CHAR, ch, key_lp(k, NO, e.isARepeat));
            else if (ch == 0x0D || ch == 0x08 || ch == 0x1B) post(WM_CHAR, ch, key_lp(k, NO, e.isARepeat));
        }
    }
}

static intptr_t mouse_lp(NSView *v, NSEvent *e) {
    NSPoint p = [v convertPoint:e.locationInWindow fromView:nil];
    p = [v convertPointToBacking:p];
    NSSize s = [v convertSizeToBacking:v.bounds.size];
    int x = (int)p.x, y = (int)(s.height - p.y); // (top-left origin, as Windows)
    return (intptr_t)((uint16_t)x | ((uint32_t)(uint16_t)y << 16));
}

@interface DsView : NSView
@end

@implementation DsView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (CALayer *)makeBackingLayer { return g_layer; }

- (void)keyDown:(NSEvent *)e {
    if ((e.modifierFlags & NSEventModifierFlagCommand)) {
        if (e.keyCode == 0x0C) post(WM_CLOSE, 0, 0); // Cmd+Q
        if (e.keyCode == 0x03 || e.keyCode == 0x24) [g_win toggleFullScreen:nil]; // Cmd+F, Cmd+Return
        return;
    }
    // (Alt+Return: full screen, as on Windows; the game does not see it.)
    if ((e.modifierFlags & NSEventModifierFlagOption) && e.keyCode == 0x24) {
        if (!e.isARepeat) [g_win toggleFullScreen:nil];
        return;
    }
    key(e, NO);
}
- (void)keyUp:(NSEvent *)e { key(e, YES); }

- (void)flagsChanged:(NSEvent *)e {
    // (Which modifier, and whether it went down: the device-dependent bits.)
    static const struct { unsigned short code; uint32_t bit; } M[] = {
        {0x38, 0x02}, {0x3C, 0x04}, {0x3B, 0x01}, {0x3E, 0x2000}, {0x3A, 0x20}, {0x3D, 0x40},
    };
    uint32_t now = (uint32_t)(e.modifierFlags & 0xFFFF);
    for (size_t i = 0; i < sizeof M / sizeof M[0]; i++) {
        if (M[i].code != e.keyCode) continue;
        BOOL down = (now & M[i].bit) != 0;
        BOOL alt = M[i].bit == 0x20 || M[i].bit == 0x40;
        Key k = key_of(e.keyCode);
        g_mods = down ? (g_mods | M[i].bit) : (g_mods & ~M[i].bit);
        uint32_t m = (alt || alt_down()) ? (down ? WM_SYSKEYDOWN : WM_SYSKEYUP) : (down ? WM_KEYDOWN : WM_KEYUP);
        post(m, k.vk, key_lp(k, !down, NO));
    }
}

- (void)moved:(NSEvent *)e {
    if (g_captured) {
        if (g_raw) g_raw((int32_t)lround(e.deltaX), (int32_t)lround(e.deltaY), 0, 0, 0);
    } else {
        post(WM_MOUSEMOVE, 0, mouse_lp(self, e));
    }
}
- (void)mouseMoved:(NSEvent *)e { [self moved:e]; }
- (void)mouseDragged:(NSEvent *)e { [self moved:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self moved:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self moved:e]; }

- (void)button:(NSEvent *)e bit:(uint32_t)bit down:(BOOL)down {
    static const uint32_t D[5] = {WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN, WM_XBUTTONDOWN, WM_XBUTTONDOWN};
    static const uint32_t U[5] = {WM_LBUTTONUP, WM_RBUTTONUP, WM_MBUTTONUP, WM_XBUTTONUP, WM_XBUTTONUP};
    uintptr_t wp = bit >= 3 ? ((uintptr_t)(bit - 2) << 16) : 0;
    post(down ? D[bit] : U[bit], wp, mouse_lp(self, e));
    if (g_raw && g_captured) g_raw(0, 0, down ? 1u << bit : 0, down ? 0 : 1u << bit, 0);
}
- (void)mouseDown:(NSEvent *)e { [self button:e bit:0 down:YES]; }
- (void)mouseUp:(NSEvent *)e { [self button:e bit:0 down:NO]; }
- (void)rightMouseDown:(NSEvent *)e { [self button:e bit:1 down:YES]; }
- (void)rightMouseUp:(NSEvent *)e { [self button:e bit:1 down:NO]; }
- (void)otherMouseDown:(NSEvent *)e { uint32_t b = e.buttonNumber == 2 ? 2 : e.buttonNumber == 3 ? 3 : 4; [self button:e bit:b down:YES]; }
- (void)otherMouseUp:(NSEvent *)e { uint32_t b = e.buttonNumber == 2 ? 2 : e.buttonNumber == 3 ? 3 : 4; [self button:e bit:b down:NO]; }

- (void)scrollWheel:(NSEvent *)e {
    double d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 10.0 : e.scrollingDeltaY;
    int32_t units = (int32_t)lround(d * 120.0);
    if (!units) return;
    post(WM_MOUSEWHEEL, (uintptr_t)(uint16_t)(int16_t)units << 16, mouse_lp(self, e));
    if (g_raw && g_captured) g_raw(0, 0, 0, 0, units);
}
@end

static void send_size(void) {
    NSView *v = g_win.contentView;
    NSSize s = [v convertSizeToBacking:v.bounds.size];
    g_layer.drawableSize = s;
    uint32_t w = (uint32_t)s.width, h = (uint32_t)s.height;
    post(WM_SIZE, g_win.miniaturized ? 1 : 0, (intptr_t)((w & 0xFFFF) | ((h & 0xFFFF) << 16)));
}

@interface DsDelegate : NSObject <NSWindowDelegate, NSApplicationDelegate>
@end

@implementation DsDelegate
- (BOOL)windowShouldClose:(NSWindow *)w {
    post(WM_CLOSE, 0, 0);
    return NO;
}
- (void)windowDidResize:(NSNotification *)n { send_size(); }
- (void)windowDidChangeBackingProperties:(NSNotification *)n {
    g_layer.contentsScale = g_win.backingScaleFactor;
    send_size();
}
- (void)windowDidBecomeKey:(NSNotification *)n { post(WM_ACTIVATE, 1, 0); }
- (void)windowDidResignKey:(NSNotification *)n {
    g_mods = 0;
    post(WM_ACTIVATE, 0, 0);
    post(WM_KILLFOCUS, 0, 0);
}
- (void)windowDidMiniaturize:(NSNotification *)n { send_size(); }
- (void)windowDidDeminiaturize:(NSNotification *)n { send_size(); }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a {
    post(WM_CLOSE, 0, 0);
    return NSTerminateCancel;
}
@end

static DsDelegate *g_delegate;

typedef struct {
    void (*body)(void *);
    void *arg;
} Body;

static void *body_main(void *p) {
    Body b = *(Body *)p;
    free(p);
    b.body(b.arg);
    exit(0);
}

void dsmw_run(void (*body)(void *), void *arg, size_t stack) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        g_delegate = [DsDelegate new];
        NSApp.delegate = g_delegate;
        // (No Dock icon until the window opens.)
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        Body *b = malloc(sizeof *b);
        b->body = body;
        b->arg = arg;
        pthread_attr_t at;
        pthread_attr_init(&at);
        pthread_attr_setstacksize(&at, stack);
        pthread_t t;
        if (pthread_create(&t, &at, body_main, b) != 0) {
            fprintf(stderr, "macwin: the game's thread could not start\n");
            exit(1);
        }
        pthread_attr_destroy(&at);
        [NSApp run];
    }
    exit(0);
}

// The Dock's icon: a picture of the player's own game files (sce_sys/icon0.png) in the shape of macOS's icons.
void dsmw_icon(const uint8_t *png, size_t n) {
    NSData *d = [NSData dataWithBytes:png length:n];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSImage *im = [[NSImage alloc] initWithData:d];
        if (!im) return;
        NSApp.applicationIconImage = [NSImage imageWithSize:NSMakeSize(512, 512) flipped:NO drawingHandler:^BOOL(NSRect r) {
            NSRect t = NSMakeRect(50, 50, 412, 412);
            [[NSBezierPath bezierPathWithRoundedRect:t xRadius:93 yRadius:93] addClip];
            [im drawInRect:t];
            return YES;
        }];
    });
}

void *dsmw_open(const char *title, uint32_t w, uint32_t h, msg_fn msg, raw_fn raw, uint32_t *out_w, uint32_t *out_h) {
    g_msg = msg;
    g_raw = raw;
    NSString *t = [NSString stringWithUTF8String:title ? title : ""];
    __block void *ret = NULL;
    dispatch_sync(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            GCController.shouldMonitorBackgroundEvents = YES;
            // A menu with Quit (Cmd+Q).
            NSMenu *bar = [NSMenu new];
            NSMenuItem *appItem = [NSMenuItem new];
            [bar addItem:appItem];
            NSMenu *app = [NSMenu new];
            [app addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
            appItem.submenu = app;
            NSMenuItem *viewItem = [NSMenuItem new];
            [bar addItem:viewItem];
            NSMenu *view = [[NSMenu alloc] initWithTitle:@"View"];
            NSMenuItem *fs = [view addItemWithTitle:@"Toggle Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
            fs.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
            viewItem.submenu = view;
            NSApp.mainMenu = bar;

            g_layer = [CAMetalLayer layer];
            g_layer.device = MTLCreateSystemDefaultDevice();
            g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            g_layer.framebufferOnly = NO;
            g_layer.maximumDrawableCount = 3;
            g_layer.opaque = YES;
            NSRect r = NSMakeRect(0, 0, w, h);
            g_win = [[NSWindow alloc] initWithContentRect:r
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
            g_win.title = t;
            g_win.delegate = g_delegate;
            g_win.acceptsMouseMovedEvents = YES;
            g_win.releasedWhenClosed = NO;
            g_win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
            DsView *v = [[DsView alloc] initWithFrame:r];
            v.wantsLayer = YES;
            g_win.contentView = v;
            g_layer.contentsScale = g_win.backingScaleFactor;
            NSSize s = [v convertSizeToBacking:v.bounds.size];
            g_layer.drawableSize = s;
            *out_w = (uint32_t)s.width;
            *out_h = (uint32_t)s.height;
            [g_win center];
            [g_win makeKeyAndOrderFront:nil];
            [g_win makeFirstResponder:v];
            [NSApp activateIgnoringOtherApps:YES];
            // (Full screen at the start unless DS_FULLSCREEN=0: its own Space, where macOS turns
            // on Game Mode for a games-category app bundle, scripts/macos/make_app.sh.)
            const char *fsv = getenv("DS_FULLSCREEN");
            if (!(fsv && !strcmp(fsv, "0"))) [g_win toggleFullScreen:nil];
            ret = (__bridge void *)g_layer;
        }
    });
    return ret;
}

void dsmw_capture(bool on) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (on == g_captured) return;
        g_captured = on;
        if (on) {
            [NSCursor hide];
            CGAssociateMouseAndMouseCursorPosition(false);
        } else {
            CGAssociateMouseAndMouseCursorPosition(true);
            [NSCursor unhide];
        }
    });
}

void dsmw_set_title(const char *title) {
    NSString *t = [NSString stringWithUTF8String:title ? title : ""];
    dispatch_async(dispatch_get_main_queue(), ^{
        g_win.title = t;
    });
}

// The shader preparation's progress over the game's picture (`dsmw_progress`): a label and a
// bar at the bottom centre; a negative fraction takes it away. Shown only while a cold cache is
// filled, as the window is composited while it is up.
static NSView *g_prog;
static NSTextField *g_prog_label;
static NSProgressIndicator *g_prog_bar;
void dsmw_progress(const char *text, double frac) {
    NSString *t = [NSString stringWithUTF8String:text ? text : ""];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_win) return;
        NSView *cv = g_win.contentView;
        if (frac < 0) {
            [g_prog removeFromSuperview];
            g_prog = nil;
            return;
        }
        if (!g_prog) {
            g_prog = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 460, 64)];
            g_prog.wantsLayer = YES;
            g_prog.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.6].CGColor;
            g_prog.layer.cornerRadius = 10;
            g_prog_label = [NSTextField labelWithString:@""];
            g_prog_label.frame = NSMakeRect(16, 32, 428, 22);
            g_prog_label.textColor = NSColor.whiteColor;
            g_prog_label.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
            g_prog_label.alignment = NSTextAlignmentCenter;
            g_prog_bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(16, 12, 428, 16)];
            g_prog_bar.style = NSProgressIndicatorStyleBar;
            g_prog_bar.indeterminate = NO;
            g_prog_bar.minValue = 0;
            g_prog_bar.maxValue = 1;
            [g_prog addSubview:g_prog_label];
            [g_prog addSubview:g_prog_bar];
            g_prog.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMaxYMargin;
            [cv addSubview:g_prog];
        }
        NSRect b = cv.bounds;
        [g_prog setFrameOrigin:NSMakePoint(floor((b.size.width - 460) / 2), 40)];
        g_prog_label.stringValue = t;
        g_prog_bar.doubleValue = frac;
    });
}

// A message posted to the window: handled on the main thread, after the events before it.
void dsmw_post(uint32_t m, uintptr_t wp, intptr_t lp) {
    dispatch_async(dispatch_get_main_queue(), ^{
        post(m, wp, lp);
    });
}

// XInput (the runtime's pad layer, input.rs) on the GameController framework: each controller
// GameController knows (DualSense, DUALSHOCK 4, Xbox, MFi) as user index 0-3, in XInput's
// layout. A PlayStation pad's touch pad click is View and Options is Menu (as pspad.rs).
typedef struct { uint16_t buttons; uint8_t lt, rt; int16_t lx, ly, rx, ry; } XPad;
typedef struct { uint32_t packet; XPad pad; } XState;
static uint32_t g_xpacket[4];
static XPad g_xlast[4];

static int16_t xaxis(float v) {
    float f = v * 32767.0f;
    return (int16_t)(f > 32767.0f ? 32767.0f : f < -32768.0f ? -32768.0f : f);
}

uint32_t XInputGetState(uint32_t i, XState *st) {
    if (i >= 4 || !st) return 1167;
    @autoreleasepool {
        NSArray<GCController *> *cs = [GCController controllers];
        if (i >= cs.count) return 1167;
        GCExtendedGamepad *g = cs[i].extendedGamepad;
        if (!g) return 1167;
        XPad p = {0};
        uint16_t b = 0;
        if (g.dpad.up.pressed) b |= 0x0001;
        if (g.dpad.down.pressed) b |= 0x0002;
        if (g.dpad.left.pressed) b |= 0x0004;
        if (g.dpad.right.pressed) b |= 0x0008;
        if (g.buttonMenu.pressed) b |= 0x0010;
        GCControllerButtonInput *view = g.buttonOptions;
        if ([g isKindOfClass:[GCDualSenseGamepad class]]) view = ((GCDualSenseGamepad *)g).touchpadButton;
        else if ([g isKindOfClass:[GCDualShockGamepad class]]) view = ((GCDualShockGamepad *)g).touchpadButton;
        if (view.pressed) b |= 0x0020;
        if (g.leftThumbstickButton.pressed) b |= 0x0040;
        if (g.rightThumbstickButton.pressed) b |= 0x0080;
        if (g.leftShoulder.pressed) b |= 0x0100;
        if (g.rightShoulder.pressed) b |= 0x0200;
        if (g.buttonA.pressed) b |= 0x1000;
        if (g.buttonB.pressed) b |= 0x2000;
        if (g.buttonX.pressed) b |= 0x4000;
        if (g.buttonY.pressed) b |= 0x8000;
        p.buttons = b;
        p.lt = (uint8_t)(g.leftTrigger.value * 255.0f + 0.5f);
        p.rt = (uint8_t)(g.rightTrigger.value * 255.0f + 0.5f);
        p.lx = xaxis(g.leftThumbstick.xAxis.value);
        p.ly = xaxis(g.leftThumbstick.yAxis.value);
        p.rx = xaxis(g.rightThumbstick.xAxis.value);
        p.ry = xaxis(g.rightThumbstick.yAxis.value);
        if (memcmp(&p, &g_xlast[i], sizeof p) != 0) { g_xlast[i] = p; g_xpacket[i]++; }
        st->packet = g_xpacket[i];
        st->pad = p;
        return 0;
    }
}

// Whether `XInputGetState`'s controller `i` is a PlayStation one (DualSense, its Edge, DUALSHOCK 4): the prompts' glyphs.
uint32_t macwin_pad_playstation(uint32_t i) {
    @autoreleasepool {
        NSArray<GCController *> *cs = [GCController controllers];
        if (i >= cs.count) return 0;
        GCExtendedGamepad *g = cs[i].extendedGamepad;
        if ([g isKindOfClass:[GCDualSenseGamepad class]] || [g isKindOfClass:[GCDualShockGamepad class]]) return 1;
        NSString *k = cs[i].productCategory;
        return [k containsString:@"DualSense"] || [k containsString:@"DualShock"];
    }
}

// The motors (XInput's two speeds: left the heavy one) and the light bar, on a queue of their own: the title's sound thread
// asks for them. A side is an endless continuous haptic event whose intensity is the speed; a pad without sides
// has one for both. The motors rest after two seconds of nothing. The DualSense's triggers are here too.
// `DS_RUMBLE=0`: none of it.
typedef struct { __strong GCController *pad; __strong CHHapticEngine *eng[2]; __strong id<CHHapticAdvancedPatternPlayer> pl[2]; int n, on, failed; uint64_t zero; } Rumble;
static Rumble g_rum[4]; // (the queue's alone)
static _Atomic uint32_t g_speed[4], g_rgb = 0xFFFFFFFFu;
static _Atomic int g_asked[4], g_rgb_asked;
static _Atomic uint32_t g_trig[2] = {0xFFFFFFFFu, 0xFFFFFFFFu}; // (L2, R2: mode, start, end or strength, strength or frequency; none asked yet)

static BOOL rumble_on(void) {
    static int on = -1;
    if (on < 0) on = !getenv("DS_RUMBLE") || atoi(getenv("DS_RUMBLE"));
    return on;
}

static dispatch_queue_t rumble_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("macwin.rumble", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0)); });
    return q;
}

// (Why the last try gave no vibration, for the log.)
static NSString *g_rum_why;

static BOOL rumble_make(Rumble *r, GCController *c) {
    GCDeviceHaptics *h = c.haptics;
    if (!h) { g_rum_why = @"the system gives it no haptics"; return NO; }
    NSSet *has = h.supportedLocalities;
    BOOL two = [has containsObject:GCHapticsLocalityLeftHandle] && [has containsObject:GCHapticsLocalityRightHandle];
    r->n = two ? 2 : 1;
    for (int k = 0; k < r->n; k++) {
        NSError *e = nil;
        CHHapticEngine *g = [h createEngineWithLocality:!two ? GCHapticsLocalityDefault : k ? GCHapticsLocalityRightHandle : GCHapticsLocalityLeftHandle];
        if (!g) { g_rum_why = [NSString stringWithFormat:@"no engine for %@", [[has allObjects] componentsJoinedByString:@", "]]; return NO; }
        g.playsHapticsOnly = YES;
        g.autoShutdownEnabled = NO;
        // (Stopped by the system or the pad gone: made again at the next speed.)
        long at = r - g_rum;
        void (^gone)(void) = ^{ dispatch_async(rumble_queue(), ^{ g_rum[at].pad = nil; }); };
        g.stoppedHandler = ^(CHHapticEngineStoppedReason why) { (void)why; gone(); };
        g.resetHandler = gone;
        if (![g startAndReturnError:&e]) { g_rum_why = [NSString stringWithFormat:@"its engine did not start: %@", e]; return NO; }
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous parameters:@[
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1],
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:k ? 0.6 : 0.2],
        ] relativeTime:0 duration:20];
        CHHapticPattern *p = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&e];
        id<CHHapticAdvancedPatternPlayer> pl = p ? [g createAdvancedPlayerWithPattern:p error:&e] : nil;
        if (!pl) { g_rum_why = [NSString stringWithFormat:@"no player: %@", e]; return NO; }
        pl.loopEnabled = YES;
        r->eng[k] = g;
        r->pl[k] = pl;
    }
    r->on = 0;
    return YES;
}

static void rumble_apply(uint32_t i) {
    Rumble *r = &g_rum[i];
    @autoreleasepool {
        @try {
            atomic_store(&g_asked[i], 0);
            uint32_t s = atomic_load(&g_speed[i]);
            NSArray<GCController *> *cs = [GCController controllers];
            GCController *c = i < cs.count ? cs[i] : nil;
            if (!c) { r->pad = nil; return; }
            if (r->pad != c) {
                // (A pad just connected may have no haptics yet: tried again every 2 s, not at every step of the title's.)
                static double tried[4];
                double t = CACurrentMediaTime();
                if (!s || r->failed >= 60 || (r->failed && t - tried[i] < 2)) return;
                tried[i] = t;
                for (int k = 0; k < 2; k++) {
                    r->eng[k].stoppedHandler = ^(CHHapticEngineStoppedReason why) { (void)why; };
                    r->eng[k].resetHandler = ^{};
                    [r->eng[k] stopWithCompletionHandler:nil];
                    r->pl[k] = nil, r->eng[k] = nil;
                }
                if (!rumble_make(r, c)) {
                    r->pad = nil;
                    r->failed++;
                    if (r->failed == 1 || r->failed == 5 || r->failed == 60) NSLog(@"the controller %@ takes no vibration (try %d): %@", c.productCategory, r->failed, g_rum_why);
                    return;
                }
                NSLog(@"the controller %@ vibrates%s", c.productCategory, r->n == 2 ? " (both handles)" : "");
                r->failed = 0;
                r->pad = c;
            }
            float v[2] = { (s >> 16) / 65535.0f, (s & 0xFFFF) / 65535.0f };
            if (r->n == 1) v[0] = MAX(v[0], v[1]);
            if (s && !r->on) {
                for (int k = 0; k < r->n; k++) [r->pl[k] startAtTime:0 error:nil];
                r->on = 1;
            }
            if (r->on)
                for (int k = 0; k < r->n; k++)
                    [r->pl[k] sendParameters:@[[[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:v[k] relativeTime:0]] atTime:0 error:nil];
            r->zero++;
            if (!s && r->on) {
                uint64_t z = r->zero;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), rumble_queue(), ^{
                    if (r->zero != z || !r->on) return;
                    for (int k = 0; k < r->n; k++) [r->pl[k] stopAtTime:0 error:nil];
                    r->on = 0;
                });
            }
        } @catch (NSException *x) {
            r->pad = nil;
            r->failed = 60;
            NSLog(@"the controller's vibration: %@ (left off)", x.reason);
        }
    }
    usleep(8000); // (At most ~120 changes a second go to the pad, the last one always.)
}

uint32_t XInputSetState(uint32_t i, void *v) {
    if (i >= 4) return 1167;
    if (v && rumble_on()) {
        const uint16_t *m = v;
        atomic_store(&g_speed[i], (uint32_t)m[0] << 16 | m[1]);
        if (!atomic_exchange(&g_asked[i], 1)) dispatch_async(rumble_queue(), ^{ rumble_apply(i); });
    }
    return 0;
}

static void lightbar_ask(void) {
    if (atomic_exchange(&g_rgb_asked, 1)) return;
    dispatch_async(rumble_queue(), ^{
        @autoreleasepool {
            @try {
                atomic_store(&g_rgb_asked, 0);
                uint32_t c = atomic_load(&g_rgb);
                for (GCController *p in [GCController controllers])
                    p.light.color = [[GCColor alloc] initWithRed:(c >> 16 & 255) / 255.0f green:(c >> 8 & 255) / 255.0f blue:(c & 255) / 255.0f];
            } @catch (NSException *x) {
                NSLog(@"the controller's light bar: %@", x.reason);
            }
        }
    });
}

// The title's trigger effect in GameController's terms: places 0..9, strengths 0..8, a frequency in Hz as a byte.
static void trigger_set(GCDualSenseAdaptiveTrigger *t, uint32_t v) {
    float a = (v >> 16 & 255) / 9.0f, b = v >> 8 & 255, c = v & 255;
    if (v >> 24 == 1 && b > 0) [t setModeFeedbackWithStartPosition:MIN(a, 1) resistiveStrength:MIN(b / 8, 1)];
    else if (v >> 24 == 2 && c > 0) [t setModeWeaponWithStartPosition:MIN(a, 1) endPosition:MIN(b / 9, 1) resistiveStrength:MIN(c / 8, 1)];
    else if (v >> 24 == 3 && b > 0 && c > 0) [t setModeVibrationWithStartPosition:MIN(a, 1) amplitude:MIN(b / 8, 1) frequency:c / 255];
    else [t setModeOff];
}

static void triggers_ask(void) {
    dispatch_async(rumble_queue(), ^{
        @autoreleasepool {
            @try {
                for (GCController *p in [GCController controllers]) {
                    GCExtendedGamepad *g = p.extendedGamepad;
                    if (![g isKindOfClass:[GCDualSenseGamepad class]]) continue;
                    for (int k = 0; k < 2; k++) {
                        uint32_t v = atomic_load(&g_trig[k]);
                        GCControllerButtonInput *t = k ? g.rightTrigger : g.leftTrigger;
                        if (v != 0xFFFFFFFFu && [t isKindOfClass:[GCDualSenseAdaptiveTrigger class]]) trigger_set((GCDualSenseAdaptiveTrigger *)t, v);
                    }
                }
            } @catch (NSException *x) {
                NSLog(@"the controller's triggers: %@", x.reason);
            }
        }
    });
}

// A trigger's resistance (side 0: L2, 1: R2) on every DualSense, those that come later too.
void macwin_trigger(uint32_t side, uint32_t v) {
    if (side > 1 || !rumble_on() || atomic_exchange(&g_trig[side], v) == v) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; triggers_ask(); }]; });
    triggers_ask();
}

// The light bar's colour on every pad that has one (0xRRGGBB), those that come later too.
void macwin_lightbar(uint32_t rgb) {
    if (!rumble_on() || atomic_exchange(&g_rgb, rgb) == rgb) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; lightbar_ask(); }]; });
    lightbar_ask();
}

// The title's haptic waveform as it is (`DS_HAPTICS=wave`): a DualSense on USB is a sound device of four channels at 48 kHz,
// the last two its actuators. The title's grains go through a ring to the device's own callback; without such a device
// (Bluetooth, another pad) the motors' strength stays the way. `DS_HAPTICS_DEVICE=<part of a name>`: another device, for tests.
enum { WAVE_RING = 8192, WAVE_FULL = 2048 }; // (frames; more than WAVE_FULL waiting: the oldest go, 43 ms at most)
static float g_wave[WAVE_RING][2];
static _Atomic uint64_t g_wave_w, g_wave_r, g_wave_played;
static _Atomic AudioObjectID g_wave_dev;
static _Atomic int g_wave_look = 1;
static AudioDeviceIOProcID g_wave_proc; // (the queue's alone)

static OSStatus wave_io(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *in_t, AudioBufferList *out, const AudioTimeStamp *out_t, void *u) {
    (void)dev; (void)now; (void)in; (void)in_t; (void)out_t; (void)u;
    static BOOL going; // (after a gap: two grains first)
    uint64_t w = atomic_load_explicit(&g_wave_w, memory_order_acquire), r = atomic_load_explicit(&g_wave_r, memory_order_relaxed);
    if (w - r > WAVE_FULL) r = w - WAVE_FULL / 2;
    if (!going && w - r >= 512) going = YES;
    uint32_t total = 0, frames = 0;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer *a = &out->mBuffers[b];
        memset(a->mData, 0, a->mDataByteSize);
        total += a->mNumberChannels;
        if (a->mNumberChannels) frames = a->mDataByteSize / 4 / a->mNumberChannels;
    }
    uint32_t n = going ? (uint32_t)MIN((uint64_t)frames, w - r) : 0;
    if (n < frames) going = NO;
    uint32_t first = 0;
    for (uint32_t b = 0; b < out->mNumberBuffers && total >= 2; b++) {
        AudioBuffer *a = &out->mBuffers[b];
        for (uint32_t c = 0; c < a->mNumberChannels; c++) {
            int side = (int)(first + c) - (int)(total - 2);
            if (side < 0) continue;
            for (uint32_t i = 0; i < n; i++) ((float *)a->mData)[i * a->mNumberChannels + c] = g_wave[(r + i) % WAVE_RING][side];
        }
        first += a->mNumberChannels;
    }
    atomic_store_explicit(&g_wave_r, r + n, memory_order_release);
    atomic_fetch_add(&g_wave_played, n);
    return noErr;
}

static NSString *wave_text(AudioObjectID d, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress a = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef s = NULL;
    UInt32 n = sizeof s;
    return AudioObjectGetPropertyData(d, &a, 0, NULL, &n, &s) == noErr && s ? (__bridge_transfer NSString *)s : @"";
}

static uint32_t wave_channels(AudioObjectID d) {
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 n = 0;
    if (AudioObjectGetPropertyDataSize(d, &a, 0, NULL, &n) != noErr || !n) return 0;
    AudioBufferList *l = calloc(1, n);
    uint32_t c = 0;
    if (l && AudioObjectGetPropertyData(d, &a, 0, NULL, &n, l) == noErr)
        for (uint32_t i = 0; i < l->mNumberBuffers; i++) c += l->mBuffers[i].mNumberChannels;
    free(l);
    return c;
}

// The DualSense's sound device found and started, or the one that is gone let go (on the queue).
static void wave_look(void) {
    static dispatch_once_t once;
    AudioObjectPropertyAddress all = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    dispatch_once(&once, ^{ AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &all, rumble_queue(), ^(UInt32 n, const AudioObjectPropertyAddress *a) { (void)n; (void)a; atomic_store(&g_wave_look, 1); }); });
    AudioObjectID d[64], found = 0, was = atomic_load(&g_wave_dev);
    UInt32 n = sizeof d;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &all, 0, NULL, &n, d) != noErr) n = 0;
    const char *want = getenv("DS_HAPTICS_DEVICE");
    for (UInt32 i = 0; i < n / sizeof d[0] && !found; i++) {
        NSString *m = [wave_text(d[i], kAudioDevicePropertyModelUID) uppercaseString];
        BOOL is = want ? [wave_text(d[i], kAudioObjectPropertyName) containsString:@(want)] && wave_channels(d[i]) >= 2
                       : ([m containsString:@"054C:0CE6"] || [m containsString:@"054C:0DF2"]) && wave_channels(d[i]) >= 4;
        Float64 rate = 0;
        UInt32 k = sizeof rate;
        AudioObjectPropertyAddress ra = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        if (is && AudioObjectGetPropertyData(d[i], &ra, 0, NULL, &k, &rate) == noErr && rate == 48000) found = d[i];
    }
    if (found == was) return;
    if (was) {
        AudioDeviceStop(was, g_wave_proc);
        AudioDeviceDestroyIOProcID(was, g_wave_proc);
        atomic_store(&g_wave_dev, 0);
    }
    if (!found) return;
    OSStatus e = AudioDeviceCreateIOProcID(found, wave_io, NULL, &g_wave_proc);
    if (e == noErr && (e = AudioDeviceStart(found, g_wave_proc)) != noErr) AudioDeviceDestroyIOProcID(found, g_wave_proc);
    NSLog(@"the controller's haptic waveform: %@, %u channels, %@", wave_text(found, kAudioObjectPropertyName), wave_channels(found), e == noErr ? @"playing" : [NSString stringWithFormat:@"error %d, the motors' strength instead", (int)e]);
    if (e != noErr) return;
    atomic_store(&g_wave_dev, found);
    for (uint32_t i = 0; i < 4; i++) // (the motors' strength of before does not stay on beside it)
        if (atomic_exchange(&g_speed[i], 0)) rumble_apply(i);
}

// `n` frames of the waveform (left, right). 1: a DualSense plays them; 0: none does.
int macwin_haptic_wave(const float *lr, uint32_t n) {
    static int on = -1;
    if (on < 0) on = getenv("DS_HAPTICS") && !strcmp(getenv("DS_HAPTICS"), "wave") && rumble_on();
    if (!on) return 0;
    if (atomic_exchange(&g_wave_look, 0)) dispatch_async(rumble_queue(), ^{ @autoreleasepool { wave_look(); } });
    if (!atomic_load(&g_wave_dev)) return 0;
    uint64_t w = atomic_load_explicit(&g_wave_w, memory_order_relaxed);
    for (uint32_t i = 0; i < n; i++) for (int k = 0; k < 2; k++) g_wave[(w + i) % WAVE_RING][k] = lr[2 * i + k];
    atomic_store_explicit(&g_wave_w, w + n, memory_order_release);
    return 1;
}
