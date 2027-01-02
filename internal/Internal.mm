#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#ifndef PULSAR_MINIMAL_PROBE
#define PULSAR_MINIMAL_PROBE 1
#endif
#include <dlfcn.h>
#include <mach-o/dyld_images.h>
#include <vector>
#include <mutex>
#include <cmath>
#include "Game.h"
#include "Device.h"

// Internal overlay: a transparent window above the game with its own small
// menu. Geometry for the boxes lives in a simple list the renderer draws from;
// the world/camera source fills it later.

struct PulsarBox {
    CGRect rect;
    CGFloat alpha;
};

static std::vector<PulsarBox> g_boxes;
static std::mutex g_boxesMutex;
static BOOL g_espEnabled = NO;
static BOOL g_uiVisible = YES;
static SelfMemory *g_memory = nullptr;
static DeviceUnity *g_unity = nullptr;
static Game *g_game = nullptr;
static uintptr_t g_unityBase = 0;

static void PulsarWriteDiag(NSString *text) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/com.pulsar.materials"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [text writeToFile:[dir stringByAppendingPathComponent:@"pulsar-diag.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

@interface PulsarWindow : UIWindow
@end

@implementation PulsarWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    // Points that are not on our menu have to fall through to the game window.
    return hit == self ? nil : hit;
}
@end

@interface PulsarRootView : UIView
@end

@implementation PulsarRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // Keep the rest of the screen on the game: only real menu subviews take touches.
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface PulsarOverlayView : UIView
@end

@implementation PulsarOverlayView
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    // Only the menu captures touches; the rest of the screen stays on the game.
    for (UIView *sub in self.subviews) {
        if (sub.userInteractionEnabled && sub.hidden == NO && CGRectContainsPoint(sub.frame, point)) return YES;
    }
    return NO;
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    std::vector<PulsarBox> boxes;
    {
        std::lock_guard<std::mutex> lock(g_boxesMutex);
        boxes = g_boxes;
    }
    CGContextSetLineWidth(ctx, 1.5);
    CGContextSetRGBStrokeColor(ctx, 0.15, 0.75, 1.0, 0.95);
    for (const auto &box : boxes) {
        CGContextStrokeRect(ctx, box.rect);
    }
}
@end

static PulsarOverlayView *g_overlayView = nil;

@interface PulsarDrawController : UIViewController
@end

@implementation PulsarDrawController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.userInteractionEnabled = NO;
    PulsarOverlayView *overlay = [[PulsarOverlayView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor clearColor];
    overlay.opaque = NO;
    overlay.userInteractionEnabled = NO;
    [self.view addSubview:overlay];
    g_overlayView = overlay;
}
@end

@interface PulsarInternalController : UIViewController
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UISwitch *espSwitch;
@property (nonatomic, strong) UIButton *handle;
@property (nonatomic, assign) CGPoint handleStart;
@property (nonatomic, assign) CGRect panelStart;
@end

@implementation PulsarInternalController

- (void)loadView {
    self.view = [[PulsarRootView alloc] initWithFrame:UIScreen.mainScreen.bounds];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.userInteractionEnabled = YES;

    self.handle = [UIButton buttonWithType:UIButtonTypeCustom];
    self.handle.frame = CGRectMake(24, 90, 46, 46);
    self.handle.layer.cornerRadius = 23;
    self.handle.backgroundColor = [UIColor colorWithRed:0.08 green:0.1 blue:0.14 alpha:0.92];
    [self.handle setTitle:@"P" forState:UIControlStateNormal];
    [self.handle setTitleColor:[UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0] forState:UIControlStateNormal];
    self.handle.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    [self.handle addTarget:self action:@selector(onHandle) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onHandlePan:)];
    [self.handle addGestureRecognizer:pan];
    [self.view addSubview:self.handle];

    self.panel = [[UIView alloc] initWithFrame:CGRectMake(24, 146, 220, 96)];
    self.panel.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.1 alpha:0.94];
    self.panel.layer.cornerRadius = 12;
    self.panel.layer.borderWidth = 1;
    self.panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    [self.view addSubview:self.panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, 180, 20)];
    title.text = @"PULSAR INTERNAL";
    title.textColor = [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0];
    title.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [self.panel addSubview:title];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(14, 44, 140, 24)];
    label.text = @"ESP boxes";
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [self.panel addSubview:label];

    self.espSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(150, 40, 51, 31)];
    self.espSwitch.on = g_espEnabled;
    [self.espSwitch addTarget:self action:@selector(onEspToggle) forControlEvents:UIControlEventValueChanged];
    [self.panel addSubview:self.espSwitch];

    self.panel.hidden = !g_uiVisible;

    [NSTimer scheduledTimerWithTimeInterval:0.03 target:self selector:@selector(espTick) userInfo:nil repeats:YES];
}

