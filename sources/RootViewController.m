#import <UIKit/UIKit.h>
#import "Injector.h"

@interface RootViewController : UIViewController
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *injectButton;
@property (nonatomic, strong) NSMutableArray<NSString *> *lines;
@end

@implementation RootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:1.0];
    self.lines = [NSMutableArray array];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"Pulsar Injector";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    self.injectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.injectButton setTitle:@"Inject module" forState:UIControlStateNormal];
    [self.injectButton setTitleColor:[UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0] forState:UIControlStateNormal];
    self.injectButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    self.injectButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.injectButton.layer.cornerRadius = 10;
    self.injectButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.injectButton addTarget:self action:@selector(onInject) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.injectButton];

    self.logView = [[UITextView alloc] init];
    self.logView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    self.logView.textColor = [UIColor colorWithRed:0.8 green:0.9 blue:0.95 alpha:1.0];
    self.logView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.logView.editable = NO;
    self.logView.layer.cornerRadius = 10;
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.logView];

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:20],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.injectButton.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:16],
        [self.injectButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.injectButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.injectButton.heightAnchor constraintEqualToConstant:52],
        [self.logView.topAnchor constraintEqualToAnchor:self.injectButton.bottomAnchor constant:16],
        [self.logView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.logView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.logView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-20],
    ]];

    [self append:@"ready: start the game, then press Inject"];
}

- (void)append:(NSString *)line {
    [self.lines addObject:line];
    if (self.lines.count > 400) [self.lines removeObjectAtIndex:0];
    self.logView.text = [self.lines componentsJoinedByString:@"\n"];
    [self.logView scrollRangeToVisible:NSMakeRange(self.logView.text.length, 0)];
}

- (void)onInject {
    self.injectButton.enabled = NO;
    [self append:@"--- inject ---"];
    __weak typeof(self) weakSelf = self;
    [PulsarInjector injectWithLog:^(NSString *line) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf append:line]; });
    } completion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf append:ok ? @"result: module is loaded" : @"result: injection failed"];
            weakSelf.injectButton.enabled = YES;
        });
    }];
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[RootViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
