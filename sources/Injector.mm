#import "Injector.h"
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach-o/dyld_images.h>
#import <mach/arm/thread_status.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <string.h>
#import <unistd.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <mach/task_info.h>
#include <spawn.h>
extern char **environ;

extern "C" kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
extern "C" kern_return_t mach_vm_write(vm_map_t, mach_vm_address_t, vm_offset_t, mach_msg_type_number_t);
extern "C" kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t *, mach_vm_size_t, int);
extern "C" kern_return_t mach_vm_protect(vm_map_t, mach_vm_address_t, mach_vm_size_t, boolean_t, vm_prot_t);
extern "C" char *sandbox_extension_issue_file_to_process(const char *extension_class, const char *path, uint32_t flags, pid_t pid);
extern "C" int64_t sandbox_extension_consume(const char *extension);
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


#include <mach-o/loader.h>

// RootHide keeps libjailbreak inside a .jbroot- directory. Its trust cache API
// is what lets dyld accept our payload at all (that is Axiom's
// RegisterPayloadTrust step).
static NSArray<NSString *> *JailbreakLibraries(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application" error:nil];
    for (NSString *entry in entries) {
        if (![entry hasPrefix:@".jbroot-"]) continue;
        NSString *root = [@"/var/containers/Bundle/Application" stringByAppendingPathComponent:entry];
        [paths addObject:[root stringByAppendingPathComponent:@"basebin/libjailbreak.dylib"]];
        [paths addObject:[root stringByAppendingPathComponent:@"usr/lib/libjailbreak.dylib"]];
    }
    return paths;
}

static BOOL TrustPayloadWithJailbreak(NSString *payloadPath, void (^log)(NSString *)) {
    for (NSString *library in JailbreakLibraries()) {
        void *handle = dlopen(library.UTF8String, RTLD_NOW);
        log([NSString stringWithFormat:@"libjailbreak dlopen %@ -> %s", library, handle ? "ok" : dlerror()]);
        if (!handle) continue;
        typedef int (*TrustPath)(const char *);
        TrustPath trust = (TrustPath)dlsym(handle, "jbclient_trust_file_by_path");
        if (!trust) trust = (TrustPath)dlsym(handle, "jbclient_trust_file");
        if (!trust) { log(@"jbclient_trust_file_by_path missing"); continue; }
        const int result = trust(payloadPath.UTF8String);
        log([NSString stringWithFormat:@"trust payload -> %d", result]);
        return result == 0;
    }
    log(@"no libjailbreak found");
    return NO;
}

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
    [self injectPayloadNamed:@"PulsarMaterials" withLog:log completion:completion];
}

