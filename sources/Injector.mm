#import "Injector.h"
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach-o/dyld_images.h>
#import <mach/arm/thread_status.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <string.h>
#import <unistd.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <spawn.h>
extern char **environ;

extern "C" kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
extern "C" kern_return_t mach_vm_write(vm_map_t, mach_vm_address_t, vm_offset_t, mach_msg_type_number_t);
extern "C" kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t *, mach_vm_size_t, int);
extern "C" int proc_listallpids(void *, int);
extern "C" int proc_name(int, void *, uint32_t);

namespace {

struct ImagesHeader { uint32_t version; uint32_t count; uint64_t array; };
struct ImageEntry { uint64_t base; uint64_t path; uint64_t date; };

kern_return_t ReadMemory(task_t task, uint64_t at, void *out, size_t size) {
    if (!out || !size) return KERN_INVALID_ARGUMENT;
    mach_vm_size_t got = 0;
    const kern_return_t kr = mach_vm_read_overwrite(task, (mach_vm_address_t)at, (mach_vm_size_t)size,
                                                    (mach_vm_address_t)out, &got);
    return kr == KERN_SUCCESS && got == (mach_vm_size_t)size ? KERN_SUCCESS : KERN_FAILURE;
}

uint64_t GameImageBase(task_t task, const char *wanted) {
    task_dyld_info_data_t info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    ImagesHeader header{};
    if (ReadMemory(task, info.all_image_info_addr, &header, sizeof(header)) != KERN_SUCCESS) return 0;
    if (!header.count || header.count > 8192 || header.array < 0x10000) return 0;
    for (uint32_t i = 0; i < header.count; ++i) {
        ImageEntry entry{};
        if (ReadMemory(task, header.array + (uint64_t)i * sizeof(entry), &entry, sizeof(entry)) != KERN_SUCCESS) continue;
        if (entry.path < 0x10000) continue;
        char path[512] = {};
        if (ReadMemory(task, entry.path, path, sizeof(path) - 1) != KERN_SUCCESS) continue;
        const char *last = strrchr(path, '/');
        if (strcmp(last ? last + 1 : path, wanted) == 0) return entry.base;
    }
    return 0;
}

BOOL HasImage(task_t task, const char *wanted) {
    task_dyld_info_data_t info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return NO;
    ImagesHeader header{};
    if (ReadMemory(task, info.all_image_info_addr, &header, sizeof(header)) != KERN_SUCCESS) return NO;
    if (!header.count || header.count > 8192 || header.array < 0x10000) return NO;
    for (uint32_t i = 0; i < header.count; ++i) {
        ImageEntry entry{};
        if (ReadMemory(task, header.array + (uint64_t)i * sizeof(entry), &entry, sizeof(entry)) != KERN_SUCCESS) continue;
        if (entry.path < 0x10000) continue;
        char path[512] = {};
        if (ReadMemory(task, entry.path, path, sizeof(path) - 1) != KERN_SUCCESS) continue;
        const char *last = strrchr(path, '/');
        if (strcmp(last ? last + 1 : path, wanted) == 0) return YES;
    }
    return NO;
}


// A "b ." instruction inside the shared cache: identical address in our app and
// in the game. A returning remote call parks there instead of crashing.
uint64_t FindLoopGadget(void) {
    Dl_info info{};
    if (!dladdr((void *)&getpid, &info) || !info.dli_fbase) return 0;
    const uint32_t *code = (const uint32_t *)info.dli_fbase;
    for (size_t i = 0x1000; i < 0x200000; ++i)
        if (code[i] == 0x14000000u) return (uint64_t)(code + i);
    return 0;
}

pid_t FindGamePid(void) {
    const int capacity = proc_listallpids(nullptr, 0);
    if (capacity <= 0 || capacity > 65536) return 0;
    pid_t *pids = (pid_t *)calloc((size_t)capacity + 32, sizeof(pid_t));
    if (!pids) return 0;
    const int size = proc_listallpids(pids, (int)(((size_t)capacity + 32) * sizeof(pid_t)));
    pid_t found = 0;
    for (int i = 0; i < size; ++i) {
        if (pids[i] <= 1 || pids[i] == getpid()) continue;
        char name[256] = {};
        if (proc_name(pids[i], name, sizeof(name)) > 0 && strcmp(name, "Standoff2") == 0) { found = pids[i]; break; }
    }
    free(pids);
    return found;
}

task_t TaskForPid(pid_t pid, void (^log)(NSString *)) {
    task_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr == KERN_SUCCESS && MACH_PORT_VALID(task)) { log(@"task_for_pid: ok"); return task; }
    log([NSString stringWithFormat:@"task_for_pid: failed kr=%d", (int)kr]);
    task = MACH_PORT_NULL;
    host_t host = mach_host_self();
    processor_set_name_t setName = MACH_PORT_NULL;
    processor_set_t control = MACH_PORT_NULL;
    task_array_t tasks = nullptr;
    mach_msg_type_number_t count = 0;
    if (processor_set_default(host, &setName) == KERN_SUCCESS &&
        host_processor_set_priv(host, setName, &control) == KERN_SUCCESS &&
        processor_set_tasks(control, &tasks, &count) == KERN_SUCCESS && tasks) {
        log([NSString stringWithFormat:@"processor_set_tasks: %u tasks", (unsigned)count]);
        for (mach_msg_type_number_t i = 0; i < count; ++i) {
            int owner = -1;
            if (!MACH_PORT_VALID(task) && pid_for_task(tasks[i], &owner) == KERN_SUCCESS && owner == pid) task = tasks[i];
            else if (MACH_PORT_VALID(tasks[i])) mach_port_deallocate(mach_task_self(), tasks[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)tasks, count * sizeof(task_t));
    } else {
        log(@"processor_set_tasks: unavailable");
    }
    if (MACH_PORT_VALID(control)) mach_port_deallocate(mach_task_self(), control);
    if (MACH_PORT_VALID(setName)) mach_port_deallocate(mach_task_self(), setName);
    mach_port_deallocate(mach_task_self(), host);
    return task;
}

} // namespace


