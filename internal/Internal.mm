#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#include <vector>
#include <mutex>
#include <cmath>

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

@interface PulsarInternalController : UIViewController
@property (nonatomic, strong) PulsarOverlayView *overlay;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UISwitch *espSwitch;
@property (nonatomic, strong) UIButton *handle;
@property (nonatomic, assign) CGPoint handleStart;
@property (nonatomic, assign) CGRect panelStart;
@end

@implementation PulsarInternalController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.userInteractionEnabled = YES;

    self.overlay = [[PulsarOverlayView alloc] initWithFrame:self.view.bounds];
    self.overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.overlay.backgroundColor = [UIColor clearColor];
    self.overlay.opaque = NO;
    self.overlay.userInteractionEnabled = YES;
    [self.view addSubview:self.overlay];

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
    if (g_espEnabled) {
        std::lock_guard<std::mutex> lock(g_boxesMutex);
        g_boxes.clear();
        CGRect bounds = self.view.bounds;
        g_boxes.push_back({CGRectMake(bounds.size.width / 2 - 40, bounds.size.height / 2 - 80, 80, 160), 1.0});
    } else {
        std::lock_guard<std::mutex> lock(g_boxesMutex);
        g_boxes.clear();
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self.overlay setNeedsDisplay]; });
}

@end

static UIWindow *g_overlayWindow = nil;

__attribute__((constructor)) static void PulsarInternalStart(void) {
    @autoreleasepool {
        // Marker so the injector can confirm the library really is running.
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/com.pulsar.materials"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSString stringWithFormat:@"pid=%d", (int)getpid()]
            writeToFile:[dir stringByAppendingPathComponent:@"internal-ready.txt"]
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            window.windowLevel = UIWindowLevelAlert + 1;
            window.backgroundColor = [UIColor clearColor];
            window.opaque = NO;
            window.rootViewController = [[PulsarInternalController alloc] init];
            window.hidden = NO;
            g_overlayWindow = window;
            NSLog(@"[PulsarInternal] overlay window up in pid %d", (int)getpid());
        });
    }
}
