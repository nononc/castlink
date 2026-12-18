// 本文件部分逻辑改写自以下开源项目（完整声明与上游文件头见仓库根目录 `THIRD_PARTY_NOTICES.md`）：
// - forcequitOS/worse_query（https://github.com/forcequitOS/worse_query，提交 d1540e2，GPL-3.0）：
//   `worse_query/worse_query.m` 中的 `libsystem_containermanager.dylib` class-7 / part-3 查询序列；
// - lostfnm/hotd0g（https://github.com/lostfnm/hotd0g，提交 7419636，GPL-3.0）与
//   kolbicz/WQFiles（https://github.com/kolbicz/WQFiles，提交 6ffccb4，GPL-3.0-or-later）：
//   `Hotd0gShim.m` / `WQHotdog.m` / `WQAccess.m` / `WQAccessSafety.h` 中的 `VoiceShortcuts` XPC 书签解析、
//   签名身份诊断与 App Group 真实根目录解析；
// - LinkPass888/CarCanvas（https://github.com/LinkPass888/CarCanvas，提交 1378038，GPL-3.0）：
//   `CCBitmapWriter.m` / `CCContainerQuery.m` / `CCContainerScanner.m` 中的 `UIImage` CPBitmap 读写 ABI 校验与容器属性读取。

#include "WallpaperSandboxBridge.h"

#if __APPLE__

#import <TargetConditionals.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

// MARK: - 动态符号绑定（避免直接引用 iOS 私有头文件与 API_UNAVAILABLE 标注）

typedef void *CLKSecTaskRef;
typedef CLKSecTaskRef (*CLKSecTaskCreateFromSelfFn)(CFAllocatorRef _Nullable);
typedef CFTypeRef _Nullable (*CLKSecTaskCopyValueFn)(CLKSecTaskRef, CFStringRef, CFErrorRef _Nullable *_Nullable);
typedef CFStringRef _Nullable (*CLKSecTaskCopySigningIDFn)(CLKSecTaskRef, CFErrorRef _Nullable *_Nullable);

typedef void *(*CLKCQCreateFn)(void);
typedef void (*CLKCQSetU64Fn)(void *, uint64_t);
typedef void (*CLKCQSetIDsFn)(void *, void *);
typedef void *(*CLKCQSingleResultFn)(void *);
typedef void (*CLKCQIterateFn)(void *, bool (^)(void *));
typedef void (*CLKCQFreeFn)(void *);
typedef char *(*CLKCQCopyTokenFn)(void *);
typedef const char *(*CLKCOGetPathFn)(void *);
typedef const char *(*CLKCOGetIDFn)(void *);

typedef void *(*CLKXPCStringCreateFn)(const char *);
typedef void (*CLKXPCReleaseFn)(void *);
typedef int64_t (*CLKSandboxConsumeFn)(const char *);
typedef int (*CLKSandboxReleaseFn)(int64_t);
typedef int (*CLKSandboxCheckFn)(pid_t, const char *, int, ...);
typedef ssize_t (*CLKFsGetPathFn)(char *, size_t, fsid_t *, uint64_t);

struct CLKContainerManagerSymbols {
    void *handle;
    CLKCQCreateFn create;
    CLKCQSetU64Fn setClass;
    CLKCQSetIDsFn setGroupIdentifiers;
    CLKCQSetIDsFn setIdentifiers;
    CLKCQSetU64Fn setFlags;
    CLKCQSetU64Fn setPart;
    CLKCQSingleResultFn singleResult;
    CLKCQIterateFn iterateSync;
    CLKCQFreeFn freeQuery;
    CLKCQCopyTokenFn copyToken;
    CLKCOGetPathFn getPath;
    CLKCOGetIDFn getIdentifier;
    CLKXPCStringCreateFn xpcStringCreate;
    CLKXPCReleaseFn xpcRelease;
};

static const struct CLKContainerManagerSymbols *CLKCMSymbols(void) {
    static struct CLKContainerManagerSymbols sym;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
        sym.handle = h;
        if (h) {
            sym.create = (CLKCQCreateFn)dlsym(h, "container_query_create");
            sym.setClass = (CLKCQSetU64Fn)dlsym(h, "container_query_set_class");
            sym.setGroupIdentifiers = (CLKCQSetIDsFn)dlsym(h, "container_query_set_group_identifiers");
            sym.setIdentifiers = (CLKCQSetIDsFn)dlsym(h, "container_query_set_identifiers");
            sym.setFlags = (CLKCQSetU64Fn)dlsym(h, "container_query_operation_set_flags");
            sym.setPart = (CLKCQSetU64Fn)dlsym(h, "container_query_operation_set_part");
            sym.singleResult = (CLKCQSingleResultFn)dlsym(h, "container_query_get_single_result");
            sym.iterateSync = (CLKCQIterateFn)dlsym(h, "container_query_iterate_results_sync");
            sym.freeQuery = (CLKCQFreeFn)dlsym(h, "container_query_free");
            sym.copyToken = (CLKCQCopyTokenFn)dlsym(h, "container_copy_sandbox_token");
            sym.getPath = (CLKCOGetPathFn)dlsym(h, "container_object_get_path");
            sym.getIdentifier = (CLKCOGetIDFn)dlsym(h, "container_object_get_identifier");
            if (!sym.getIdentifier) {
                sym.getIdentifier = (CLKCOGetIDFn)dlsym(h, "container_result_get_identifier");
            }
        }
        sym.xpcStringCreate = (CLKXPCStringCreateFn)dlsym(RTLD_DEFAULT, "xpc_string_create");
        sym.xpcRelease = (CLKXPCReleaseFn)dlsym(RTLD_DEFAULT, "xpc_release");
    });
    return &sym;
}

static CLKSandboxConsumeFn CLKSandboxConsume(void) {
    static CLKSandboxConsumeFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (CLKSandboxConsumeFn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
    });
    return fn;
}

static CLKSandboxReleaseFn CLKSandboxRelease(void) {
    static CLKSandboxReleaseFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (CLKSandboxReleaseFn)dlsym(RTLD_DEFAULT, "sandbox_extension_release");
    });
    return fn;
}

static NSString *CLKCanonicalPrivateVarPath(NSString *path) {
    if (!path.length) return @"";
    if ([path isEqualToString:@"/var"] || [path hasPrefix:@"/var/"]) {
        return [@"/private" stringByAppendingString:path];
    }
    return path;
}

static NSString *CLKStripPrivateVarPrefix(NSString *path) {
    if ([path hasPrefix:@"/private/var/"]) {
        return [path substringFromIndex:8];
    }
    return path;
}

static BOOL CLKIsDirectoryNoFollow(NSString *path) {
    if (!path.length) return NO;
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

// MARK: - SecTask 权限与签名诊断

static void CLKLoadSecurityIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        (void)dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_LOCAL);
    });
}

static CLKSecTaskRef _Nullable CLKCreateSelfSecTask(void) {
    CLKLoadSecurityIfNeeded();
    static CLKSecTaskCreateFromSelfFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (CLKSecTaskCreateFromSelfFn)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    });
    return fn ? fn(kCFAllocatorDefault) : NULL;
}

static CFTypeRef _Nullable CLKCopySelfEntitlement(CFStringRef key) {
    static CLKSecTaskCopyValueFn copyFn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        copyFn = (CLKSecTaskCopyValueFn)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    });
    if (!copyFn) return NULL;
    CLKSecTaskRef task = CLKCreateSelfSecTask();
    if (!task) return NULL;
    CFTypeRef value = copyFn(task, key, NULL);
    CFRelease(task);
    return value;
}

