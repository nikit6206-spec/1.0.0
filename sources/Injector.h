#import <Foundation/Foundation.h>

@interface PulsarInjector : NSObject
// Runs one injection attempt against the running game process and reports
// every step through the callback on the calling thread.
+ (void)injectWithLog:(void (^)(NSString *line))log completion:(void (^)(BOOL ok))completion;
@end