+ (void)injectPayloadNamed:(NSString *)dylibName withLog:(void (^)(NSString *))log completion:(void (^)(BOOL))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = NO;
        do {
            NSString *source = [[NSBundle mainBundle] pathForResource:dylibName ofType:@"dylib"];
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
            NSString *path = [directory stringByAppendingPathComponent:[dylibName stringByAppendingString:@".dylib"]];
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            if (![[NSFileManager defaultManager] copyItemAtPath:source toPath:path error:&error]) {
                log([NSString stringWithFormat:@"payload copy failed: %@", error.localizedDescription]);
                break;
            }
            chmod(path.UTF8String, 0644);
            log([NSString stringWithFormat:@"installed payload: %@", path]);

            const pid_t pid = FindGamePid();
            if (pid <= 1) { log(@"Standoff2 process not found"); break; }
            log([NSString stringWithFormat:@"Standoff2 pid=%d", (int)pid]);

            task_t task = TaskForPid(pid, log);
            if (!MACH_PORT_VALID(task)) { log(@"no task port; giving up"); break; }

            TrustPayloadWithJailbreak(path, log);
            if (HasImage(task, [dylibName stringByAppendingString:@".dylib"].UTF8String)) {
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

            // Axiom's sequence: the payload lives in the game's container, the
            // game receives a sandbox extension for that exact file, and the
            // remote call runs on a real pthread, not on a bare mach thread.
            void *consumeAddress = dlsym(RTLD_DEFAULT, "sandbox_extension_consume");

            mach_vm_address_t stack = 0;
            const kern_return_t stackResult = mach_vm_allocate(task, &stack, 0x8000, VM_FLAGS_ANYWHERE);
            log([NSString stringWithFormat:@"stack page: 0x%llx kr=%d", (unsigned long long)stack, (int)stackResult]);
            if (stackResult != KERN_SUCCESS) break;

            // Every remote call needs a fresh mach thread: the bootstrap turns
            // the thread into a pthread that exits as soon as its start routine
            // returns, so one thread serves exactly one call.
            auto bootstrapCall = [&](uint64_t fn, uint64_t arg, int maxPolls) -> uint64_t {
                mach_vm_address_t slot = 0;
                if (!bootstrap || !slidLoop ||
                    mach_vm_allocate(task, &slot, 0x1000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return 0;
                arm_thread_state64_t state;
                memset(&state, 0, sizeof(state));
                state.__x[0] = (uint64_t)slot;
                state.__x[1] = 0;
                state.__x[2] = fn;
                state.__x[3] = arg;
                state.__pc = (uint64_t)bootstrap;
                state.__lr = slidLoop;
                state.__sp = (uint64_t)(stack + 0x7000);
                thread_t thread = MACH_PORT_NULL;
                const kern_return_t cr = thread_create_running(task, ARM_THREAD_STATE64,
                                                               (thread_state_t)&state,
                                                               ARM_THREAD_STATE64_COUNT, &thread);
                if (cr != KERN_SUCCESS) { log([NSString stringWithFormat:@"thread_create_running kr=%d", (int)cr]); return 0; }
                const kern_return_t resumeResult = thread_resume(thread);
                log([NSString stringWithFormat:@"thread created port=0x%x resume=%d", thread, (int)resumeResult]);
                arm_thread_state64_t observed;
                memset(&observed, 0, sizeof(observed));
                mach_msg_type_number_t observedCount = ARM_THREAD_STATE64_COUNT;
                int polls = 0;
                // The game is suspended while the injector is in the foreground,
                // so the remote thread may sit on its very first instruction for
                // a while; poll until it leaves the bootstrap.
                for (; polls < maxPolls; ++polls) {
                    usleep(100000);
                    observedCount = ARM_THREAD_STATE64_COUNT;
                    thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&observed, &observedCount);
                    if (observed.__pc != (uint64_t)bootstrap) break;
                    if (kill(pid, 0) != 0) break;
                }
                log([NSString stringWithFormat:@"remote call fn=0x%llx slot=0x%llx pc=0x%llx lr=0x%llx sp=0x%llx x0=0x%llx polls=%d gameAlive=%d",
                     (unsigned long long)fn, (unsigned long long)slot,
                     (unsigned long long)observed.__pc, (unsigned long long)observed.__lr,
                     (unsigned long long)observed.__sp, (unsigned long long)observed.__x[0],
                     polls, kill(pid, 0) == 0]);
                mach_port_deallocate(mach_task_self(), thread);
                return observed.__x[0];
            };

            if (consumeAddress) {
                // Reading the payload may need either the executable grant or
                // the plain read grant; issue both and consume both.
                const char *classes[] = {"com.apple.sandbox.executable", "com.apple.app-sandbox.read"};
                typedef char *(*IssueByPid)(const char *, const char *, uint32_t, pid_t);
                typedef char *(*IssueByToken)(const char *, const char *, uint32_t, audit_token_t *);
                for (int i = 0; i < 2; ++i) {
                    IssueByPid byPid = (IssueByPid)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file_to_process_by_pid");
                    IssueByToken byToken = (IssueByToken)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file_to_process");
                    char *one = nullptr;
                    errno = 0;
                    if (byPid) one = byPid(classes[i], path.UTF8String, 0, pid);
                    else if (byToken) {
                        audit_token_t audit{};
                        mach_msg_type_number_t auditCount = TASK_AUDIT_TOKEN_COUNT;
                        if (task_info(task, TASK_AUDIT_TOKEN, (task_info_t)&audit, &auditCount) == KERN_SUCCESS)
                            one = byToken(classes[i], path.UTF8String, 0, &audit);
                    }
                    if (!one) { log([NSString stringWithFormat:@"sandbox grant %s: issue failed errno=%d", classes[i], errno]); continue; }
                    const size_t tokenLength = strnlen(one, 4096);
                    if (!tokenLength || tokenLength >= 4096) { log([NSString stringWithFormat:@"sandbox grant %s: bad token len=%zu", classes[i], tokenLength]); continue; }
                    mach_vm_address_t remote = 0;
                    const kern_return_t allocateResult = mach_vm_allocate(task, &remote, 0x1000, VM_FLAGS_ANYWHERE);
                    const kern_return_t writeResult = allocateResult == KERN_SUCCESS
                        ? mach_vm_write(task, remote, (vm_offset_t)one, (mach_msg_type_number_t)tokenLength + 1) : allocateResult;
                    log([NSString stringWithFormat:@"sandbox grant %s: token=0x%llx page=0x%llx allocate=%d write=%d",
                         classes[i], (unsigned long long)one, (unsigned long long)remote,
                         (int)allocateResult, (int)writeResult]);
                    if (writeResult != KERN_SUCCESS) continue;
                    bootstrapCall((uint64_t)consumeAddress + slide, (uint64_t)remote, 0);
                }
            }
            // dlopen needs a real pthread (TLS), and it needs x1 to carry
            // RTLD_NOW. So the pthread start routine is a small stub that
            // loads its arguments from a context block, calls dlopen, then
            // dlerror on the same thread and stores both results.
            uint64_t handle = 0;
            {
                mach_vm_address_t stub = 0;
                mach_vm_address_t results = 0;
                mach_vm_address_t context = 0;
                if (mach_vm_allocate(task, &stub, 0x4000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS ||
                    mach_vm_allocate(task, &results, 0x1000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS ||
                    mach_vm_allocate(task, &context, 0x1000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
                    log(@"stub allocation failed");
                    break;
                }
                const uint32_t code[] = {
                    0xAA0003F3, 0xF9400269, 0xD63F0120, 0xF9400E6B, 0xF9000160,
                    0xF9401660, 0xF9401E61, 0xF9400669, 0xD63F0120, 0xF9400E6B,
                    0xF9000560, 0xF9401A60, 0xF9401E61, 0xF9400669, 0xD63F0120,
                    0xF9400E6B, 0xF9000960, 0xF9400A6A, 0xD63F0140, 0xF9400E6B,
                    0xF9000D60, 0xF940126C, 0xD61F0180,
                };
                mach_vm_write(task, stub, (vm_offset_t)code, sizeof(code));
                const kern_return_t protectResult = mach_vm_protect(task, stub, 0x4000, false, VM_PROT_READ | VM_PROT_EXECUTE);
                void *dlerrorAddress = dlsym(RTLD_DEFAULT, "dlerror");
                void *getpidAddress = dlsym(RTLD_DEFAULT, "getpid");
                const char *systemPath = "/System/Library/Frameworks/Foundation.framework/Foundation";
                const uint64_t systemPathRemote = (uint64_t)context + 0x100;
                mach_vm_write(task, systemPathRemote, (vm_offset_t)systemPath, (mach_msg_type_number_t)strlen(systemPath) + 1);
                const uint64_t fields[8] = {
                    (uint64_t)getpidAddress + slide,
                    (uint64_t)dlopenAddress,
                    (uint64_t)dlerrorAddress + slide,
                    (uint64_t)results,
                    slidLoop,
                    systemPathRemote,
                    (uint64_t)remotePath,
                    2,
                };
                mach_vm_write(task, context, (vm_offset_t)fields, sizeof(fields));
                log([NSString stringWithFormat:@"stub=0x%llx protect=%d", (unsigned long long)stub, (int)protectResult]);
                bootstrapCall((uint64_t)stub, (uint64_t)context, 0);
                // The game is frozen while the injector is on screen, so the
                // queued call only runs once the player returns to the game.
                // Poll the result cell instead of forcing the call to finish.
                uint64_t values[4] = {};
                kern_return_t readResult = KERN_FAILURE;
                for (int attempt = 0; attempt < 80; ++attempt) {
                    usleep(250000);
                    readResult = ReadMemory(task, results, values, sizeof(values));
                    if (readResult == KERN_SUCCESS && values[0] != 0) break;
                    if (kill(pid, 0) != 0) break;
                }
                log([NSString stringWithFormat:@"stub call read=%d getpid=%llu sys=0x%llx payload=0x%llx error=0x%llx gameAlive=%d",
                     (int)readResult, (unsigned long long)values[0], (unsigned long long)values[1],
                     (unsigned long long)values[2], (unsigned long long)values[3], kill(pid, 0) == 0]);
                if (readResult == KERN_SUCCESS && values[3] > 0x10000) {
                    char message[256] = {};
                    if (ReadMemory(task, values[3], message, sizeof(message) - 1) == KERN_SUCCESS)
                        log([NSString stringWithFormat:@"dlopen error: %s", message]);
                }
                handle = readResult == KERN_SUCCESS ? values[2] : 0;
            }

            NSString *marker = [directory stringByAppendingPathComponent:@"internal-ready.txt"];
            BOOL loaded = NO;
            for (int attempt = 0; attempt < 40 && !loaded; ++attempt) {
                usleep(100000);
                loaded = [[NSFileManager defaultManager] fileExistsAtPath:marker] ||
                         HasImage(task, [dylibName stringByAppendingString:@".dylib"].UTF8String);
            }
            log(loaded ? @"module loaded in the game" : @"module not seen in the game image list");
            mach_port_deallocate(mach_task_self(), task);
            ok = loaded;
        } while (NO);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

@end