static BOOL CLKBoolEntitlement(CFStringRef key) {
    CFTypeRef value = CLKCopySelfEntitlement(key);
    if (!value) return NO;
    BOOL result = (CFGetTypeID(value) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return result;
}

NSArray<NSString *> *CLKWallpaperEntitledAppGroups(void) {
    CFTypeRef raw = CLKCopySelfEntitlement(CFSTR("com.apple.security.application-groups"));
    if (!raw) return @[];
    id bridged = CFBridgingRelease(raw);
    if (![bridged isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    for (id item in (NSArray *)bridged) {
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
            [groups addObject:item];
        }
    }
    return groups;
}

static NSString *_Nullable CLKSiriClientBundleID(NSString *_Nullable appID, NSString *_Nullable signingID) {
    if (appID.length > 0) {
        NSRange dot = [appID rangeOfString:@"."];
        if (dot.location == NSNotFound) return appID;
        NSString *sub = [appID substringFromIndex:NSMaxRange(dot)];
        return sub.length > 0 ? sub : nil;
    }
    return signingID.length > 0 ? signingID : nil;
}

static int CLKLaunchServicesRecordState(NSString *bundleID) {
    if (!bundleID.length) return -1;
    Class recordCls = NSClassFromString(@"LSBundleRecord");
    SEL currentSel = NSSelectorFromString(@"bundleRecordForCurrentProcess");
    if (recordCls && [recordCls respondsToSelector:currentSel]) {
        id record = ((id (*)(id, SEL))objc_msgSend)(recordCls, currentSel);
        if (!record) return 0;
        SEL idSel = NSSelectorFromString(@"bundleIdentifier");
        if (![record respondsToSelector:idSel]) return -1;
        id recorded = ((id (*)(id, SEL))objc_msgSend)(record, idSel);
        return ([recorded isKindOfClass:[NSString class]] && [recorded isEqualToString:bundleID]) ? 1 : 0;
    }
    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    SEL installedSel = NSSelectorFromString(@"isInstalled");
    if (proxyCls && [proxyCls respondsToSelector:proxySel]) {
        id proxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxyCls, proxySel, bundleID);
        if (proxy && [proxy respondsToSelector:installedSel]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(proxy, installedSel) ? 1 : 0;
        }
    }
    return -1;
}

NSDictionary<NSString *, id> *CLKWallpaperSigningIdentityReport(void) {
    NSString *appID = nil;
    CFTypeRef rawAppID = CLKCopySelfEntitlement(CFSTR("application-identifier"));
    if (rawAppID) {
        id obj = CFBridgingRelease(rawAppID);
        if ([obj isKindOfClass:[NSString class]]) appID = obj;
    }

    NSString *signingID = nil;
    static CLKSecTaskCopySigningIDFn copySigningFn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        copySigningFn = (CLKSecTaskCopySigningIDFn)dlsym(RTLD_DEFAULT, "SecTaskCopySigningIdentifier");
    });
    if (copySigningFn) {
        CLKSecTaskRef task = CLKCreateSelfSecTask();
        if (task) {
            CFStringRef sid = copySigningFn(task, NULL);
            if (sid) signingID = CFBridgingRelease(sid);
            CFRelease(task);
        }
    }

    NSString *installedBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSString *seenBundleID = CLKSiriClientBundleID(appID, signingID) ?: @"";
    int lsState = (seenBundleID.length > 0 && [seenBundleID isEqualToString:installedBundleID])
        ? CLKLaunchServicesRecordState(seenBundleID)
        : -1;
    BOOL hasSiri = CLKBoolEntitlement(CFSTR("com.apple.developer.siri"));
    BOOL hasDev = CLKBoolEntitlement(CFSTR("get-task-allow"));

    NSString *problem = nil;
    if (seenBundleID.length == 0) {
        problem = @"当前签名缺少 application-identifier 与 signing identifier，VoiceShortcuts 服务会拒绝连接；请使用保留包名标识的签名工具重签。";
    } else if (installedBundleID.length > 0 && ![seenBundleID isEqualToString:installedBundleID]) {
        problem = [NSString stringWithFormat:
            @"签名中的 application-identifier（%@）与实际安装包名（%@）不一致，VoiceShortcuts 服务会断开连接；请在签名工具中开启包名与描述文件一致选项。",
            seenBundleID, installedBundleID];
    } else if (!appID.length && NSProcessInfo.processInfo.operatingSystemVersion.majorVersion <= 17) {
        problem = @"iOS 16 / 17 下 hotd0g 需要签名中包含 application-identifier 权限项。";
    } else if (lsState == 0) {
        problem = [NSString stringWithFormat:
            @"系统 LaunchServices 尚未登记当前应用（%@），请重启设备后再试。",
            seenBundleID];
    }

    NSMutableDictionary<NSString *, id> *report = [NSMutableDictionary dictionary];
    report[@"bundleID"] = installedBundleID;
    report[@"applicationIdentifier"] = appID ?: @"";
    report[@"signingIdentifier"] = signingID ?: @"";
    report[@"siriClientBundleID"] = seenBundleID;
    report[@"hasSiriEntitlement"] = @(hasSiri);
    report[@"hasGetTaskAllow"] = @(hasDev);
    report[@"lsRecordState"] = @(lsState);
    if (problem.length > 0) {
        report[@"identityProblem"] = problem;
    }
    return report;
}

// MARK: - worse_query 原语与 App Group 根目录解析

static NSString *_Nullable CLKGroupRootFromTokenCoveredPath(NSString *_Nullable coveredPath) {
    if (!coveredPath.length) return nil;
    NSString *norm = CLKCanonicalPrivateVarPath(coveredPath);
    if (![norm hasSuffix:@"/Library/Caches"]) return nil;
    NSString *root = [norm substringToIndex:(norm.length - @"/Library/Caches".length)];
    if (![root.stringByDeletingLastPathComponent isEqualToString:@"/private/var/mobile/Containers/Shared/AppGroup"]) {
        return nil;
    }
    NSString *leaf = root.lastPathComponent;
    if (!leaf.length || [leaf isEqualToString:@"."] || [leaf isEqualToString:@".."]) return nil;
    return root;
}

static NSString *_Nullable CLKUnwrapLiveContainerStandIn(NSString *_Nullable path) {
    if (!path.length) return nil;
    NSRange lc = [path rangeOfString:@"/LiveContainer/Data/AppGroup/"];
    if (lc.location == NSNotFound) return CLKCanonicalPrivateVarPath(path);
    NSString *real = [path substringToIndex:lc.location];
    NSString *parent = CLKCanonicalPrivateVarPath(real.stringByDeletingLastPathComponent);
    if (![parent isEqualToString:@"/private/var/mobile/Containers/Shared/AppGroup"]) {
        return CLKCanonicalPrivateVarPath(path);
    }
    return CLKCanonicalPrivateVarPath(real);
}

int64_t CLKWallpaperWorseQueryIssueToken(
    NSString *groupIdentifier,
    BOOL altFlags,
    BOOL consumeToken,
    NSString *_Nullable *_Nullable coveredPathOut,
    NSString *_Nullable *_Nullable errorOut
) {
    if (coveredPathOut) *coveredPathOut = nil;
    if (errorOut) *errorOut = nil;
    if (!groupIdentifier.length) {
        if (errorOut) *errorOut = @"App Group 标识为空";
        return -1;
    }

    const struct CLKContainerManagerSymbols *sym = CLKCMSymbols();
    CLKSandboxConsumeFn consumeFn = CLKSandboxConsume();
    if (!sym->handle || !sym->create || !sym->setClass || !sym->setGroupIdentifiers ||
        !sym->setFlags || !sym->setPart || !sym->singleResult || !sym->freeQuery ||
        !sym->copyToken || !sym->xpcStringCreate || (consumeToken && !consumeFn)) {
        if (errorOut) *errorOut = @"当前系统缺少 libsystem_containermanager 查询符号";
        return -2;
    }

    void *query = sym->create();
    if (!query) {
        if (errorOut) *errorOut = @"container_query_create 返回空";
        return -3;
    }

    char *token = NULL;
    void *xpcGroup = sym->xpcStringCreate(groupIdentifier.UTF8String);
    int64_t code = -5;
    @try {
        sym->setClass(query, 7); // MCMSharedDataContainer (App Group)
        sym->setGroupIdentifiers(query, xpcGroup);
        sym->setPart(query, 3);  // Library/Caches
        sym->setFlags(query, altFlags ? 0x0000000800000000ULL : 0x0000008000000000ULL);

        void *result = sym->singleResult(query);
        if (!result) {
            if (errorOut) *errorOut = @"containermanagerd 拒绝了查询请求";
            code = -5;
        } else {
            token = sym->copyToken(result);
            if (!token) {
                if (errorOut) *errorOut = @"containermanagerd 未签发沙盒扩展令牌";
                code = -6;
            } else {
                NSString *tokenStr = [NSString stringWithUTF8String:token] ?: @"";
                if (coveredPathOut) {
                    NSRange lastSemi = [tokenStr rangeOfString:@";" options:NSBackwardsSearch];
                    if (lastSemi.location != NSNotFound) {
                        *coveredPathOut = [tokenStr substringFromIndex:NSMaxRange(lastSemi)];
                    }
                }
                if (!consumeToken) {
                    code = 0;
                } else {
                    int64_t handle = consumeFn(token);
                    if (handle < 0) {
                        if (errorOut) *errorOut = @"sandbox_extension_consume 消费令牌失败";
                        code = -7;
                    } else {
                        code = handle;
                    }
                }
            }
        }
    } @catch (NSException *exception) {
        if (errorOut) *errorOut = exception.reason ?: @"worse_query 调用异常";
        code = -9;
    } @finally {
        if (token) free(token);
        if (xpcGroup && sym->xpcRelease) sym->xpcRelease(xpcGroup);
        sym->freeQuery(query);
    }
    return code;
}

