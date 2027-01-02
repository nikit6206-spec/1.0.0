#import "Injector.h"
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach-o/dyld_images.h>
#import <mach/arm/thread_status.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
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
extern "C" int proc_pidpath(int, void *, uint32_t);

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
// is what lets dyld accept our payload at all.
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


struct PulsarMappedSegment { uint64_t vmaddr, vmsize, fileoff, filesize; uint32_t initprot; };

static uint64_t PulsarUleb(const uint8_t **cursor) {
    uint64_t result = 0;
    int bit = 0;
    const uint8_t *p = *cursor;
    uint8_t byte;
    do {
        byte = *p++;
        result |= (uint64_t)(byte & 0x7F) << bit;
        bit += 7;
    } while ((byte & 0x80) && bit < 64);
    *cursor = p;
    return result;
}

static int64_t PulsarSleb(const uint8_t **cursor) {
    int64_t result = 0;
    int bit = 0;
    const uint8_t *p = *cursor;
    uint8_t byte;
    do {
        byte = *p++;
        result |= (int64_t)(byte & 0x7F) << bit;
        bit += 7;
    } while ((byte & 0x80) && bit < 64);
    if (bit < 64 && (byte & 0x40)) result |= -(1LL << bit);
    *cursor = p;
    return result;
}

static void PulsarWrite64(task_t task, uint64_t address, uint64_t value) {
    mach_vm_write(task, address, (vm_offset_t)&value, sizeof(value));
}