- (void)espTick {
    if (!g_espEnabled || !g_game) return;
    ReadOptions options;
    options.bones = NO;
    options.names = NO;
    options.weapons = NO;
    const Frame frame = g_game->read((uint64_t)(CACurrentMediaTime() * 1000.0), options);
    std::vector<PulsarBox> boxes;
    if (frame.stage == Stage::Ok) {
        const CGFloat width = UIScreen.mainScreen.bounds.size.width;
        const CGFloat height = UIScreen.mainScreen.bounds.size.height;
        for (const Player &p : frame.players) {
            Vec3 head = p.root;
            head.y += 1.75f;
            Vec2 top, foot;
            if (!WorldToScreen(frame.viewProjection, head, width, height, top)) continue;
            if (!WorldToScreen(frame.viewProjection, p.root, width, height, foot)) continue;
            const CGFloat boxHeight = foot.y - top.y;
            if (boxHeight < 2 || boxHeight > height * 3) continue;
            const CGFloat boxWidth = boxHeight * 0.5;
            const CGFloat x = (top.x + foot.x) * 0.5 - boxWidth * 0.5;
            boxes.push_back({CGRectMake(x, top.y, boxWidth, boxHeight), 1.0});
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_boxesMutex);
        g_boxes = boxes;
    }
    [g_overlayView setNeedsDisplay];
    static double lastDiag = 0;
    const double now = CACurrentMediaTime();
    if (now - lastDiag > 0.5) {
        lastDiag = now;
        PulsarWriteDiag([NSString stringWithFormat:
            @"esp=1 stage=%s diag=%@ boxes=%zu players=%zu registry=%d readable=%u classCount=%u valid=%u unityBase=0x%llx",
            StageText(frame.stage), [NSString stringWithUTF8String:frame.diagnostic.c_str()],
            boxes.size(), frame.players.size(), frame.registryCount, frame.readableObjectCount,
            frame.playerClassCount, frame.validPlayerCount, (unsigned long long)g_unityBase]);
    }
}

- (void)onHandle {
    g_uiVisible = !g_uiVisible;
    self.panel.hidden = !g_uiVisible;
}

- (void)onHandlePan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.view];
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.handleStart = self.handle.center;
        self.panelStart = self.panel.frame;
    }
    CGPoint handleCenter = CGPointMake(self.handleStart.x + translation.x, self.handleStart.y + translation.y);
    self.handle.center = handleCenter;
    self.panel.frame = CGRectMake(self.panelStart.origin.x + translation.x,
                                  self.panelStart.origin.y + translation.y,
                                  self.panelStart.size.width, self.panelStart.size.height);
    [pan setTranslation:CGPointZero inView:self.view];
}

- (void)onEspToggle {
    g_espEnabled = self.espSwitch.isOn;
    NSString *init = @"";
    if (g_espEnabled && !g_game) {
        if (!g_memory) g_memory = new SelfMemory();
        if (!g_unity) {
            UnityImage image;
            std::string findDiag;
            const bool found = FindUnityImage(image, &findDiag);
            const std::string checkDiag = found ? CheckUnityImage(image) : std::string();
            if (found && checkDiag.empty()) {
                g_unityBase = image.base;
                g_unity = new DeviceUnity(image.base);
            } else {
                init = [NSString stringWithFormat:@"unity fail find=%d findDiag=%@ check=%@",
                        found, [NSString stringWithUTF8String:findDiag.c_str()],
                        [NSString stringWithUTF8String:checkDiag.c_str()]];
            }
        }
        if (g_unity) g_game = new Game(*g_memory, *g_unity, g_unityBase);
    }
    if (!g_espEnabled) {
        std::lock_guard<std::mutex> lock(g_boxesMutex);
        g_boxes.clear();
    }
    PulsarWriteDiag([NSString stringWithFormat:@"toggle on=%d game=%d %@", g_espEnabled, g_game != nullptr, init]);
    [g_overlayView setNeedsDisplay];
}