static NSString *_Nullable CLKContainerManagerGroupPath(NSString *groupIdentifier) {
    const struct CLKContainerManagerSymbols *sym = CLKCMSymbols();
    if (!sym->create || !sym->setClass || !sym->setGroupIdentifiers ||
        !sym->iterateSync || !sym->freeQuery || !sym->getPath || !sym->xpcStringCreate) {
        return nil;
    }
    void *query = sym->create();
    if (!query) return nil;
    void *xpcGroup = sym->xpcStringCreate(groupIdentifier.UTF8String);
    __block NSString *found = nil;
    @try {
        sym->setClass(query, 7);
        sym->setGroupIdentifiers(query, xpcGroup);
        sym->iterateSync(query, ^bool(void *object) {
            const char *p = object ? sym->getPath(object) : NULL;
            if (p && p[0]) {
                found = [NSString stringWithUTF8String:p];
                return false;
            }
            return true;
        });
    } @catch (__unused NSException *ex) {
        found = nil;
    } @finally {
        if (xpcGroup && sym->xpcRelease) sym->xpcRelease(xpcGroup);
        sym->freeQuery(query);
    }
    return found.length ? CLKCanonicalPrivateVarPath(found) : nil;
}

NSString *_Nullable CLKWallpaperResolveAppGroupRoot(
    NSString *groupIdentifier,
    NSString *_Nullable *_Nullable diagnosticOut
) {
    if (diagnosticOut) *diagnosticOut = nil;
    if (!groupIdentifier.length) return nil;

    NSString *fmPath = [NSFileManager.defaultManager
        containerURLForSecurityApplicationGroupIdentifier:groupIdentifier].path;

    // 1. iOS 26+ 优先核对未消费令牌实际指向的 App Group 目录（兼容 LiveContainer 替身环境）。
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
        for (int alt = 0; alt < 2; alt++) {
            NSString *covered = nil;
            (void)CLKWallpaperWorseQueryIssueToken(groupIdentifier, alt == 1, NO, &covered, NULL);
            NSString *tokenRoot = CLKGroupRootFromTokenCoveredPath(covered);
            if (tokenRoot && CLKIsDirectoryNoFollow(tokenRoot)) {
                if (diagnosticOut) {
                    *diagnosticOut = [NSString stringWithFormat:@"token-verified group root: %@", tokenRoot];
                }
                return tokenRoot;
            }
        }
    }

    // 2. 通过 containermanagerd class-7 同步枚举查询真实路径。
    NSString *cmPath = CLKContainerManagerGroupPath(groupIdentifier);
    if (cmPath && CLKIsDirectoryNoFollow(cmPath)) {
        if (diagnosticOut) {
            *diagnosticOut = [NSString stringWithFormat:@"containermanagerd group root: %@", cmPath];
        }
        return cmPath;
    }

    // 3. 回退 NSFileManager 返回值（含 LiveContainer 替身还原）。
    NSString *unwrapped = CLKUnwrapLiveContainerStandIn(fmPath);
    if (unwrapped && CLKIsDirectoryNoFollow(unwrapped)) {
        if (diagnosticOut) {
            *diagnosticOut = [NSString stringWithFormat:@"NSFileManager group root: %@", unwrapped];
        }
        return unwrapped;
    }
    if (fmPath && CLKIsDirectoryNoFollow(fmPath)) {
        return CLKCanonicalPrivateVarPath(fmPath);
    }
    if (diagnosticOut) *diagnosticOut = @"未能打开或定位该 App Group 容器目录";
    return nil;
}

// MARK: - 沙盒扩展消费与释放

int64_t CLKWallpaperConsumeSandboxTokenData(NSData *scopeData) {
    if (!scopeData.length) return -1;
    CLKSandboxConsumeFn fn = CLKSandboxConsume();
    if (!fn) return -1;
    NSMutableData *nulTerminated = [scopeData mutableCopy];
    char nul = 0;
    [nulTerminated appendBytes:&nul length:1];
    return fn((const char *)nulTerminated.bytes);
}

int64_t CLKWallpaperConsumeSandboxTokenString(NSString *tokenString) {
    if (!tokenString.length) return -1;
    CLKSandboxConsumeFn fn = CLKSandboxConsume();
    if (!fn) return -1;
    return fn(tokenString.UTF8String);
}

void CLKWallpaperReleaseSandboxHandle(int64_t handle) {
    if (handle < 0) return;
    CLKSandboxReleaseFn fn = CLKSandboxRelease();
    if (fn) (void)fn(handle);
}

// MARK: - hotd0g（VoiceShortcuts XPC）连接与书签解析

@protocol CLKVoiceShortcutsXPC <NSObject>
- (void)getVoiceShortcutsWithCompletion:(void (^)(NSArray *_Nullable shortcuts, NSError *_Nullable error))completion;
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(id _Nullable wrapper, NSData *_Nullable bookmark, NSError *_Nullable error))completion;
@end

@protocol CLKXPCConnectionDynamic <NSObject>
- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)options;
- (void)setRemoteObjectInterface:(id)interface;
- (void)setInterruptionHandler:(void (^)(void))handler;
- (void)setInvalidationHandler:(void (^)(void))handler;
- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;
- (void)resume;
- (void)invalidate;
@end

@protocol CLKXPCInterfaceDynamic <NSObject>
+ (id)interfaceWithProtocol:(Protocol *)protocol;
- (NSSet *)classesForSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
- (void)setClasses:(NSSet *)classes forSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
@end

static NSRecursiveLock *CLKHotd0gLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSRecursiveLock alloc] init]; });
    return lock;
}

static id _Nullable gHotd0gConnection = nil;
static BOOL gHotd0gConnected = NO;
static BOOL gHotd0gServiceRefused = NO;
static NSString *_Nullable gHotd0gIdentityProblem = nil;
static CFAbsoluteTime gHotd0gLastFailureAt = 0;
static id _Nullable (^_Nullable gHotd0gTestConnectionFactory)(void) = nil;

void CLKWallpaperHotd0gSetConnectionFactoryForTesting(id _Nullable (^_Nullable factory)(void)) {
    NSRecursiveLock *lock = CLKHotd0gLock();
    [lock lock];
    gHotd0gTestConnectionFactory = [factory copy];
    [lock unlock];
    CLKWallpaperHotd0gResetConnection();
}

