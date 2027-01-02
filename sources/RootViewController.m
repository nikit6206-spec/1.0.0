#import <UIKit/UIKit.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <dlfcn.h>
#import "Injector.h"

@interface RootViewController : UIViewController
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *injectButton;
@property (nonatomic, strong) UIButton *probeButton;
@property (nonatomic, strong) UIButton *internalButton;
@property (nonatomic, strong) UIButton *exportButton;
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

    self.probeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.probeButton setTitle:@"Inject probe (no-op dylib)" forState:UIControlStateNormal];
    [self.probeButton setTitleColor:[UIColor colorWithRed:0.85 green:0.85 blue:0.9 alpha:1.0] forState:UIControlStateNormal];
    self.probeButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.probeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    self.probeButton.layer.cornerRadius = 10;
    self.probeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.probeButton addTarget:self action:@selector(onProbe) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.probeButton];

    self.internalButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.internalButton setTitle:@"Inject internal (ESP)" forState:UIControlStateNormal];
    [self.internalButton setTitleColor:[UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0] forState:UIControlStateNormal];
    self.internalButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    self.internalButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.internalButton.layer.cornerRadius = 10;
    self.internalButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.internalButton addTarget:self action:@selector(onInternal) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.internalButton];

    self.exportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.exportButton setTitle:@"Export log" forState:UIControlStateNormal];
    [self.exportButton setTitleColor:[UIColor colorWithRed:0.85 green:0.85 blue:0.9 alpha:1.0] forState:UIControlStateNormal];
    self.exportButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.exportButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    self.exportButton.layer.cornerRadius = 10;
    self.exportButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.exportButton addTarget:self action:@selector(onExport) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.exportButton];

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
        [self.internalButton.topAnchor constraintEqualToAnchor:self.injectButton.bottomAnchor constant:10],
        [self.internalButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.internalButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.internalButton.heightAnchor constraintEqualToConstant:52],
        [self.probeButton.topAnchor constraintEqualToAnchor:self.internalButton.bottomAnchor constant:10],
        [self.probeButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.probeButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.probeButton.heightAnchor constraintEqualToConstant:44],
        [self.exportButton.topAnchor constraintEqualToAnchor:self.probeButton.bottomAnchor constant:10],
        [self.exportButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.exportButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.exportButton.heightAnchor constraintEqualToConstant:40],
        [self.logView.topAnchor constraintEqualToAnchor:self.exportButton.bottomAnchor constant:10],
        [self.logView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.logView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.logView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-20],
    ]];

    [self append:@"ready: start the game, then press Inject"];
}

- (void)append:(NSString *)line {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"HH:mm:ss.SSS";
    [self.lines addObject:[NSString stringWithFormat:@"%@ %@", [formatter stringFromDate:[NSDate date]], line]];
    if (self.lines.count > 400) [self.lines removeObjectAtIndex:0];
    self.logView.text = [self.lines componentsJoinedByString:@"\n"];
    [self.logView scrollRangeToVisible:NSMakeRange(self.logView.text.length, 0)];
}

- (void)onExport {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"pulsar-injector-%@.txt", [formatter stringFromDate:[NSDate date]]];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    NSString *text = [self.lines componentsJoinedByString:@"\n"];
    if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        [self append:@"export failed"];
        return;
    }
    [self append:[NSString stringWithFormat:@"exported: %@", path]];
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[ [NSURL fileURLWithPath:path] ] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.exportButton;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)onInternal {
    [self runWithName:@"PulsarInternal"];
}

- (void)onProbe {
    [self runWithName:@"PulsarProbe"];
}

- (void)onInject {
    [self runWithName:@"PulsarMaterials"];
}

