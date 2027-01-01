#import <Foundation/Foundation.h>

__attribute__((constructor)) static void PulsarProbeLoad(void) {
    NSString *path = @"/var/mobile/Containers/Data/Application/.pulsar-probe.txt";
    (void)path;
    NSLog(@"[PulsarProbe] loaded in pid %d", (int)getpid());
}