NSData *_Nullable CLKWallpaperCreateBookmark(
    NSURL *fileURL,
    BOOL securityScoped,
    NSString *_Nullable *_Nullable errorOut
) {
    if (errorOut) *errorOut = nil;
    if (!fileURL.isFileURL || !fileURL.path.length) {
        if (errorOut) *errorOut = @"无效的本地文件 URL";
        return nil;
    }
    BOOL accessed = securityScoped ? [fileURL startAccessingSecurityScopedResource] : NO;
    NSError *err = nil;
    NSData *bm = [[NSURL fileURLWithPath:fileURL.path]
                  bookmarkDataWithOptions:0
           includingResourceValuesForKeys:nil
                            relativeToURL:nil
                                    error:&err];
    if (accessed) [fileURL stopAccessingSecurityScopedResource];
    if (!bm.length) {
        if (errorOut) {
            *errorOut = err
                ? [NSString stringWithFormat:@"%@ (%ld)", err.domain, (long)err.code]
                : @"创建书签返回空数据";
        }
        return nil;
    }
    return bm;
}

void CLKWallpaperHotd0gResetConnection(void) {
    NSRecursiveLock *lock = CLKHotd0gLock();
    [lock lock];
    id oldConn = gHotd0gConnection;
    gHotd0gConnection = nil;
    gHotd0gConnected = NO;
    gHotd0gServiceRefused = NO;
    gHotd0gIdentityProblem = nil;
    gHotd0gLastFailureAt = 0;
    [lock unlock];
    if (oldConn && [oldConn respondsToSelector:@selector(invalidate)]) {
        [(id<CLKXPCConnectionDynamic>)oldConn invalidate];
    }
}

@interface CLKHotd0gReplyBox : NSObject
- (instancetype)init;
- (void)settleWithXPCError:(NSError *)error;
- (void)settleWithWrapper:(id _Nullable)wrapper error:(NSError *_Nullable)error;
- (void)waitWithTimeout:(NSTimeInterval)timeoutSeconds
               timedOut:(BOOL *)timedOutOut
                replied:(BOOL *)repliedOut
                  scope:(NSData *_Nullable *_Nullable)scopeOut
           resolvedPath:(NSString *_Nullable *_Nullable)resolvedPathOut
           promiseScope:(NSData *_Nullable *_Nullable)promiseScopeOut
          originalScope:(NSData *_Nullable *_Nullable)originalScopeOut
           resolveError:(NSError *_Nullable *_Nullable)resolveErrorOut
               xpcError:(NSError *_Nullable *_Nullable)xpcErrorOut
               kvcError:(NSString *_Nullable *_Nullable)kvcErrorOut;
@end

@implementation CLKHotd0gReplyBox {
    NSLock *_lock;
    dispatch_semaphore_t _semaphore;
    BOOL _settled;
    BOOL _abandoned;
    BOOL _replied;
    NSData *_scope;
    NSString *_resolvedPath;
    NSData *_promiseScope;
    NSData *_originalScope;
    NSError *_resolveError;
    NSError *_xpcError;
    NSString *_kvcError;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _semaphore = dispatch_semaphore_create(0);
    }
    return self;
}

- (void)settleWithXPCError:(NSError *)error {
    [_lock lock];
    if (_settled) {
        [_lock unlock];
        return;
    }
    _settled = YES;
    _xpcError = error;
    [_lock unlock];
    dispatch_semaphore_signal(_semaphore);
}

- (void)settleWithWrapper:(id _Nullable)wrapper error:(NSError *_Nullable)error {
    [_lock lock];
    if (_settled) {
        [_lock unlock];
        return;
    }
    _settled = YES;
    [_lock unlock];

    NSData *localScope = nil;
    NSString *localPath = nil;
    NSData *localPromise = nil;
    NSData *localOriginal = nil;
    NSString *localKVCErr = nil;

    if (wrapper) {
        @try {
            id s = [wrapper valueForKey:@"scope"];
            if ([s isKindOfClass:[NSData class]]) localScope = [s copy];
            id u = [wrapper valueForKey:@"url"];
            if ([u isKindOfClass:[NSURL class]]) localPath = [[(NSURL *)u path] copy];
        } @catch (NSException *ex) {
            localKVCErr = [ex.reason copy];
        }
        @try {
            id ps = [wrapper valueForKey:@"promiseScope"];
            if ([ps isKindOfClass:[NSData class]]) localPromise = [ps copy];
        } @catch (__unused NSException *ex) {}
        @try {
            id origWrap = [wrapper valueForKey:@"originalDocumentURLWrapper"];
            id os = [origWrap valueForKey:@"scope"];
            if ([os isKindOfClass:[NSData class]]) localOriginal = [os copy];
        } @catch (__unused NSException *ex) {}
    }

    [_lock lock];
    if (_abandoned) {
        [_lock unlock];
        return;
    }
    _replied = YES;
    _scope = localScope;
    _resolvedPath = localPath;
    _promiseScope = localPromise;
    _originalScope = localOriginal;
    _resolveError = error;
    _kvcError = localKVCErr;
    [_lock unlock];
    dispatch_semaphore_signal(_semaphore);
}

- (void)waitWithTimeout:(NSTimeInterval)timeoutSeconds
               timedOut:(BOOL *)timedOutOut
                replied:(BOOL *)repliedOut
                  scope:(NSData *_Nullable *_Nullable)scopeOut
           resolvedPath:(NSString *_Nullable *_Nullable)resolvedPathOut
           promiseScope:(NSData *_Nullable *_Nullable)promiseScopeOut
          originalScope:(NSData *_Nullable *_Nullable)originalScopeOut
           resolveError:(NSError *_Nullable *_Nullable)resolveErrorOut
               xpcError:(NSError *_Nullable *_Nullable)xpcErrorOut
               kvcError:(NSString *_Nullable *_Nullable)kvcErrorOut {
    NSTimeInterval waitSec = timeoutSeconds > 0 ? timeoutSeconds : 8.0;
    BOOL semTimedOut = dispatch_semaphore_wait(
        _semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSec * NSEC_PER_SEC))) != 0;

    [_lock lock];
    BOOL effectiveTimedOut = NO;
    if (semTimedOut && !_replied && !_xpcError) {
        _settled = YES;
        _abandoned = YES;
        effectiveTimedOut = YES;
    }
    if (timedOutOut) *timedOutOut = effectiveTimedOut;
    if (repliedOut) *repliedOut = _replied;
    if (scopeOut) *scopeOut = _scope;
    if (resolvedPathOut) *resolvedPathOut = _resolvedPath;
    if (promiseScopeOut) *promiseScopeOut = _promiseScope;
    if (originalScopeOut) *originalScopeOut = _originalScope;
    if (resolveErrorOut) *resolveErrorOut = _resolveError;
    if (xpcErrorOut) *xpcErrorOut = _xpcError;
    if (kvcErrorOut) *kvcErrorOut = _kvcError;
    [_lock unlock];
}

@end

static void CLKLoadVoiceShortcutsFrameworks(void) {
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const char *const paths[] = {
            "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
            "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
            "/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
            "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
            "/System/Library/Frameworks/FileProvider.framework/FileProvider",
        };
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
            (void)dlopen(paths[i], RTLD_NOW | RTLD_LOCAL);
        }
    });
#endif
}

static BOOL CLKHasInjectableHotd0gFactory(void) {
    NSRecursiveLock *lock = CLKHotd0gLock();
    [lock lock];
    BOOL hasFactory = (gHotd0gTestConnectionFactory != nil);
    [lock unlock];
    return hasFactory;
}