- (void)runWithName:(NSString *)name {
    self.injectButton.enabled = NO;
    self.probeButton.enabled = NO;
    self.internalButton.enabled = NO;
    [self append:[NSString stringWithFormat:@"--- inject %@ ---", name]];
    __weak typeof(self) weakSelf = self;
    [PulsarInjector injectPayloadNamed:name withLog:^(NSString *line) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf append:line]; });
    } completion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf append:ok ? @"result: module is loaded" : @"result: injection failed"];
            weakSelf.injectButton.enabled = YES;
            weakSelf.probeButton.enabled = YES;
            weakSelf.internalButton.enabled = YES;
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
        // Root helper mode (spawned with the TrollStore root persona):
        // pulsar-helper --copy-root <source> <destination>
        if (argc >= 3 && strcmp(argv[1], "--copy-crash") == 0) {
            NSString *destination = [NSString stringWithUTF8String:argv[2]];
            NSString *crashDirectory = @"/private/var/mobile/Library/Logs/CrashReporter";
            NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:crashDirectory error:nil];
            NSString *newest = nil;
            NSDate *newestDate = nil;
            for (NSString *entry in entries) {
                if (![entry.lowercaseString containsString:@"standoff"]) continue;
                NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:
                    [crashDirectory stringByAppendingPathComponent:entry] error:nil];
                NSDate *date = attributes[NSFileModificationDate];
                if (!newestDate || (date && [date compare:newestDate] == NSOrderedDescending)) {
                    newestDate = date;
                    newest = entry;
                }
            }
            NSString *report = [NSString stringWithFormat:@"crash entries=%lu newest=%@\n", (unsigned long)entries.count, newest ?: @"(none)"];
            BOOL copied = NO;
            if (newest) {
                NSString *source = [crashDirectory stringByAppendingPathComponent:newest];
                copied = [[NSFileManager defaultManager] copyItemAtPath:source toPath:destination error:nil];
            }
            report = [report stringByAppendingFormat:@"copied=%d dest=%@\n", copied, destination];
            [report writeToFile:@"/var/tmp/pulsar-helper.log" atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return copied ? 0 : 1;
        }
        if (argc >= 4 && strcmp(argv[1], "--copy-root") == 0) {
            NSString *source = [NSString stringWithUTF8String:argv[2]];
            NSString *destination = [NSString stringWithUTF8String:argv[3]];
            NSString *directory = destination.stringByDeletingLastPathComponent;
            // The app sandbox is in force even as uid 0; ask it for a file
            // extension covering the payload before writing.
            typedef char *(*IssueFile)(const char *, const char *, uint32_t);
            typedef int64_t (*ConsumeFile)(const char *);
            IssueFile issueFile = (IssueFile)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file");
            ConsumeFile consumeFile = (ConsumeFile)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
            const char *classes[] = {"com.apple.sandbox.executable", "com.apple.app-sandbox.read-write", "com.apple.app-sandbox.write"};
            int64_t consumed[3] = {-1, -1, -1};
            if (argc >= 5 && argv[4][0] && consumeFile) {
                consumed[0] = consumeFile(argv[4]);
            }
            if (issueFile && consumeFile) {
                for (int i = 0; i < 3; ++i) {
                    char *token = issueFile(classes[i], destination.UTF8String, 0);
                    if (token && consumed[i] < 0) consumed[i] = consumeFile(token);
                }
            }
            errno = 0;
            const int mkdirResult = mkdir(directory.UTF8String, 0755);
            const int mkdirErrno = errno;
            errno = 0;
            const int chmodResult = chmod(directory.stringByDeletingLastPathComponent.UTF8String, 0777);
            const int chmodErrno = errno;
            NSData *data = [NSData dataWithContentsOfFile:source];
            errno = 0;
            const int fd = open(destination.UTF8String, O_CREAT | O_TRUNC | O_WRONLY, 0644);
            const int openErrno = errno;
            ssize_t written = -1;
            if (fd >= 0) {
                written = write(fd, data.bytes, data.length);
                close(fd);
            }
            const BOOL copied = data.length > 0 && written == (ssize_t)data.length;
            NSString *report = [NSString stringWithFormat:@"uid=%d euid=%d ext=(%lld,%lld,%lld) mkdir=%d/%d chmod=%d/%d open=%d/%d written=%zd/%lu copied=%d dest=%@\n",
                                getuid(), geteuid(), consumed[0], consumed[1], consumed[2],
                                mkdirResult, mkdirErrno, chmodResult, chmodErrno, fd, openErrno,
                                written, (unsigned long)data.length, copied, destination];
            [report writeToFile:@"/var/tmp/pulsar-helper.log" atomically:YES encoding:NSUTF8StringEncoding error:nil];
            fprintf(stderr, "%s", report.UTF8String);
            return copied ? 0 : 1;
        }
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