static BOOL PulsarManualLoad(task_t task, NSData *data, void (^log)(NSString *),
                             uint64_t (^callRemote)(uint64_t, uint64_t), uint64_t *outBase) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    const size_t length = data.length;
    if (length < sizeof(struct mach_header_64)) { log(@"manual: empty file"); return NO; }
    const struct mach_header_64 *header = (const struct mach_header_64 *)bytes;
    if (header->magic != MH_MAGIC_64) { log(@"manual: not a 64-bit mach-o"); return NO; }

    struct PulsarMappedSegment segments[8] = {};
    int segmentCount = 0;
    const struct dyld_info_command *dyldInfo = NULL;
    uint64_t initAddr = 0, initSize = 0;
    uint64_t selrefAddr = 0, selrefSize = 0, selrefOffset = 0;
    uint64_t classlistAddr = 0, classlistSize = 0, classlistOffset = 0;
    const uint8_t *cursor = bytes + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(struct load_command)) break;
        if (command->cmd == LC_SEGMENT_64 && segmentCount < 8) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)command;
            struct PulsarMappedSegment *mapped = &segments[segmentCount++];
            mapped->vmaddr = seg->vmaddr;
            mapped->vmsize = seg->vmsize;
            mapped->fileoff = seg->fileoff;
            mapped->filesize = seg->filesize;
            mapped->initprot = seg->initprot;
            const uint8_t *sections = (const uint8_t *)seg + sizeof(struct segment_command_64);
            for (uint32_t k = 0; k < seg->nsects; ++k) {
                const struct section_64 *section = (const struct section_64 *)(sections + k * sizeof(struct section_64));
                if (strncmp(section->sectname, "__mod_init_func", 15) == 0) {
                    initAddr = section->addr;
                    initSize = section->size;
                } else if (strncmp(section->sectname, "__objc_selrefs", 15) == 0) {
                    selrefAddr = section->addr;
                    selrefSize = section->size;
                    selrefOffset = section->offset;
                } else if (strncmp(section->sectname, "__objc_classlist", 17) == 0) {
                    classlistAddr = section->addr;
                    classlistSize = section->size;
                    classlistOffset = section->offset;
                }
            }
        } else if ((command->cmd == LC_DYLD_INFO_ONLY || command->cmd == LC_DYLD_INFO) && !dyldInfo) {
            dyldInfo = (const struct dyld_info_command *)command;
        }
        cursor += command->cmdsize;
    }
    if (!segmentCount) { log(@"manual: no segments"); return NO; }

    uint64_t totalSize = 0;
    for (int i = 0; i < segmentCount; ++i) {
        uint64_t end = segments[i].vmaddr + segments[i].vmsize;
        if (end > totalSize) totalSize = end;
    }
    totalSize = (totalSize + 0x3FFF) & ~0x3FFFULL;
    mach_vm_address_t base = 0;
    if (mach_vm_allocate(task, &base, totalSize, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        log(@"manual: vm_allocate failed");
        return NO;
    }
    for (int i = 0; i < segmentCount; ++i) {
        if (segments[i].filesize) {
            mach_vm_write(task, base + segments[i].vmaddr, (vm_offset_t)(bytes + segments[i].fileoff), (mach_msg_type_number_t)segments[i].filesize);
        }
    }
    log([NSString stringWithFormat:@"manual: base=0x%llx size=0x%llx segs=%d", (unsigned long long)base, (unsigned long long)totalSize, segmentCount]);

    // Rebase opcodes: intra-image pointers stored as vm addresses.
    if (dyldInfo && dyldInfo->rebase_size) {
        const uint8_t *p = bytes + dyldInfo->rebase_off;
        const uint8_t *end = p + dyldInfo->rebase_size;
        int type = 0, segIndex = 0;
        uint64_t segOffset = 0;
        int rebased = 0;
        while (p < end) {
            uint8_t byte = *p++;
            uint8_t opcode = byte & 0xF0;
            uint8_t immediate = byte & 0x0F;
            switch (opcode) {
                case 0x00: p = end; break;
                case 0x10: type = immediate; break;
                case 0x20: segIndex = immediate; segOffset = PulsarUleb(&p); break;
                case 0x30: segOffset += PulsarUleb(&p); break;
                case 0x40: segOffset += immediate * 8; break;
                case 0x50:
                case 0x60:
                case 0x70:
                case 0x80: {
                    uint64_t count = (opcode == 0x50) ? immediate : PulsarUleb(&p);
                    uint64_t skip = 0;
                    if (opcode == 0x80) skip = PulsarUleb(&p);
                    for (uint64_t k = 0; k < count && p <= end; ++k) {
                        if (segIndex >= segmentCount) break;
                        uint64_t target = base + segments[segIndex].vmaddr + segOffset;
                        uint64_t fileAddress = segments[segIndex].vmaddr + segOffset;
                        if (fileAddress + 8 <= length) {
                            uint64_t original = 0;
                            memcpy(&original, bytes + fileAddress, sizeof(original));
                            PulsarWrite64(task, target, base + original);
                            rebased++;
                        }
                        segOffset += 8;
                        if (opcode == 0x70) { segOffset += PulsarUleb(&p); break; }
                        if (opcode == 0x80) segOffset += skip;
                    }
                    break;
                }
                default: p = end; break;
            }
            (void)type;
        }
        log([NSString stringWithFormat:@"manual: rebased=%d", rebased]);
    }

    // Bind opcodes: imports resolve through this process's already mapped
    // shared cache (identical addresses in the game).
    for (int pass = 0; dyldInfo && pass < 2; ++pass) {
        const uint32_t bindOffset = pass == 0 ? dyldInfo->bind_off : dyldInfo->lazy_bind_off;
        const uint32_t bindLength = pass == 0 ? dyldInfo->bind_size : dyldInfo->lazy_bind_size;
        if (!bindLength) continue;
        const uint8_t *p = bytes + bindOffset;
        const uint8_t *end = p + bindLength;
        char symbol[256] = {};
        int segIndex = 0;
        uint64_t segOffset = 0;
        int64_t addend = 0;
        int bound = 0, missing = 0;
        while (p < end) {
            uint8_t byte = *p++;
            uint8_t opcode = byte & 0xF0;
            uint8_t immediate = byte & 0x0F;
            if (opcode == 0x00) {
                // In the lazy stream DONE separates entries.
                if (pass == 0) break;
                addend = 0;
                symbol[0] = 0;
                continue;
            }
            switch (opcode) {
                case 0x10: case 0x20: case 0x30: break;
                case 0x40: {
                    size_t n = 0;
                    while (p < end && *p && n + 1 < sizeof(symbol)) symbol[n++] = (char)*p++;
                    symbol[n] = 0;
                    p++;
                    break;
                }
                case 0x50: break;
                case 0x60: addend = PulsarSleb(&p); break;
                case 0x70: segIndex = immediate; segOffset = PulsarUleb(&p); break;
                case 0x80: segOffset += PulsarUleb(&p); break;
                case 0x90: case 0xA0: case 0xB0: case 0xC0: {
                    uint64_t count = 1, skip = 0;
                    if (opcode == 0xA0) skip = PulsarUleb(&p);
                    else if (opcode == 0xB0) skip = immediate * 8;
                    else if (opcode == 0xC0) { count = PulsarUleb(&p); skip = PulsarUleb(&p); }
                    void *resolved = NULL;
                    if (strncmp(symbol, "_OBJC_CLASS_$_", 14) == 0) {
                        resolved = (__bridge void *)objc_getClass(symbol + 14);
                    } else if (strncmp(symbol, "_OBJC_METACLASS_$_", 18) == 0) {
                        resolved = (__bridge void *)objc_getMetaClass(symbol + 18);
                    } else if (symbol[0]) {
                        // Mach-O symbol names carry a leading underscore; dlsym
                        // wants the plain C name.
                        if (symbol[0] == '_') resolved = dlsym(RTLD_DEFAULT, symbol + 1);
                        if (!resolved) resolved = dlsym(RTLD_DEFAULT, symbol);
                    }
                    if (!resolved) {
                        missing++;
                        log([NSString stringWithFormat:@"manual: missing symbol %s", symbol]);
                    }
                    for (uint64_t k = 0; k < count && segIndex < segmentCount; ++k) {
                        uint64_t target = base + segments[segIndex].vmaddr + segOffset + (uint64_t)addend;
                        PulsarWrite64(task, target, (uint64_t)resolved);
                        bound++;
                        segOffset += skip;
                    }
                    break;
                }
                default: p = end; break;
            }
        }
        log([NSString stringWithFormat:@"manual: bound%s=%d missing=%d", pass == 0 ? "" : " (lazy)", bound, missing]);
    }

    // Selector references must be registered with the objc runtime: without
    // dyld nobody turns the in-image method-name strings into selectors.
    void *selRegister = dlsym(RTLD_DEFAULT, "sel_registerName");
    if (0 && selrefAddr && selrefSize && selRegister) {
        int fixed = 0;
        for (uint64_t i = 0; i + 8 <= selrefSize; i += 8) {
            uint64_t original = 0;
            memcpy(&original, bytes + selrefOffset + i, sizeof(original));
            if (!original) continue;
            const uint64_t selector = callRemote((uint64_t)selRegister, base + original);
            PulsarWrite64(task, base + selrefAddr + i, selector);
            fixed++;
        }
        log([NSString stringWithFormat:@"manual: selectors fixed=%d", fixed]);
    }

    // Segment protections.
    for (int i = 0; i < segmentCount; ++i) {
        vm_prot_t prot = 0;
        if (segments[i].initprot & VM_PROT_READ) prot |= VM_PROT_READ;
        if (segments[i].initprot & VM_PROT_WRITE) prot |= VM_PROT_WRITE;
        if (segments[i].initprot & VM_PROT_EXECUTE) prot |= VM_PROT_EXECUTE;
        mach_vm_protect(task, base + segments[i].vmaddr, segments[i].vmsize, false, prot);
    }

    // Make the payload's classes visible to the objc runtime.
    void *getClass = dlsym(RTLD_DEFAULT, "objc_getClass");
    (void)getClass;
    if (classlistAddr && classlistSize) {
        const int classes = (int)(classlistSize / 8);
        for (int i = 0; i < classes; ++i) {
            uint64_t original = 0;
            memcpy(&original, bytes + classlistOffset + i * 8, sizeof(original));
            const uint64_t classObject = base + original;
            const char *name = (const char *)classObject;
            (void)name;
            log([NSString stringWithFormat:@"manual: class %d at 0x%llx", i, (unsigned long long)classObject]);
        }
    }

    // Run the initializers.
    if (initAddr && initSize) {
        int inits = (int)(initSize / 8);
        for (int i = 0; i < inits; ++i) {
            uint64_t original = 0;
            memcpy(&original, bytes + initAddr + i * 8, sizeof(original));
            const uint64_t functionAddress = base + original;
            log([NSString stringWithFormat:@"manual: init %d at 0x%llx", i, (unsigned long long)functionAddress]);
            callRemote(functionAddress, 0);
        }
    }
    *outBase = base;
    return YES;
}