static BOOL CLKProbeVoiceShortcutsConnection(
    BOOL forceFallbackProtocol,
    NSData *selfBookmark,
    id _Nullable *_Nullable connOut,
    NSString *_Nullable *_Nullable errorOut,
    NSInteger *_Nullable codeOut
) {
    NSRecursiveLock *factoryLock = CLKHotd0gLock();
    [factoryLock lock];
    id _Nullable (^customFactory)(void) = gHotd0gTestConnectionFactory;
    [factoryLock unlock];

    Class ifaceCls = NSClassFromString(@"NSXPCInterface");
    id<CLKXPCConnectionDynamic> conn = nil;
    if (customFactory) {
        conn = (id<CLKXPCConnectionDynamic>)customFactory();
    } else {
        Class connCls = NSClassFromString(@"NSXPCConnection");
        if (!connCls || !ifaceCls) {
            if (errorOut) *errorOut = @"当前运行环境缺少 NSXPCConnection";
            return NO;
        }
        conn = [(id<CLKXPCConnectionDynamic>)[connCls alloc]
                initWithMachServiceName:@"com.apple.siri.VoiceShortcuts.xpc"
                                options:0];
    }
    if (!conn) {
        if (errorOut) *errorOut = @"无法建立 com.apple.siri.VoiceShortcuts.xpc 连接";
        return NO;
    }

    Protocol *realProto = forceFallbackProtocol
        ? nil
        : NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    id<CLKXPCInterfaceDynamic> iface = ifaceCls
        ? [(id<CLKXPCInterfaceDynamic>)ifaceCls interfaceWithProtocol:(realProto ?: @protocol(CLKVoiceShortcutsXPC))]
        : nil;
    if (!realProto) {
        Class wrapperCls = NSClassFromString(@"FPSandboxingURLWrapper");
        SEL resolveSel = @selector(resolveBookmarkData:completion:);
        if (wrapperCls) {
            NSSet *existing = [iface classesForSelector:resolveSel argumentIndex:0 ofReply:YES];
            NSMutableSet *allowed = existing ? [existing mutableCopy] : [NSMutableSet set];
            [allowed addObject:wrapperCls];
            [iface setClasses:allowed forSelector:resolveSel argumentIndex:0 ofReply:YES];
        }
    }

    [conn setRemoteObjectInterface:iface];
    const void *connIdentity = (__bridge const void *)conn;
    [conn setInterruptionHandler:^{}];
    [conn setInvalidationHandler:^{
        NSRecursiveLock *lock = CLKHotd0gLock();
        [lock lock];
        if ((__bridge const void *)gHotd0gConnection == connIdentity) {
            gHotd0gConnection = nil;
            gHotd0gConnected = NO;
        }
        [lock unlock];
    }];
    [conn resume];

    CLKHotd0gReplyBox *replyBox = [[CLKHotd0gReplyBox alloc] init];
    id<CLKVoiceShortcutsXPC> proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *error) {
        [replyBox settleWithXPCError:error];
    }];

    @try {
        [proxy resolveBookmarkData:selfBookmark
                        completion:^(id _Nullable wrapper, NSData *_Nullable __unused bm, NSError *_Nullable error) {
            [replyBox settleWithWrapper:wrapper error:error];
        }];
    } @catch (NSException *ex) {
        if (errorOut) *errorOut = ex.reason ?: @"VoiceShortcuts 探测调用异常";
        [conn invalidate];
        return NO;
    }

    BOOL timedOut = NO;
    BOOL replied = NO;
    NSError *resolveErr = nil;
    NSError *xpcErr = nil;
    [replyBox waitWithTimeout:3.0
                     timedOut:&timedOut
                      replied:&replied
                        scope:NULL
                 resolvedPath:NULL
                 promiseScope:NULL
                originalScope:NULL
                 resolveError:&resolveErr
                     xpcError:&xpcErr
                     kvcError:NULL];
    NSError *effectiveErr = xpcErr ?: resolveErr;
    if (timedOut || !replied || effectiveErr) {
        if (codeOut) *codeOut = effectiveErr ? effectiveErr.code : (timedOut ? -1001 : -1);
        if (errorOut) {
            *errorOut = timedOut
                ? @"VoiceShortcuts XPC 探测超时（3s）"
                : (effectiveErr
                    ? [NSString stringWithFormat:@"%@ (%ld)", effectiveErr.domain, (long)effectiveErr.code]
                    : @"VoiceShortcuts XPC 未返回响应");
        }
        [conn invalidate];
        return NO;
    }

    if (connOut) *connOut = conn;
    return YES;
}

BOOL CLKWallpaperHotd0gConnect(
    NSString *_Nullable *_Nullable errorOut,
    BOOL *_Nullable serviceRefusedOut,
    NSString *_Nullable *_Nullable identityProblemOut
) {
#if !(TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR)
    if (!CLKHasInjectableHotd0gFactory()) {
        if (serviceRefusedOut) *serviceRefusedOut = NO;
        if (identityProblemOut) *identityProblemOut = nil;
        if (errorOut) *errorOut = @"hotd0g XPC 通道仅在 iOS 真机上可用";
        return NO;
    }
#endif
    NSRecursiveLock *lock = CLKHotd0gLock();
    [lock lock];
    if (gHotd0gConnected && gHotd0gConnection) {
        [lock unlock];
        if (serviceRefusedOut) *serviceRefusedOut = NO;
        if (identityProblemOut) *identityProblemOut = nil;
        return YES;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gHotd0gLastFailureAt > 0 && (now - gHotd0gLastFailureAt) < 4.0) {
        BOOL refused = gHotd0gServiceRefused;
        NSString *idProb = gHotd0gIdentityProblem;
        [lock unlock];
        if (serviceRefusedOut) *serviceRefusedOut = refused;
        if (identityProblemOut) *identityProblemOut = idProb;
        if (errorOut) *errorOut = idProb ?: @"VoiceShortcuts XPC 近期连接失败，稍后重试";
        return NO;
    }
    [lock unlock];

    CLKLoadVoiceShortcutsFrameworks();
    NSString *tmpPath = NSTemporaryDirectory() ?: NSHomeDirectory();
    NSString *bmErr = nil;
    NSData *selfBM = CLKWallpaperCreateBookmark([NSURL fileURLWithPath:tmpPath], NO, &bmErr);
    if (!selfBM.length) {
        if (errorOut) *errorOut = bmErr ?: @"无法为应用临时目录创建自检书签";
        return NO;
    }

    id conn = nil;
    NSString *err = nil;
    NSInteger code = 0;
    BOOL ok = CLKProbeVoiceShortcutsConnection(NO, selfBM, &conn, &err, &code);
    if (!ok) {
        usleep(code == 4097 ? 150000 : 250000);
        ok = CLKProbeVoiceShortcutsConnection(NO, selfBM, &conn, &err, &code);
        if (!ok) {
            ok = CLKProbeVoiceShortcutsConnection(YES, selfBM, &conn, &err, &code);
        }
    }

    if (!ok) {
        NSDictionary<NSString *, id> *idReport = CLKWallpaperSigningIdentityReport();
        NSString *idProb = (code == 4097) ? idReport[@"identityProblem"] : nil;
        BOOL refused = ([err hasPrefix:@"NSPOSIXErrorDomain"] && code == EPERM) ||
                       ([err hasPrefix:@"NSCocoaErrorDomain"] && code == 4097);
        [lock lock];
        gHotd0gLastFailureAt = CFAbsoluteTimeGetCurrent();
        gHotd0gConnected = NO;
        gHotd0gServiceRefused = refused;
        gHotd0gIdentityProblem = idProb;
        [lock unlock];
        if (serviceRefusedOut) *serviceRefusedOut = refused;
        if (identityProblemOut) *identityProblemOut = idProb;
        if (errorOut) {
            *errorOut = idProb.length > 0
                ? [NSString stringWithFormat:@"%@（%@）", err ?: @"VoiceShortcuts 连接断开", idProb]
                : (err ?: @"VoiceShortcuts 连接失败");
        }
        return NO;
    }

    [lock lock];
    gHotd0gConnection = conn;
    gHotd0gConnected = YES;
    gHotd0gServiceRefused = NO;
    gHotd0gIdentityProblem = nil;
    gHotd0gLastFailureAt = 0;
    [lock unlock];
    if (serviceRefusedOut) *serviceRefusedOut = NO;
    if (identityProblemOut) *identityProblemOut = nil;
    return YES;
}