@end

// Remove our own image from the loaded-image lists so a process scan of
// dyld_all_image_infos does not see a foreign library.
__attribute__((unused)) static void PulsarHideOwnImage(void *base) {
    if (!base) return;
    struct dyld_all_image_infos *all = (struct dyld_all_image_infos *)dlsym(RTLD_DEFAULT, "dyld_all_image_infos");
    if (!all) {
        void *(*getInfos)(void) = (void *(*)(void))dlsym(RTLD_DEFAULT, "_dyld_get_all_image_infos");
        if (getInfos) all = (struct dyld_all_image_infos *)getInfos();
    }
    if (!all) { PulsarWriteDiag(@"hide: infos unavailable"); return; }
    struct dyld_image_info *infos = (struct dyld_image_info *)all->infoArray;
    uint32_t before = all->infoArrayCount;
    uint32_t removed = 0;
    for (uint32_t i = 0; i < all->infoArrayCount; ++i) {
        if ((void *)infos[i].imageLoadAddress == base) {
            for (uint32_t k = i + 1; k < all->infoArrayCount; ++k)
                memcpy(&infos[k - 1], &infos[k], sizeof(struct dyld_image_info));
            all->infoArrayCount -= 1;
            removed = 1;
            break;
        }
    }
    if (all->uuidArray) {
        struct dyld_uuid_info *uuids = (struct dyld_uuid_info *)all->uuidArray;
        for (uint32_t i = 0; i < all->uuidArrayCount; ++i) {
            if ((void *)uuids[i].imageLoadAddress == base) {
                for (uint32_t k = i + 1; k < all->uuidArrayCount; ++k)
                    memcpy(&uuids[k - 1], &uuids[k], sizeof(struct dyld_uuid_info));
                all->uuidArrayCount -= 1;
                break;
            }
        }
    }
    PulsarWriteDiag([NSString stringWithFormat:@"hide removed=%u images=%u->%u", removed, before, all->infoArrayCount]);
}

static UIWindow *g_overlayWindow = nil;
static UIWindow *g_menuWindow = nil;

__attribute__((constructor)) static void PulsarInternalStart(void) {
    @autoreleasepool {
        // Marker so the injector can confirm the library really is running.
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/com.pulsar.materials"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSString stringWithFormat:@"pid=%d", (int)getpid()]
            writeToFile:[dir stringByAppendingPathComponent:@"internal-ready.txt"]
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
#if !PULSAR_MINIMAL_PROBE
            Dl_info selfInfo{};
            if (dladdr((void *)&PulsarInternalStart, &selfInfo) && selfInfo.dli_fbase) {
                PulsarHideOwnImage(selfInfo.dli_fbase);
            }
            UIWindowScene *scene = nil;
            for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
                if (![candidate isKindOfClass:[UIWindowScene class]]) continue;
                if (candidate.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene *)candidate; break; }
                if (!scene) scene = (UIWindowScene *)candidate;
            }
            UIWindow *drawWindow = scene ? [[PulsarWindow alloc] initWithWindowScene:scene]
                                         : [[PulsarWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            drawWindow.frame = UIScreen.mainScreen.bounds;
            drawWindow.windowLevel = UIWindowLevelAlert;
            drawWindow.backgroundColor = [UIColor clearColor];
            drawWindow.opaque = NO;
            drawWindow.userInteractionEnabled = NO;
            drawWindow.rootViewController = [[PulsarDrawController alloc] init];
            drawWindow.hidden = NO;
            g_overlayWindow = drawWindow;

            UIWindow *menuWindow = scene ? [[PulsarWindow alloc] initWithWindowScene:scene]
                                         : [[PulsarWindow alloc] initWithFrame:CGRectMake(0, 40, 320, 300)];
            menuWindow.frame = CGRectMake(0, 40, 320, 300);
            menuWindow.windowLevel = UIWindowLevelAlert + 1;
            menuWindow.backgroundColor = [UIColor clearColor];
            menuWindow.opaque = NO;
            menuWindow.rootViewController = [[PulsarInternalController alloc] init];
            menuWindow.hidden = NO;
            g_menuWindow = menuWindow;
            NSLog(@"[PulsarInternal] overlay windows up in pid %d scene=%d", (int)getpid(), scene != nil);
            PulsarWriteDiag([NSString stringWithFormat:@"window up scene=%d", scene != nil]);
#endif
        });
    }
}