static NSString *GameDataContainer(void) {
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (![proxyClass respondsToSelector:@selector(applicationProxyForIdentifier:)]) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, @selector(applicationProxyForIdentifier:), @"com.axlebolt.standoff2");
    if (!proxy || ![proxy respondsToSelector:@selector(dataContainerURL)]) return nil;
    NSURL *url = ((id (*)(id, SEL))objc_msgSend)(proxy, @selector(dataContainerURL));
    return url.isFileURL ? url.path : nil;
}

@implementation PulsarInjector

+ (void)injectWithLog:(void (^)(NSString *))log completion:(void (^)(BOOL))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = NO;
        do {
            NSString *source = [[NSBundle mainBundle] pathForResource:@"PulsarMaterials" ofType:@"dylib"];
            if (!source.length) { log(@"payload missing from app bundle"); break; }
            log([NSString stringWithFormat:@"payload: %@", source]);

            // The game can only dlopen files its sandbox allows: its own data
            // container is one of them, the injector's bundle is not.
            NSString *container = GameDataContainer();
            if (!container.length) { log(@"game data container unavailable"); break; }
            log([NSString stringWithFormat:@"container: %@", container]);
            NSString *directory = [container stringByAppendingPathComponent:@"Library/Caches/com.pulsar.materials"];
            NSError *error = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:&error];
            NSString *path = [directory stringByAppendingPathComponent:@"PulsarMaterials.dylib"];
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            if (![[NSFileManager defaultManager] copyItemAtPath:source toPath:path error:&error]) {
                log([NSString stringWithFormat:@"payload copy failed: %@", error.localizedDescription]);
                break;
            }
            chmod(path.UTF8String, 0644);
            log([NSString stringWithFormat:@"installed payload: %@", path]);

            // Try the Axiom loader first: it installs the library, issues the
            // sandbox extension and runs the remote dlopen the way that is
            // known to work on this device.
            NSString *axiom = [[NSBundle mainBundle] pathForResource:@"AxiomLoader" ofType:nil];
            if (axiom.length) {
                chmod(axiom.UTF8String, 0755);
                pid_t child = 0;
                const char *argv[] = { axiom.UTF8String, "load", path.UTF8String, nullptr };
                const int spawnResult = posix_spawn(&child, axiom.UTF8String, nullptr, nullptr,
                                                    (char *const *)argv, environ);
                log([NSString stringWithFormat:@"axiom loader spawn=%d", spawnResult]);
                if (spawnResult == 0) {
                    int status = 0;
                    waitpid(child, &status, 0);
                    log([NSString stringWithFormat:@"axiom loader exit=%d", status]);
                }
            }
            {
                // Sanity check: can dyld load this exact file at all? Loading it
                // here (same device, same signature rules) separates a broken
                // payload from a sandbox denial inside the game.
                void *local = dlopen(path.UTF8String, RTLD_NOW);
                if (local) {
                    log(@"local dlopen: ok");
                    dlclose(local);
                } else {
                    const char *why = dlerror();
                    log([NSString stringWithFormat:@"local dlopen failed: %s", why ? why : "unknown"]);
                }
            }

            const pid_t pid = FindGamePid();
            if (pid <= 1) { log(@"Standoff2 process not found"); break; }
            log([NSString stringWithFormat:@"Standoff2 pid=%d", (int)pid]);

            task_t task = TaskForPid(pid, log);
            if (!MACH_PORT_VALID(task)) { log(@"no task port; giving up"); break; }

            if (HasImage(task, "PulsarMaterials.dylib")) {
                log(@"module already loaded in the game");
                ok = YES;
                break;
            }

            const char *utf8 = path.UTF8String;
            const size_t length = strlen(utf8) + 1;
            mach_vm_address_t remotePath = 0;
            kern_return_t kr = mach_vm_allocate(task, &remotePath, 0x1000, VM_FLAGS_ANYWHERE);
            if (kr != KERN_SUCCESS) { log([NSString stringWithFormat:@"vm_allocate path: kr=%d", (int)kr]); break; }
            kr = mach_vm_write(task, remotePath, (vm_offset_t)utf8, (mach_msg_type_number_t)length);
            if (kr != KERN_SUCCESS) { log([NSString stringWithFormat:@"vm_write path: kr=%d", (int)kr]); break; }

            mach_vm_address_t stack = 0;
            kr = mach_vm_allocate(task, &stack, 0x8000, VM_FLAGS_ANYWHERE);
            if (kr != KERN_SUCCESS) { log([NSString stringWithFormat:@"vm_allocate stack: kr=%d", (int)kr]); break; }

            void *dlopenAddress = dlsym(RTLD_DEFAULT, "dlopen");
            void *bootstrap = dlsym(RTLD_DEFAULT, "pthread_create_from_mach_thread");
            if (!dlopenAddress) { log(@"dlopen symbol unavailable"); break; }
            const uint64_t loop = FindLoopGadget();
            // The dyld shared cache is slid per process: an address resolved in
            // this app is not the same address inside the game. Rebase by the
            // game's own libsystem image.
            uint64_t slide = 0;
            const uint64_t gameKernel = GameImageBase(task, "libsystem_kernel.dylib");
            Dl_info selfInfo{};
            const bool haveSelf = dladdr((void *)&getpid, &selfInfo) && selfInfo.dli_fbase;
            if (gameKernel && haveSelf) slide = gameKernel - (uint64_t)selfInfo.dli_fbase;
            log([NSString stringWithFormat:@"game libsystem=0x%llx self=0x%llx slide=0x%llx", (unsigned long long)gameKernel, (unsigned long long)(haveSelf ? (uint64_t)selfInfo.dli_fbase : 0), (unsigned long long)slide]);
            dlopenAddress = (void *)((uint64_t)dlopenAddress + slide);
            bootstrap = (void *)((uint64_t)bootstrap + slide);
            const uint64_t slidLoop = loop ? loop + slide : 0;
            log([NSString stringWithFormat:@"dlopen=0x%llx bootstrap=0x%llx loop=0x%llx",
                 (unsigned long long)(uint64_t)dlopenAddress,
                 (unsigned long long)(uint64_t)bootstrap,
                 (unsigned long long)slidLoop]);

            arm_thread_state64_t state;
            memset(&state, 0, sizeof(state));
            state.__x[0] = (uint64_t)remotePath;
            state.__x[1] = (uint64_t)RTLD_NOW;
            state.__pc = (uint64_t)dlopenAddress;
            state.__lr = slidLoop ? (uint64_t)slidLoop : (uint64_t)dlsym(RTLD_DEFAULT, "pthread_exit");
            state.__sp = (uint64_t)(stack + 0x7000);
            mach_vm_address_t slot = 0;
            if (bootstrap && slidLoop) {
                // A raw mach thread carries no pthread/TLS context and dlopen
                // needs one. Let libsystem turn this mach thread into a real
                // pthread whose start routine is dlopen, as Axiom does.
                if (mach_vm_allocate(task, &slot, 0x1000, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) {
                    state.__x[0] = (uint64_t)slot;
                    state.__x[1] = 0;
                    state.__x[2] = (uint64_t)dlopenAddress;
                    state.__x[3] = (uint64_t)remotePath;
                    state.__pc = (uint64_t)bootstrap;
                }
            }

            thread_t thread = MACH_PORT_NULL;
            kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state,
                                       ARM_THREAD_STATE64_COUNT, &thread);
            if (kr != KERN_SUCCESS) { log([NSString stringWithFormat:@"thread_create_running: kr=%d", (int)kr]); break; }
            usleep(300000);
            if (slot) {
                uint64_t pthread = 0;
                if (ReadMemory(task, slot, &pthread, sizeof(pthread)) == KERN_SUCCESS)
                    log([NSString stringWithFormat:@"bootstrap pthread slot=0x%llx", (unsigned long long)pthread]);
            }
            {
                arm_thread_state64_t observed;
                memset(&observed, 0, sizeof(observed));
                mach_msg_type_number_t observedCount = ARM_THREAD_STATE64_COUNT;
                const kern_return_t stateKr = thread_get_state(thread, ARM_THREAD_STATE64,
                                                               (thread_state_t)&observed, &observedCount);
                log([NSString stringWithFormat:@"thread state kr=%d pc=0x%llx x0=0x%llx x1=0x%llx",
                     (int)stateKr, (unsigned long long)observed.__pc,
                     (unsigned long long)observed.__x[0], (unsigned long long)observed.__x[1]]);
            }
            log([NSString stringWithFormat:@"remote dlopen started: dlopen=0x%llx path=0x%llx",
                 (unsigned long long)(uint64_t)dlopenAddress, (unsigned long long)remotePath]);

            {
                // dlopen failed: ask dlerror() inside the game for the reason.
                arm_thread_state64_t observed;
                memset(&observed, 0, sizeof(observed));
                mach_msg_type_number_t observedCount = ARM_THREAD_STATE64_COUNT;
                if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&observed, &observedCount) == KERN_SUCCESS &&
                    observed.__x[0] == 0) {
                    void *dlerrorAddress = dlsym(RTLD_DEFAULT, "dlerror");
                    if (dlerrorAddress && slidLoop) {
                        thread_suspend(thread);
                        arm_thread_state64_t probe;
                        memset(&probe, 0, sizeof(probe));
                        probe.__pc = (uint64_t)dlerrorAddress + slide;
                        probe.__lr = slidLoop;
                        probe.__sp = (uint64_t)(stack + 0x7000);
                        if (thread_set_state(thread, ARM_THREAD_STATE64, (thread_state_t)&probe, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS) {
                            thread_resume(thread);
                            usleep(200000);
                            arm_thread_state64_t afterProbe;
                            memset(&afterProbe, 0, sizeof(afterProbe));
                            mach_msg_type_number_t afterCount = ARM_THREAD_STATE64_COUNT;
                            if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&afterProbe, &afterCount) == KERN_SUCCESS &&
                                afterProbe.__x[0] > 0x10000) {
                                char message[256] = {};
                                if (ReadMemory(task, afterProbe.__x[0], message, sizeof(message) - 1) == KERN_SUCCESS)
                                    log([NSString stringWithFormat:@"dlerror: %s", message]);
                            } else {
                                log([NSString stringWithFormat:@"dlerror returned 0x%llx", (unsigned long long)afterProbe.__x[0]]);
                            }
                        }
                    }
                }
            }

            BOOL loaded = NO;
            for (int attempt = 0; attempt < 40 && !loaded; ++attempt) {
                usleep(100000);
                loaded = HasImage(task, "PulsarMaterials.dylib");
            }
            log(loaded ? @"module loaded in the game" : @"module not seen in the game image list");
            mach_port_deallocate(mach_task_self(), thread);
            ok = loaded;
        } while (NO);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

@end