NSDictionary<NSString *, id> *CLKWallpaperHotd0gResolveBookmark(
    NSData *bookmarkData,
    NSTimeInterval timeoutSeconds
) {
#if !(TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR)
    if (!CLKHasInjectableHotd0gFactory()) {
        return @{ @"ok": @NO, @"error": @"hotd0g XPC 通道仅在 iOS 真机上可用" };
    }
#endif
    if (!bookmarkData.length) {
        return @{ @"ok": @NO, @"error": @"书签数据为空" };
    }
    NSString *connErr = nil;
    if (!CLKWallpaperHotd0gConnect(&connErr, NULL, NULL)) {
        return @{ @"ok": @NO, @"error": connErr ?: @"VoiceShortcuts 未连接" };
    }

    NSRecursiveLock *lock = CLKHotd0gLock();
    [lock lock];
    id<CLKXPCConnectionDynamic> conn = gHotd0gConnection;
    [lock unlock];
    if (!conn) {
        return @{ @"ok": @NO, @"error": @"VoiceShortcuts 连接不可用" };
    }

    CLKHotd0gReplyBox *replyBox = [[CLKHotd0gReplyBox alloc] init];
    id<CLKVoiceShortcutsXPC> proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *error) {
        [replyBox settleWithXPCError:error];
    }];

    @try {
        [proxy resolveBookmarkData:bookmarkData
                        completion:^(id _Nullable wrapper, NSData *_Nullable __unused replyBM, NSError *_Nullable error) {
            [replyBox settleWithWrapper:wrapper error:error];
        }];
    } @catch (NSException *ex) {
        return @{ @"ok": @NO, @"error": ex.reason ?: @"resolveBookmarkData 调用异常" };
    }

    NSTimeInterval waitSec = timeoutSeconds > 0 ? timeoutSeconds : 8.0;
    BOOL timedOut = NO;
    NSData *scope = nil;
    NSString *resolvedPath = nil;
    NSData *promiseScope = nil;
    NSData *originalScope = nil;
    NSError *resolveErr = nil;
    NSError *xpcErr = nil;
    NSString *kvcErr = nil;

    [replyBox waitWithTimeout:waitSec
                     timedOut:&timedOut
                      replied:NULL
                        scope:&scope
                 resolvedPath:&resolvedPath
                 promiseScope:&promiseScope
                originalScope:&originalScope
                 resolveError:&resolveErr
                     xpcError:&xpcErr
                     kvcError:&kvcErr];

    if (timedOut || xpcErr) {
        [lock lock];
        if (gHotd0gConnection == conn) {
            gHotd0gConnection = nil;
            gHotd0gConnected = NO;
            gHotd0gLastFailureAt = CFAbsoluteTimeGetCurrent();
            if ([xpcErr.domain isEqualToString:NSCocoaErrorDomain] && xpcErr.code == 4097) {
                gHotd0gServiceRefused = YES;
            }
        }
        [lock unlock];
        [conn invalidate];
        NSString *msg = timedOut
            ? [NSString stringWithFormat:@"resolveBookmarkData 超时（%.1fs）", waitSec]
            : [NSString stringWithFormat:@"%@ (%ld)", xpcErr.domain, (long)xpcErr.code];
        return @{ @"ok": @NO, @"error": msg };
    }

    NSMutableDictionary<NSString *, id> *out = [NSMutableDictionary dictionary];
    if (promiseScope.length) out[@"promiseScope"] = promiseScope;
    if (originalScope.length) out[@"originalScope"] = originalScope;
    if (resolvedPath.length) out[@"resolvedPath"] = resolvedPath;

    if (!scope.length) {
        NSString *reason = kvcErr.length > 0
            ? kvcErr
            : (resolveErr
                ? [NSString stringWithFormat:@"%@ (%ld)", resolveErr.domain, (long)resolveErr.code]
                : @"未返回有效沙盒扩展令牌");
        out[@"ok"] = @NO;
        out[@"error"] = reason;
        return out;
    }

    out[@"ok"] = @YES;
    out[@"scope"] = scope;
    return out;
}

// MARK: - 容器枚举、身份读取与有界快速 fsgetpath 扫描

