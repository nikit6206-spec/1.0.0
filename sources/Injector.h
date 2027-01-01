#import <Foundation/Foundation.h>

@interface PulsarInjector : NSObject
+ (void)injectWithLog:(void (^)(NSString *line))log completion:(void (^)(BOOL ok))completion;
+ (void)injectPayloadNamed:(NSString *)dylibName withLog:(void (^)(NSString *line))log completion:(void (^)(BOOL ok))completion;
@end
