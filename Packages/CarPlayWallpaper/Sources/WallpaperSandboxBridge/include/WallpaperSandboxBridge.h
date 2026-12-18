#pragma once

// 仅在 Apple 平台暴露 Objective-C 跨容器与 CPBitmap 桥接声明；
// Linux 下保持空 C 头以便 `Packages/CarPlayWallpaper` 全包可直接 `swift test`。
#if __APPLE__

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 读取当前进程签名携带的 `com.apple.security.application-groups` 列表（无签名权限时返回空数组）。
NSArray<NSString *> *CLKWallpaperEntitledAppGroups(void);

/// 检查当前进程签名身份与 `siriactionsd`（VoiceShortcuts）准入匹配情况。
/// 返回字典包含：`bundleID`、`applicationIdentifier`、`signingIdentifier`、`siriClientBundleID`、
/// `hasSiriEntitlement`、`hasGetTaskAllow`、`lsRecordState`、`identityProblem`（有异常时为非空说明）。
NSDictionary<NSString *, id> *CLKWallpaperSigningIdentityReport(void);

/// 解析指定 App Group 在设备上真正受 `containermanagerd` 认可的根目录路径（含 LiveContainer 替身目录纠偏）。
NSString *_Nullable CLKWallpaperResolveAppGroupRoot(
    NSString *groupIdentifier,
    NSString *_Nullable *_Nullable diagnosticOut);

/// 执行一次 `worse_query` 的 `containermanagerd` class-7 / part-3 令牌请求。
/// - 当 `consumeToken == YES` 时直接调用 `sandbox_extension_consume` 并返回句柄（`>= 0` 成功，负数失败）；
/// - 当 `consumeToken == NO` 时仅探测令牌覆盖路径（写入 `coveredPathOut`）并返回 `0`（成功）或负数错误码。
int64_t CLKWallpaperWorseQueryIssueToken(
    NSString *groupIdentifier,
    BOOL altFlags,
    BOOL consumeToken,
    NSString *_Nullable *_Nullable coveredPathOut,
    NSString *_Nullable *_Nullable errorOut);

/// 连接并验证 `com.apple.siri.VoiceShortcuts.xpc`（`hotd0g` 通道）。
BOOL CLKWallpaperHotd0gConnect(
    NSString *_Nullable *_Nullable errorOut,
    BOOL *_Nullable serviceRefusedOut,
    NSString *_Nullable *_Nullable identityProblemOut);

/// 重置 `hotd0g` 的 XPC 连接与失败状态缓存。
void CLKWallpaperHotd0gResetConnection(void);

/// 仅供单元测试注入模拟 XPC 连接工厂（传 `nil` 恢复真实系统行为）。
void CLKWallpaperHotd0gSetConnectionFactoryForTesting(id _Nullable (^_Nullable factory)(void));

/// 为本地文件或目录 URL 生成 `NSURL` 书签数据（`securityScoped` 为真时自动包裹安全作用域访问）。
NSData *_Nullable CLKWallpaperCreateBookmark(
    NSURL *fileURL,
    BOOL securityScoped,
    NSString *_Nullable *_Nullable errorOut);

/// 通过 `VoiceShortcuts` XPC 解析书签并返回作用域令牌字典：
/// `{ "ok": @(BOOL), "scope": NSData, "resolvedPath": NSString, "promiseScope": NSData, "originalScope": NSData, "error": NSString }`。
NSDictionary<NSString *, id> *CLKWallpaperHotd0gResolveBookmark(
    NSData *bookmarkData,
    NSTimeInterval timeoutSeconds);

/// 消费二进制作用域数据（自动补齐末尾 NUL 字节）并返回扩展句柄（`< 0` 表示失败）。
int64_t CLKWallpaperConsumeSandboxTokenData(NSData *scopeData);

/// 消费 C 字符串形式的沙盒扩展令牌并返回句柄（`< 0` 表示失败）。
int64_t CLKWallpaperConsumeSandboxTokenString(NSString *tokenString);

/// 释放已消费的沙盒扩展句柄。
void CLKWallpaperReleaseSandboxHandle(int64_t handle);

/// 通过 `libsystem_containermanager.dylib` 枚举已知容器路径与标识符映射（每项含 `path` 与可选 `identifier`、`identifierConflict`）。
NSArray<NSDictionary<NSString *, NSString *> *> *CLKWallpaperEnumerateContainerManager(
    NSString *_Nullable *_Nullable diagnosticOut);

/// 在不跟随符号链接的前提下读取容器目录的身份标识（依次尝试 `com.apple.containermanager.identifier`、
/// `com.apple.containermanager.identity` 与 `.com.apple.mobile_container_manager.metadata.plist`）。
NSString *_Nullable CLKWallpaperReadContainerIdentifier(
    NSString *containerPath,
    NSString *_Nullable *_Nullable diagnosticOut);

/// 使用 `fsgetpath` 从高 inode 往回做有界快速扫描：
/// - 命中 `com.apple.CarPlayApp.wallpaper-images` 时立即短路返回；
/// - 同时收集 `com.apple.LaunchServices-*.csstore` 与候选容器根目录。
/// 返回键：`directContainerPaths`、`launchServicesStorePaths`、`candidateContainerPaths`、`diagnostic`。
NSDictionary<NSString *, id> *CLKWallpaperFastVolumeScan(NSTimeInterval budgetSeconds);

/// 当前运行环境是否提供 `UIImage` 原生 `.cpbitmap` 写入器（`writeToCPBitmapFile:flags:`，经运行期 ABI 签名核验）。
BOOL CLKWallpaperNativeCPBitmapWriterAvailable(void);

/// 调用系统原生 `UIImage` `.cpbitmap` 写入器将 `CGImage` 编码写入临时文件。
BOOL CLKWallpaperWriteNativeCPBitmap(
    CGImageRef image,
    NSURL *destinationURL,
    NSString *_Nullable *_Nullable errorOut);

/// 调用系统原生 `UIImage` `.cpbitmap` 读取器（`imageWithContentsOfCPBitmapFile:flags:`）解码图片。
CGImageRef _Nullable CLKWallpaperCopyNativeCPBitmapImage(
    NSURL *sourceURL,
    NSString *_Nullable *_Nullable errorOut) CF_RETURNS_RETAINED;

NS_ASSUME_NONNULL_END

#else

typedef int CLKWallpaperSandboxBridgePlaceholder;

#endif