NSArray<NSDictionary<NSString *, NSString *> *> *CLKWallpaperEnumerateContainerManager(
    NSString *_Nullable *_Nullable diagnosticOut
) {
    const struct CLKContainerManagerSymbols *sym = CLKCMSymbols();
    if (!sym->handle || !sym->create || !sym->setClass || !sym->getPath || !sym->freeQuery) {
        if (diagnosticOut) *diagnosticOut = @"containermanagerd 枚举符号不可用";
        return @[];
    }

    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *byPath =
        [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *conflicts = [NSMutableSet set];

    void (^recordEntry)(const char *_Nullable, const char *_Nullable) =
        ^(const char *_Nullable rawPath, const char *_Nullable rawID) {
        if (!rawPath || !rawPath[0]) return;
        NSString *p = [NSString stringWithUTF8String:rawPath];
        if (!p.length) return;
        NSString *clean = CLKStripPrivateVarPrefix(p);
        NSString *ident = (rawID && rawID[0]) ? [NSString stringWithUTF8String:rawID] : nil;
        @synchronized (byPath) {
            NSMutableDictionary<NSString *, NSString *> *entry = byPath[clean];
            if (!entry) {
                entry = [NSMutableDictionary dictionaryWithObject:clean forKey:@"path"];
                byPath[clean] = entry;
            }
            NSString *existing = entry[@"identifier"];
            if (existing.length && ident.length && ![existing isEqualToString:ident]) {
                [entry removeObjectForKey:@"identifier"];
                [conflicts addObject:clean];
            } else if (ident.length && ![conflicts containsObject:clean]) {
                entry[@"identifier"] = ident;
            }
        }
    };

    // 1. 先按目标标识符直查 com.apple.CarPlayWallpaper。
    if (sym->setIdentifiers && sym->singleResult && sym->xpcStringCreate) {
        const uint64_t directClasses[] = { 2, 4, 10, 1, 7, 12 };
        void *targetID = sym->xpcStringCreate("com.apple.CarPlayWallpaper");
        if (targetID) {
            for (size_t i = 0; i < sizeof(directClasses) / sizeof(directClasses[0]); i++) {
                void *q = sym->create();
                if (!q) continue;
                @try {
                    sym->setClass(q, directClasses[i]);
                    sym->setIdentifiers(q, targetID);
                    if (sym->setFlags) sym->setFlags(q, 0x0000008000000000ULL);
                    void *obj = sym->singleResult(q);
                    if (obj) {
                        const char *p = sym->getPath(obj);
                        recordEntry(p, "com.apple.CarPlayWallpaper");
                    }
                } @catch (__unused NSException *ex) {}
                sym->freeQuery(q);
            }
            if (sym->xpcRelease) sym->xpcRelease(targetID);
        }
    }

    // 2. 遍历 class 0...14 收集系统可见的全部容器路径与标识。
    if (sym->iterateSync) {
        for (uint64_t cls = 0; cls <= 14; cls++) {
            void *q = sym->create();
            if (!q) continue;
            @try {
                sym->setClass(q, cls);
                sym->iterateSync(q, ^bool(void *object) {
                    if (!object) return true;
                    const char *p = sym->getPath(object);
                    const char *ident = sym->getIdentifier ? sym->getIdentifier(object) : NULL;
                    recordEntry(p, ident);
                    return true;
                });
            } @catch (__unused NSException *ex) {}
            sym->freeQuery(q);
        }
    }

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *results = [NSMutableArray array];
    NSUInteger idCount = 0;
    for (NSString *path in [[byPath allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        NSMutableDictionary<NSString *, NSString *> *entry = byPath[path];
        if ([conflicts containsObject:path]) entry[@"identifierConflict"] = @"true";
        if ([entry[@"identifier"] length] > 0) idCount++;
        [results addObject:[entry copy]];
    }
    if (diagnosticOut) {
        *diagnosticOut = [NSString stringWithFormat:@"containermanagerd enumerated %lu paths (%lu with id)",
            (unsigned long)results.count, (unsigned long)idCount];
    }
    return results;
}

static NSString *_Nullable CLKIdentifierFromXattr(NSString *path, NSMutableArray<NSString *> *issues) {
    NSArray<NSString *> *keys = @[
        @"com.apple.containermanager.identifier",
        @"com.apple.containermanager.identity",
    ];
    for (NSString *key in keys) {
        ssize_t size = getxattr(path.fileSystemRepresentation, key.UTF8String, NULL, 0, 0, XATTR_NOFOLLOW);
        if (size <= 0 || size > 65536) {
            [issues addObject:[NSString stringWithFormat:@"%@ errno=%d", key, size < 0 ? errno : 0]];
            continue;
        }
        NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)size];
        ssize_t got = getxattr(path.fileSystemRepresentation, key.UTF8String,
                               buf.mutableBytes, buf.length, 0, XATTR_NOFOLLOW);
        if (got <= 0) continue;
        buf.length = (NSUInteger)got;
        // 去除可能的末尾 NUL
        const uint8_t *raw = buf.bytes;
        NSUInteger cleanLen = buf.length;
        while (cleanLen > 0 && raw[cleanLen - 1] == 0) cleanLen--;
        NSString *text = [[NSString alloc] initWithBytes:raw length:cleanLen encoding:NSUTF8StringEncoding];
        if (!text.length) continue;

        if ([key isEqualToString:@"com.apple.containermanager.identity"] || [text containsString:@"\n"]) {
            NSString *matched = nil;
            BOOL multiple = NO;
            for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
                NSString *trimmed = [line stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (![trimmed hasPrefix:@"identifier:"]) continue;
                NSString *candidate = [[trimmed substringFromIndex:11]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (!candidate.length) continue;
                if (matched && ![matched isEqualToString:candidate]) {
                    multiple = YES;
                    break;
                }
                matched = candidate;
            }
            if (matched.length && !multiple) return matched;
        } else {
            NSString *trimmed = [text stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length && ![trimmed containsString:@":"]) return trimmed;
        }
    }
    return nil;
}

static NSString *_Nullable CLKIdentifierFromMetadataPlist(NSString *path, NSMutableArray<NSString *> *issues) {
    NSString *plistPath = [path stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    int fd = open(plistPath.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        [issues addObject:[NSString stringWithFormat:@"metadata open errno=%d", errno]];
        return nil;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 256 * 1024) {
        close(fd);
        [issues addObject:@"metadata stat invalid"];
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    size_t offset = 0;
    while (offset < data.length) {
        ssize_t n = read(fd, (uint8_t *)data.mutableBytes + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            close(fd);
            return nil;
        }
        offset += (size_t)n;
    }
    close(fd);
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    if (![plist isKindOfClass:[NSDictionary class]]) return nil;
    id ident = ((NSDictionary *)plist)[@"MCMMetadataIdentifier"];
    return ([ident isKindOfClass:[NSString class]] && [(NSString *)ident length] > 0) ? ident : nil;
}

NSString *_Nullable CLKWallpaperReadContainerIdentifier(
    NSString *containerPath,
    NSString *_Nullable *_Nullable diagnosticOut
) {
    if (diagnosticOut) *diagnosticOut = nil;
    if (!containerPath.length) return nil;
    NSString *norm = CLKCanonicalPrivateVarPath(containerPath);
    NSMutableArray<NSString *> *issues = [NSMutableArray array];
    NSString *ident = CLKIdentifierFromXattr(norm, issues);
    if (!ident.length) {
        ident = CLKIdentifierFromMetadataPlist(norm, issues);
    }
    if (!ident.length && diagnosticOut) {
        *diagnosticOut = [issues componentsJoinedByString:@"; "];
    }
    return ident;
}

NSDictionary<NSString *, id> *CLKWallpaperFastVolumeScan(NSTimeInterval budgetSeconds) {
    static CLKFsGetPathFn fsgetpathFn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fsgetpathFn = (CLKFsGetPathFn)dlsym(RTLD_DEFAULT, "fsgetpath");
    });
    if (!fsgetpathFn) {
        return @{
            @"directContainerPaths": @[],
            @"launchServicesStorePaths": @[],
            @"candidateContainerPaths": @[],
            @"diagnostic": @"fsgetpath 符号不可用",
        };
    }

    NSString *probePath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int fd = open(probePath.fileSystemRepresentation, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) {
        return @{
            @"directContainerPaths": @[],
            @"launchServicesStorePaths": @[],
            @"candidateContainerPaths": @[],
            @"diagnostic": [NSString stringWithFormat:@"probe open failed errno=%d", errno],
        };
    }
    struct stat st;
    struct statfs sfs;
    BOOL statOK = (fstat(fd, &st) == 0 && fstatfs(fd, &sfs) == 0);
    close(fd);
    unlink(probePath.fileSystemRepresentation);
    if (!statOK || st.st_ino == 0 || st.st_ino > UINT64_MAX - 65536) {
        return @{
            @"directContainerPaths": @[],
            @"launchServicesStorePaths": @[],
            @"candidateContainerPaths": @[],
            @"diagnostic": @"probe fstat/fstatfs failed",
        };
    }

    const uint64_t maxInode = (uint64_t)st.st_ino + 65536;
    const uint64_t chunkSize = 32768;
    const uint64_t totalChunks = (maxInode + chunkSize - 1) / chunkSize;
    const NSTimeInterval budget = budgetSeconds > 0 ? budgetSeconds : 12.0;
    const CFAbsoluteTime startedAt = CFAbsoluteTimeGetCurrent();

    NSLock *resultLock = [[NSLock alloc] init];
    NSMutableOrderedSet<NSString *> *directContainers = [NSMutableOrderedSet orderedSet];
    NSMutableOrderedSet<NSString *> *lsStores = [NSMutableOrderedSet orderedSet];
    NSMutableOrderedSet<NSString *> *candidates = [NSMutableOrderedSet orderedSet];
    __block _Atomic uint64_t nextChunk = 0;
    __block _Atomic BOOL shouldStop = NO;
    __block _Atomic uint64_t resolvedCount = 0;

    static const char *const kWallpaperMarker =
        "/Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images";
    const size_t kWallpaperMarkerLen = strlen(kWallpaperMarker);
    static const char *const kRoots[] = {
        "/var/mobile/Containers/Data/Application/",
        "/var/mobile/Containers/Data/PluginKitPlugin/",
        "/var/mobile/Containers/Data/InternalDaemon/",
    };

    NSUInteger activeCores = NSProcessInfo.processInfo.activeProcessorCount;
    size_t workers = (size_t)MAX((NSUInteger)1, MIN((NSUInteger)4, activeCores / 2));
    fsid_t volumeID = sfs.f_fsid;

    dispatch_apply(workers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t __unused workerIdx) {
        fsid_t localVolume = volumeID;
        char buf[PATH_MAX];
        for (;;) {
            if (atomic_load_explicit(&shouldStop, memory_order_relaxed)) return;
            uint64_t chunkIndex = atomic_fetch_add_explicit(&nextChunk, 1, memory_order_relaxed);
            if (chunkIndex >= totalChunks) return;
            if ((CFAbsoluteTimeGetCurrent() - startedAt) >= budget) {
                atomic_store_explicit(&shouldStop, YES, memory_order_relaxed);
                return;
            }

            uint64_t high = maxInode - chunkIndex * chunkSize;
            uint64_t low = (high > chunkSize) ? (high - chunkSize + 1) : 1;
            for (uint64_t ino = high; ino >= low; ino--) {
                if ((ino & 255) == 0) {
                    if (atomic_load_explicit(&shouldStop, memory_order_relaxed)) return;
                    if ((CFAbsoluteTimeGetCurrent() - startedAt) >= budget) {
                        atomic_store_explicit(&shouldStop, YES, memory_order_relaxed);
                        return;
                    }
                }
                ssize_t len = fsgetpathFn(buf, sizeof(buf), &localVolume, ino);
                if (len <= 0) {
                    if (ino == 1) break;
                    continue;
                }
                buf[sizeof(buf) - 1] = 0;
                atomic_fetch_add_explicit(&resolvedCount, 1, memory_order_relaxed);

                const char *rel = (strncmp(buf, "/private/var/", 13) == 0) ? (buf + 8) : buf;

                // 1. 直接命中壁纸缓存目录或文件：立即提取所属容器路径并提前结束扫描！
                const char *markerPos = strstr(rel, kWallpaperMarker);
                if (markerPos != NULL) {
                    char after = markerPos[kWallpaperMarkerLen];
                    if (after == '\0' || after == '/') {
                        size_t containerLen = (size_t)(markerPos - rel);
                        NSString *container = [[NSString alloc] initWithBytes:rel
                                                                       length:containerLen
                                                                     encoding:NSUTF8StringEncoding];
                        if (container.length) {
                            [resultLock lock];
                            [directContainers addObject:container];
                            [resultLock unlock];
                            atomic_store_explicit(&shouldStop, YES, memory_order_relaxed);
                            return;
                        }
                    }
                }

                // 2. 命中 LaunchServices CSStore2 数据库：记录以供毫秒级查表定位容器。
                const char *slash = strrchr(buf, '/');
                const char *baseName = slash ? (slash + 1) : buf;
                size_t baseLen = strlen(baseName);
                if (baseLen > 33 &&
                    strncmp(baseName, "com.apple.LaunchServices-", 25) == 0 &&
                    strcmp(baseName + baseLen - 8, ".csstore") == 0) {
                    NSString *storePath = [NSString stringWithUTF8String:buf];
                    if (storePath.length) {
                        [resultLock lock];
                        [lsStores addObject:storePath];
                        [resultLock unlock];
                    }
                }

                // 3. 记录直接容器 UUID 根目录作为兜底候选。
                for (size_t r = 0; r < 3; r++) {
                    size_t rootLen = strlen(kRoots[r]);
                    if (strncmp(rel, kRoots[r], rootLen) == 0) {
                        const char *tail = rel + rootLen;
                        if (strlen(tail) == 36 && strchr(tail, '/') == NULL) {
                            NSString *cand = [NSString stringWithUTF8String:rel];
                            if (cand.length) {
                                [resultLock lock];
                                if (candidates.count < 4096) {
                                    [candidates addObject:cand];
                                }
                                [resultLock unlock];
                            }
                        }
                        break;
                    }
                }

                if (ino == 1) break;
            }
        }
    });

    double elapsed = CFAbsoluteTimeGetCurrent() - startedAt;
    NSString *diag = [NSString stringWithFormat:
        @"fsgetpath scan: direct=%lu lsStores=%lu candidates=%lu resolved=%llu maxInode=%llu elapsed=%.2fs",
        (unsigned long)directContainers.count,
        (unsigned long)lsStores.count,
        (unsigned long)candidates.count,
        (unsigned long long)atomic_load(&resolvedCount),
        (unsigned long long)maxInode,
        elapsed];

    return @{
        @"directContainerPaths": directContainers.array ?: @[],
        @"launchServicesStorePaths": lsStores.array ?: @[],
        @"candidateContainerPaths": candidates.array ?: @[],
        @"diagnostic": diag,
    };
}

// MARK: - UIImage 原生 .cpbitmap 读写器（仅 iOS 存在对应私有分类）

#if TARGET_OS_IPHONE

typedef id _Nullable (*CLKReadCPBitmapFn)(id, SEL, NSString *, int);
typedef BOOL (*CLKWriteCPBitmapFn)(id, SEL, NSString *, int);

static BOOL CLKCPBitmapMethodMatchesABI(Method _Nullable method, BOOL isReader) {
    if (!method || method_getNumberOfArguments(method) != 4) return NO;
    char *ret = method_copyReturnType(method);
    char *argPath = method_copyArgumentType(method, 2);
    char *argFlags = method_copyArgumentType(method, 3);
    BOOL ok = ret && argPath && argFlags && argPath[0] == '@' && strcmp(argFlags, "i") == 0;
    if (ok) {
        ok = isReader ? (ret[0] == '@') : (strcmp(ret, "B") == 0 || strcmp(ret, "c") == 0);
    }
    free(ret);
    free(argPath);
    free(argFlags);
    return ok;
}

BOOL CLKWallpaperNativeCPBitmapWriterAvailable(void) {
    Method m = class_getInstanceMethod([UIImage class], NSSelectorFromString(@"writeToCPBitmapFile:flags:"));
    return CLKCPBitmapMethodMatchesABI(m, NO);
}

BOOL CLKWallpaperWriteNativeCPBitmap(
    CGImageRef image,
    NSURL *destinationURL,
    NSString *_Nullable *_Nullable errorOut
) {
    if (errorOut) *errorOut = nil;
    if (!image || !destinationURL.isFileURL || !destinationURL.path.length) {
        if (errorOut) *errorOut = @"无效的目标图像或文件路径";
        return NO;
    }
    SEL sel = NSSelectorFromString(@"writeToCPBitmapFile:flags:");
    Method m = class_getInstanceMethod([UIImage class], sel);
    if (!CLKCPBitmapMethodMatchesABI(m, NO)) {
        if (errorOut) *errorOut = @"当前系统 UIImage 不支持 writeToCPBitmapFile:flags:";
        return NO;
    }
    @try {
        UIImage *uiImg = [UIImage imageWithCGImage:image];
        CLKWriteCPBitmapFn fn = (CLKWriteCPBitmapFn)method_getImplementation(m);
        BOOL ok = uiImg != nil && fn(uiImg, sel, destinationURL.path, 1);
        if (!ok && errorOut) *errorOut = @"writeToCPBitmapFile:flags: 返回失败";
        return ok;
    } @catch (NSException *ex) {
        if (errorOut) *errorOut = ex.reason ?: @"writeToCPBitmapFile:flags: 抛出异常";
        return NO;
    }
}

CGImageRef _Nullable CLKWallpaperCopyNativeCPBitmapImage(
    NSURL *sourceURL,
    NSString *_Nullable *_Nullable errorOut
) {
    if (errorOut) *errorOut = nil;
    if (!sourceURL.isFileURL || !sourceURL.path.length) {
        if (errorOut) *errorOut = @"无效的 CPBitmap 文件路径";
        return NULL;
    }
    SEL sel = NSSelectorFromString(@"imageWithContentsOfCPBitmapFile:flags:");
    Method m = class_getClassMethod([UIImage class], sel);
    if (!CLKCPBitmapMethodMatchesABI(m, YES)) {
        if (errorOut) *errorOut = @"当前系统 UIImage 不支持 imageWithContentsOfCPBitmapFile:flags:";
        return NULL;
    }
    @try {
        CLKReadCPBitmapFn fn = (CLKReadCPBitmapFn)method_getImplementation(m);
        id decoded = fn([UIImage class], sel, sourceURL.path, 0);
        if (![decoded isKindOfClass:[UIImage class]]) {
            if (errorOut) *errorOut = @"系统 CPBitmap 读取器返回非图像对象";
            return NULL;
        }
        CGImageRef cg = [(UIImage *)decoded CGImage];
        if (!cg) {
            if (errorOut) *errorOut = @"解码后的 UIImage 不包含 CGImage";
            return NULL;
        }
        return CGImageRetain(cg);
    } @catch (NSException *ex) {
        if (errorOut) *errorOut = ex.reason ?: @"imageWithContentsOfCPBitmapFile:flags: 抛出异常";
        return NULL;
    }
}

#else // macOS

BOOL CLKWallpaperNativeCPBitmapWriterAvailable(void) {
    return NO;
}

BOOL CLKWallpaperWriteNativeCPBitmap(
    CGImageRef __unused image,
    NSURL *__unused destinationURL,
    NSString *_Nullable *_Nullable errorOut
) {
    if (errorOut) *errorOut = @"macOS 环境无 UIKit CPBitmap 写入器";
    return NO;
}

CGImageRef _Nullable CLKWallpaperCopyNativeCPBitmapImage(
    NSURL *__unused sourceURL,
    NSString *_Nullable *_Nullable errorOut
) {
    if (errorOut) *errorOut = @"macOS 环境无 UIKit CPBitmap 读取器";
    return NULL;
}

#endif

#else // Linux 占位编译单元

int CLKWallpaperSandboxBridgePlaceholderSymbol = 0;

#endif