extern "C" int posix_spawnattr_set_persona_np(const posix_spawnattr_t *, uid_t, uint32_t);
extern "C" int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t *, uid_t);
extern "C" int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t *, uid_t);

// Re-run ourselves as root (TrollStore root-spawn persona) to place the payload
// where the game's sandbox allows executable mappings.
static NSString *PulsarIssueWriteToken(NSString *path, void (^log)(NSString *)) {
    typedef char *(*Issue)(const char *, const char *, uint32_t, pid_t);
    Issue issue = (Issue)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file_to_process_by_pid");
    if (!issue) return nil;
    const char *classes[] = {"com.apple.app-sandbox.read-write", "com.apple.sandbox.read-write",
                             "com.apple.sandbox.executable", "com.apple.app-sandbox.read"};
    for (int i = 0; i < 4; ++i) {
        errno = 0;
        char *token = issue(classes[i], path.UTF8String, 0, getpid());
        log([NSString stringWithFormat:@"write token %s -> %@ errno=%d", classes[i], token ? @"ok" : @"nil", errno]);
        if (token) {
            NSString *result = [NSString stringWithUTF8String:token];
            free(token);
            return result;
        }
    }
    return nil;
}

static BOOL PulsarCopyAsRoot(NSString *source, NSString *destination, void (^log)(NSString *)) {
    NSString *executable = NSBundle.mainBundle.executablePath;
    NSString *token = PulsarIssueWriteToken(destination, log);
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_set_persona_np(&attributes, 99, 1);
    posix_spawnattr_set_persona_uid_np(&attributes, 0);
    posix_spawnattr_set_persona_gid_np(&attributes, 0);
    char *arguments[] = {
        (char *)executable.UTF8String,
        (char *)"--copy-root",
        (char *)source.UTF8String,
        (char *)destination.UTF8String,
        (char *)(token.length ? token.UTF8String : ""),
        NULL,
    };
    // Replace this process with the root helper: a child spawned with the
    // persona keeps its own sandbox, an exec in place inherits ours (which the
    // no-sandbox entitlement leaves open).
    pid_t child = 0;
    [[NSFileManager defaultManager] removeItemAtPath:@"/var/tmp/pulsar-helper.log" error:nil];
    const int spawnResult = posix_spawn(&child, executable.UTF8String, NULL, &attributes, arguments, environ);
    posix_spawnattr_destroy(&attributes);
    log([NSString stringWithFormat:@"root spawn(exec) -> %d errno=%d", spawnResult, errno]);
    if (spawnResult == 0) {
        int status = 0;
        for (int i = 0; i < 200; ++i) {
            if (waitpid(child, &status, WNOHANG) == child) break;
            usleep(50000);
        }
    }
    NSString *report = [NSString stringWithContentsOfFile:@"/var/tmp/pulsar-helper.log" encoding:NSUTF8StringEncoding error:nil];
    log([NSString stringWithFormat:@"root copy report=%@",
         report ? [report stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"(none)"]);
    return report.length > 0;
}

static BOOL PulsarSpawnSelfWithArgs(NSArray<NSString *> *extraArguments, void (^log)(NSString *)) {
    NSString *executable = NSBundle.mainBundle.executablePath;
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_set_persona_np(&attributes, 99, 1);
    posix_spawnattr_set_persona_uid_np(&attributes, 0);
    posix_spawnattr_set_persona_gid_np(&attributes, 0);
    NSMutableArray<NSString *> *full = [NSMutableArray arrayWithObject:executable];
    [full addObjectsFromArray:extraArguments];
    char **arguments = (char **)calloc(full.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < full.count; ++i) arguments[i] = (char *)full[i].UTF8String;
    pid_t child = 0;
    const int spawnResult = posix_spawn(&child, executable.UTF8String, NULL, &attributes, arguments, environ);
    free(arguments);
    posix_spawnattr_destroy(&attributes);
    if (spawnResult != 0) {
        log([NSString stringWithFormat:@"helper spawn failed errno=%d", errno]);
        return NO;
    }
    int status = 0;
    waitpid(child, &status, 0);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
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
            {
                void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
                (void)sec;
                typedef void *(*SecTaskCreateFromSelfFn)(void *);
                typedef void *(*SecTaskCopyValueFn)(void *, void *, void *);
                SecTaskCreateFromSelfFn createTask = (SecTaskCreateFromSelfFn)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
                SecTaskCopyValueFn copyValue = (SecTaskCopyValueFn)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
                if (createTask && copyValue) {
                    void *taskRef = createTask(NULL);
                    const char *keys[] = {"com.apple.private.security.no-sandbox", "platform-application", "task_for_pid-allow"};
                    for (int i = 0; i < 3; ++i) {
                        NSString *key = [NSString stringWithUTF8String:keys[i]];
                        void *raw = copyValue(taskRef, (__bridge void *)key, NULL);
                        id value = (__bridge id)raw;
                        log([NSString stringWithFormat:@"entitlement %s = %@", keys[i], value ? [value description] : @"(nil)"]);
                    }
                } else {
                    log(@"SecTask API unavailable");
                }
            }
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
            NSString *stalePayload = nil;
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

            // The game's sandbox blocks mmap() of executables inside its data
            // container; its own bundle is the place it is allowed to load
            // code from, so try to stage the payload right next to the game
            // binary first and fall back to the container.
            char exePath[4096] = {};
            if (proc_pidpath(pid, exePath, sizeof(exePath)) > 0) {
                NSString *gameBundle = [[NSString stringWithUTF8String:exePath] stringByDeletingLastPathComponent];
                NSString *bundlePayload = [gameBundle stringByAppendingPathComponent:[dylibName stringByAppendingString:@".dylib"]];
                NSError *bundleError = nil;
                [[NSFileManager defaultManager] removeItemAtPath:bundlePayload error:nil];
                if ([[NSFileManager defaultManager] copyItemAtPath:source toPath:bundlePayload error:&bundleError]) {
                    chmod(bundlePayload.UTF8String, 0644);
                    path = bundlePayload;
                    log([NSString stringWithFormat:@"bundle payload: %@", path]);
                } else {
                    log([NSString stringWithFormat:@"bundle copy failed: %@", bundleError.localizedDescription]);
                    // RootHide lets the game mmap code from its jbroot usr/lib,
                    // so the payload is staged there.
                    NSString *jbroot = nil;
                    for (NSString *entry in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application" error:nil]) {
                        if ([entry hasPrefix:@".jbroot-"]) {
                            jbroot = [@"/var/containers/Bundle/Application" stringByAppendingPathComponent:entry];
                            break;
                        }
                    }
                    NSString *jbrootPayload = nil;
                    if (jbroot.length) {
                        NSData *payloadData = [NSData dataWithContentsOfFile:source];
                        NSString *rootDirectory = [jbroot stringByAppendingPathComponent:@"usr/lib/pulsar-internal"];
                        NSString *rootCandidate = [rootDirectory stringByAppendingPathComponent:[dylibName stringByAppendingString:@".dylib"]];
                        if ([[NSFileManager defaultManager] fileExistsAtPath:rootCandidate]) stalePayload = rootCandidate;
                        log([NSString stringWithFormat:@"uid=%d euid=%d groups=%d", getuid(), geteuid(), getgroups(0, NULL)]);
                        // The game can only map code out of jbroot usr/lib, so the
                        // fresh payload has to land exactly there.
                        errno = 0;
                        mkdir(rootDirectory.UTF8String, 0755);
                        errno = 0;
                        int fd = open(rootCandidate.UTF8String, O_CREAT | O_TRUNC | O_WRONLY, 0644);
                        log([NSString stringWithFormat:@"jbroot open %@ -> %d errno=%d (%s)", rootCandidate, fd, errno, strerror(errno)]);
                        if (fd >= 0) {
                            ssize_t written = write(fd, payloadData.bytes, payloadData.length);
                            close(fd);
                            log([NSString stringWithFormat:@"jbroot write -> %zd of %lu", written, (unsigned long)payloadData.length]);
                            if (written == (ssize_t)payloadData.length) {
                                jbrootPayload = rootCandidate;
                                log([NSString stringWithFormat:@"jbroot payload: %@", jbrootPayload]);
                            }
                        }
                        if (!jbrootPayload.length) {
                            if (PulsarCopyAsRoot(source, rootCandidate, log) &&
                                [[NSFileManager defaultManager] fileExistsAtPath:rootCandidate]) {
                                jbrootPayload = rootCandidate;
                                log([NSString stringWithFormat:@"root payload: %@", jbrootPayload]);
                            }
                        }
                        if (!jbrootPayload.length) {
                            NSString *tmpCandidate = [[jbroot stringByAppendingPathComponent:@"tmp"]
                                                      stringByAppendingPathComponent:[dylibName stringByAppendingString:@".dylib"]];
                            errno = 0;
                            int tmpFd = open(tmpCandidate.UTF8String, O_CREAT | O_TRUNC | O_WRONLY, 0644);
                            log([NSString stringWithFormat:@"jbroot open %@ -> %d errno=%d (%s)", tmpCandidate, tmpFd, errno, strerror(errno)]);
                            if (tmpFd >= 0) {
                                ssize_t written = write(tmpFd, payloadData.bytes, payloadData.length);
                                close(tmpFd);
                                log([NSString stringWithFormat:@"jbroot write -> %zd of %lu", written, (unsigned long)payloadData.length]);
                                if (written == (ssize_t)payloadData.length) jbrootPayload = tmpCandidate;
                            }
                        }
                        if (jbrootPayload.length) path = jbrootPayload;
                        log([NSString stringWithFormat:@"payload path: %@ (stale=%@)", path, stalePayload ?: @"(none)"]);
                    }
                }
            }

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

            // One parked thread (sitting in the `b .` gadget)
            // whose thread state we rewrite for every call: x0.. carry the
            // arguments, pc = the function, lr = the loop gadget so the
            // function returns right back into the park. The kernel signs the
            // pc for arm64e, so retab inside dlopen is happy.
            mach_vm_address_t callStack = 0;
            if (mach_vm_allocate(task, &callStack, 0x8000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
                log(@"call stack allocation failed");
                break;
            }
            // The parked thread is created with pthread_create_from_mach_thread
            // so dlopen sees a real pthread (TLS and all): the raw mach thread
            // calls it with the loop gadget as the start routine and the new
            // pthread just spins there. We then find its thread port among the
            // newly appeared threads.
            mach_vm_address_t slot = 0;
            if (mach_vm_allocate(task, &slot, 0x400, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
                log(@"slot allocation failed");
                break;
            }
            thread_act_array_t before = NULL;
            mach_msg_type_number_t beforeCount = 0;
            task_threads(task, &before, &beforeCount);
            arm_thread_state64_t bootState;
            memset(&bootState, 0, sizeof(bootState));
            bootState.__x[0] = (uint64_t)slot;
            bootState.__x[1] = 0;
            bootState.__x[2] = slidLoop;
            bootState.__x[3] = 0;
            bootState.__pc = (uint64_t)bootstrap;
            bootState.__lr = slidLoop;
            bootState.__sp = (uint64_t)(callStack + 0x7000);
            thread_t raw = MACH_PORT_NULL;
            const kern_return_t bootCreated = thread_create_running(task, ARM_THREAD_STATE64,
                                                                    (thread_state_t)&bootState,
                                                                    ARM_THREAD_STATE64_COUNT, &raw);
            log([NSString stringWithFormat:@"bootstrap thread port=0x%x kr=%d", raw, (int)bootCreated]);
            if (bootCreated != KERN_SUCCESS) break;
            thread_t parked = MACH_PORT_NULL;
            for (int attempt = 0; attempt < 300 && parked == MACH_PORT_NULL; ++attempt) {
                usleep(100000);
                if (kill(pid, 0) != 0) break;
                thread_act_array_t after = NULL;
                mach_msg_type_number_t afterCount = 0;
                task_threads(task, &after, &afterCount);
                for (mach_msg_type_number_t i = 0; i < afterCount; ++i) {
                    if (after[i] == raw) continue;
                    bool known = false;
                    for (mach_msg_type_number_t j = 0; j < beforeCount; ++j)
                        if (before[j] == after[i]) known = true;
                    if (known) continue;
                    arm_thread_state64_t st;
                    memset(&st, 0, sizeof(st));
                    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
                    thread_get_state(after[i], ARM_THREAD_STATE64, (thread_state_t)&st, &count);
                    log([NSString stringWithFormat:@"new thread port=0x%x pc=0x%llx sp=0x%llx x0=0x%llx",
                         after[i], (unsigned long long)st.__pc, (unsigned long long)st.__sp,
                         (unsigned long long)st.__x[0]]);
                    if (st.__pc == slidLoop && st.__sp != (uint64_t)(callStack + 0x7000)) {
                        parked = after[i];
                        log([NSString stringWithFormat:@"parked pthread port=0x%x attempt=%d", parked, attempt]);
                        break;
                    }
                }
            }
            if (parked == MACH_PORT_NULL) { log(@"parked pthread not found"); break; }

            auto remoteCall = [&](uint64_t fn, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) -> uint64_t {
                arm_thread_state64_t callState;
                memset(&callState, 0, sizeof(callState));
                mach_msg_type_number_t callCount = ARM_THREAD_STATE64_COUNT;
                thread_get_state(parked, ARM_THREAD_STATE64, (thread_state_t)&callState, &callCount);
                callState.__x[0] = a0;
                callState.__x[1] = a1;
                callState.__x[2] = a2;
                callState.__x[3] = a3;
                callState.__pc = fn;
                callState.__lr = slidLoop;
                const kern_return_t sr = thread_set_state(parked, ARM_THREAD_STATE64,
                                                          (thread_state_t)&callState, ARM_THREAD_STATE64_COUNT);
                const kern_return_t rr = thread_resume(parked);
                arm_thread_state64_t observed;
                memset(&observed, 0, sizeof(observed));
                mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
                int polls = 0;
                for (; polls < 120; ++polls) {
                    usleep(100000);
                    count = ARM_THREAD_STATE64_COUNT;
                    if (thread_get_state(parked, ARM_THREAD_STATE64, (thread_state_t)&observed, &count) != KERN_SUCCESS) break;
                    if (observed.__pc == slidLoop) break;
                    if (kill(pid, 0) != 0) break;
                    if (polls % 20 == 19)
                        log([NSString stringWithFormat:@"  still in call: pc=0x%llx x0=0x%llx x16=0x%llx",
                             (unsigned long long)observed.__pc, (unsigned long long)observed.__x[0],
                             (unsigned long long)observed.__x[16]]);
                }
                log([NSString stringWithFormat:@"call fn=0x%llx set=%d resume=%d pc=0x%llx x0=0x%llx x16=0x%llx polls=%d gameAlive=%d",
                     (unsigned long long)fn, (int)sr, (int)rr,
                     (unsigned long long)observed.__pc, (unsigned long long)observed.__x[0],
                     (unsigned long long)observed.__x[16], polls, kill(pid, 0) == 0]);
                if (observed.__pc != slidLoop && observed.__pc > 0x10000) {
                    uint32_t snippet[4] = {};
                    if (ReadMemory(task, observed.__pc, snippet, sizeof(snippet)) == KERN_SUCCESS)
                        log([NSString stringWithFormat:@"  code at pc: %08x %08x %08x %08x",
                             snippet[0], snippet[1], snippet[2], snippet[3]]);
                }
                return observed.__x[0];
            };

            // The game's sandbox blocks mmap() of files outside its own
            // sandbox rules, so hand it a sandbox extension for the payload
            // and consume it on the parked thread.
            void *consumeAddress = dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
            typedef char *(*IssueByPid)(const char *, const char *, uint32_t, pid_t);
            IssueByPid issueByPid = (IssueByPid)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file_to_process_by_pid");
            const char *grantClasses[] = {"com.apple.sandbox.executable", "com.apple.app-sandbox.read"};
            for (int i = 0; consumeAddress && issueByPid && i < 2; ++i) {
                errno = 0;
                char *token = issueByPid(grantClasses[i], path.UTF8String, 0, pid);
                if (!token) {
                    log([NSString stringWithFormat:@"sandbox issue %s failed errno=%d", grantClasses[i], errno]);
                    continue;
                }
                const size_t tokenLength = strnlen(token, 4096);
                mach_vm_address_t remoteToken = 0;
                if (mach_vm_allocate(task, &remoteToken, 0x1000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
                    log(@"sandbox token allocation failed");
                    free(token);
                    continue;
                }
                mach_vm_write(task, remoteToken, (vm_offset_t)token, (mach_msg_type_number_t)tokenLength + 1);
                const uint64_t consumed = remoteCall((uint64_t)consumeAddress + slide, (uint64_t)remoteToken, 0, 0, 0);
                log([NSString stringWithFormat:@"sandbox consume %s -> 0x%llx", grantClasses[i], (unsigned long long)consumed]);
                free(token);
            }

            // Probe which jbroot directories accept new files; the game can
            // only mmap executables from the jailbreak root.
            {
                NSString *jbrootProbe = nil;
                for (NSString *entry in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application" error:nil]) {
                    if ([entry hasPrefix:@".jbroot-"]) {
                        jbrootProbe = [@"/var/containers/Bundle/Application" stringByAppendingPathComponent:entry];
                        break;
                    }
                }
                if (jbrootProbe.length) {
                    const char *probeDirs[] = {"usr/lib/pulsar-internal", "usr/lib", "tmp", "var/tmp"};
                    for (int i = 0; i < 4; ++i) {
                        NSString *probePath = [NSString stringWithFormat:@"%@/%@/.pulsar-write-test-%d", jbrootProbe, @(probeDirs[i]), getpid()];
                        const char *cPath = probePath.UTF8String;
                        errno = 0;
                        int fd = open(cPath, O_CREAT | O_WRONLY, 0644);
                        log([NSString stringWithFormat:@"write probe %@ -> %d errno=%d (%s)", probePath, fd, errno, strerror(errno)]);
                        if (fd >= 0) { close(fd); unlink(cPath); }
                    }
                }
            }

            void *getpidAddress = dlsym(RTLD_DEFAULT, "getpid");
            const uint64_t remotePid = remoteCall((uint64_t)getpidAddress + slide, 0, 0, 0, 0);
            log([NSString stringWithFormat:@"getpid call -> %llu (expected %d)", (unsigned long long)remotePid, (int)pid]);

            const uint64_t handle = remoteCall((uint64_t)dlopenAddress, (uint64_t)remotePath, 2, 0, 0);
            log([NSString stringWithFormat:@"dlopen handle=0x%llx", (unsigned long long)handle]);
            if (!handle) {
                void *dlerrorAddress = dlsym(RTLD_DEFAULT, "dlerror");
                const uint64_t reason = remoteCall((uint64_t)dlerrorAddress + slide, 0, 0, 0, 0);
                log([NSString stringWithFormat:@"dlerror pointer=0x%llx", (unsigned long long)reason]);
                if (reason > 0x10000) {
                    char message[1024] = {};
                    if (ReadMemory(task, reason, message, sizeof(message) - 1) == KERN_SUCCESS) {
                        NSString *text = [NSString stringWithUTF8String:message];
                        if (!text) text = @"(unreadable)";
                        log([NSString stringWithFormat:@"dlerror: %@", text]);
                        if (text.length > 200)
                            log([NSString stringWithFormat:@"dlerror hexlen=%lu", (unsigned long)text.length]);
                    }
                }
                // dyld refused the fresh copy: fall back to whatever already
                // sits in jbroot usr/lib (it is the one path the game's
                // sandbox lets map code from).
                if (stalePayload.length && ![path isEqualToString:stalePayload]) {
                    NSString *staleDirectory = stalePayload.stringByDeletingLastPathComponent;
                    (void)staleDirectory;
                    for (int c = 0; consumeAddress && issueByPid && c < 2; ++c) {
                        char *token = issueByPid(grantClasses[c], stalePayload.UTF8String, 0, pid);
                        if (!token) continue;
                        const size_t tokenLength = strnlen(token, 4096);
                        mach_vm_address_t remoteToken = 0;
                        if (mach_vm_allocate(task, &remoteToken, 0x1000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { free(token); continue; }
                        mach_vm_write(task, remoteToken, (vm_offset_t)token, (mach_msg_type_number_t)tokenLength + 1);
                        const uint64_t consumedStale = remoteCall((uint64_t)consumeAddress + slide, (uint64_t)remoteToken, 0, 0, 0);
                        log([NSString stringWithFormat:@"stale sandbox consume %s -> 0x%llx", grantClasses[c], (unsigned long long)consumedStale]);
                        free(token);
                    }
                    mach_vm_address_t stalePathRemote = 0;
                    if (mach_vm_allocate(task, &stalePathRemote, 0x1000, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) {
                        const char *staleUtf8 = stalePayload.UTF8String;
                        mach_vm_write(task, stalePathRemote, (vm_offset_t)staleUtf8, (mach_msg_type_number_t)strlen(staleUtf8) + 1);
                        const uint64_t staleHandle = remoteCall((uint64_t)dlopenAddress, (uint64_t)stalePathRemote, 2, 0, 0);
                        log([NSString stringWithFormat:@"stale dlopen handle=0x%llx path=%@", (unsigned long long)staleHandle, stalePayload]);
                    }
                }
                // (manual mapping is disabled: it crashes the game)
                if (0) {
                    // dyld will not map our file (sandbox), so map it ourselves:
                    // segments, rebase/bind and the module initializer.
                    log(@"manual mapping the payload");
                    NSData *payloadData = [NSData dataWithContentsOfFile:path];
                    uint64_t (^remoteCallOne)(uint64_t, uint64_t) = ^uint64_t(uint64_t fn, uint64_t a0) {
                        return remoteCall(fn, a0, 0, 0, 0);
                    };
                    uint64_t manualBase = 0;
                    const BOOL manualLoaded = payloadData ?
                        PulsarManualLoad(task, payloadData, log, remoteCallOne, &manualBase) : NO;
                    log(manualLoaded ? @"manual map finished" : @"manual map failed");
                    NSString *crashCopy = [NSTemporaryDirectory() stringByAppendingPathComponent:@"pulsar-crash.ips"];
                    [[NSFileManager defaultManager] removeItemAtPath:crashCopy error:nil];
                    if (PulsarSpawnSelfWithArgs(@[@"--copy-crash", crashCopy], log)) {
                        NSString *text = [NSString stringWithContentsOfFile:crashCopy encoding:NSUTF8StringEncoding error:nil];
                        log([NSString stringWithFormat:@"crash report bytes=%lu", (unsigned long)text.length]);
                        if (text.length) {
                            NSRange range = [text rangeOfString:@"\"triggered\" : true"];
                            if (range.location == NSNotFound) range = [text rangeOfString:@"triggered"];
                            NSUInteger start = range.location == NSNotFound ? 0 :
                                (range.location > 1200 ? range.location - 1200 : 0);
                            NSUInteger available = text.length - start;
                            NSUInteger length = available < 2000 ? available : 2000;
                            log([NSString stringWithFormat:@"crash tail: %@", [text substringWithRange:NSMakeRange(start, length)]]);
                        }
                    }
                }
            }

            // The parked thread has done its job; do not leave a spinning
            // thread inside the game process.
            if (parked != MACH_PORT_NULL) {
                const kern_return_t terminate = thread_terminate(parked);
                log([NSString stringWithFormat:@"parked thread terminated=%d", (int)terminate]);
                mach_port_deallocate(mach_task_self(), parked);
            }

            NSString *marker = [directory stringByAppendingPathComponent:@"internal-ready.txt"];
            BOOL loaded = NO;
            for (int attempt = 0; attempt < 40 && !loaded; ++attempt) {
                usleep(100000);
                loaded = [[NSFileManager defaultManager] fileExistsAtPath:marker] ||
                         HasImage(task, [dylibName stringByAppendingString:@".dylib"].UTF8String);
            }
            log(loaded ? @"module loaded in the game" : @"module not seen in the game image list");
            NSString *diagFile = [directory stringByAppendingPathComponent:@"pulsar-diag.txt"];
            NSString *diagText = [NSString stringWithContentsOfFile:diagFile encoding:NSUTF8StringEncoding error:nil];
            if (diagText.length) log([NSString stringWithFormat:@"internal diag: %@", diagText]);
            else log(@"internal diag: (none yet)");
            mach_port_deallocate(mach_task_self(), task);
            ok = loaded;
        } while (NO);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

@end
