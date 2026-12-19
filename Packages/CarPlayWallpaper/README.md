# 修改壁纸 · CarPlayWallpaper

独立的 Swift 6 子包（`dependencies: []`，支持 iOS 16+ / macOS 13+，核心引擎与编码器可在 Linux 直接运行 `swift test`），挂载于宿主「设置 → 修改壁纸」，用于安全备份、替换与恢复本机 `com.apple.CarPlayWallpaper` 容器下的 `.cpbitmap` 壁纸缓存。

## 通道策略（`worse_query` + `hotd0g`）

子包内置两条纯用户态跨容器访问实现，无需越狱与内核漏洞：

| 通道 | 适用系统范围 | 前置要求 | 说明 |
|---|---|---|---|
| `worse_query` | iOS 26.0–26.7.3、iOS 27.0–27.3 beta 1（`24C5036e` / `24C5037i`） | 签名含任意 `App Group`（SideStore / AltStore / Impactor 自动添加） | 通过崩溃安全的 `<AppGroup>/Library/Caches` 原子标记交换获取目标容器扩展 |
| `hotd0g` | iOS 16.0–18.x、iOS 26.x（回退或手动优先）、iOS 27.0–27.3 beta 2+（含 `24C5049d` / `24C69` 及后续版本） | 无需特殊 Entitlement；iOS 18 / 27 需一份 FileProvider 载体书签（iOS 16 / 17 免载体直连） | 通过 `VoiceShortcuts` XPC 书签解析（依次尝试 `PhotosFileProvider` 相对遍历、`LocalStorage fid=` 与普通书签） |

- **自动降级与切换**：默认「自动选择」在支持 `worse_query` 且带 `App Group` 时优先走 `worse_query`，失败自动回退 `hotd0g`；在 iOS 16–18、无 `App Group` 签名或 Apple 已修补 `worse_query` 的 iOS 27.3 beta 2+ 上自动跳过 `worse_query` 直走 `hotd0g`。
- **`hotd0g` 载体自动发现与一键手选**：优先自动从 iCloud Drive（`Mobile Documents`）或共享 FileProvider 存储获取载体（不向宿主 `Info.plist` 添加全局文件共享声明）；若设备未开启 iCloud 且自动发现未命中，可在主界面或「通道与排障」一键选择「我的 iPhone」下任意文件夹完成配置（只保存系统书签，不读取或修改文件夹内容）。

## 模块结构与安全边界

- `WallpaperSandboxBridge`：Apple 平台动态符号绑定层（`SecTask` 权限读取、`libsystem_containermanager`、`VoiceShortcuts` XPC、`fsgetpath` 反向快速扫描、`UIImage` 原生 CPBitmap 读写器 ABI 校验）；Linux 下为空 C 单元。
- `CarPlayWallpaperCore`：
  - 静态白名单（仅允许 `com.apple.CarPlayWallpaper` 容器下的 `Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images/CARWallpaper<Letters>-(Dark|Light)(-<digits>)?.cpbitmap`）；
  - `Hotd0gBookmarkCodec`（NSURL 书签 `0x2070` 重编码与 `0xF080`/`0xF081` 扩展剥离）、`LaunchServicesStoreParser`（CSStore2 `bdsl` 容器映射解析）、`WorseQueryCacheSwap`（幂等崩溃恢复交换器）、`CarPlayContainerLocator`（多级容器身份与 `(dev, ino)` 绑定核验）；
  - `WallpaperTransactionEngine`：投屏忙碌互斥、首次原图 SHA-256 备份、写前事务快照、`O_NOFOLLOW` 替换写入、逐字节 SHA-256 读回校验、`UF_IMMUTABLE` 防回收加锁与失败自动整套回滚。
- `WallpaperEditing` & `CarPlayWallpaperUI`：6 槽亮/暗实时缩略图工作台、单指拖拽与双指缩放构图、夜间暗度压暗、单张/成对/全槽批量编码暂存、5 步事务报告、通道排障页及离线图片制作导出面板。

## 预览与离线制图

- 「车载壁纸」页右上角点「…」→「用示例照片练习」可直接开始三步练习。「？」仍可查看教程和常见问题，并从图标遮挡或夜间亮度问题直达相应步骤。练习只读取包内图片，不访问相册、不保存草稿。
- 预览默认跟随最近车机**上次投屏的画面尺寸**。页面打开时换车或投屏尺寸变化，自动模式也会更新；手选比例、未完成的输入和练习构图保持不变。没有有效记录时，依次使用原壁纸比例、16:9。
- 首页只显示车机预览与「管理壁纸」「制作与导出」两个入口。只有一组时不重复展示缩略图；多组时点缩略图只切换预览。独立制图打开本机草稿或示例照片，练习使用独立的临时状态，完成或退出不会修改主页选择。
- 管理页按实际外观显示筛选器，不显示不匹配的空分组。批量操作和有备份时的恢复入口收在管理页「…」，只有存在待应用修改时才显示底部操作栏。
- 管理页状态卡直接写出下一步，系统版本、耗时与通道收在「详细信息」里；尚无壁纸缓存、载体未配置、系统不支持或探测失败时，卡上给出「怎么做？」。管理页「…」→「帮助 / 常见问题」说明怎么换、为什么没生效、怎么还原。
- 写入成功后需重启手机才会显示新壁纸：系统把壁纸缓存在内存里，接真车或浏览器接收端都一样，断开重连车机不会重新读取。
- 选好照片或示例后才显示构图控件。只有同一组确实有两种外观时才显示日夜切换；两张图各用自己的原始尺寸，亮度只影响夜间。比例按实际像素约成最简整数比，不四舍五入为相近的预设。
- 车机预览显示导出画面按车机比例居中裁剪后的区域。移动受实际导出边界限制，没有余量时先放大。切换预览比例不更改 JPEG 尺寸；导出前可按文件尺寸核对日夜两张构图。图标只显示在预览中。夜间亮度向左调暗，不改变日间图片。
- 练习中的裁剪、日夜对照和比例面板使用同一套取景边界。有原壁纸时按其尺寸模拟输出，否则使用示例图片的 16:9 画幅。

仅运行编辑和展示层测试：

```sh
swift test --package-path Packages/CarPlayWallpaper --filter 'WallpaperEditingTests.(EditingTests|PreviewTests|PracticeTests|StudioPresentationTests|RenderingTests)'
```

Linux 运行纯 Swift 逻辑。`RenderingTests` 需要有 SwiftUI 和 ImageIO 的 Apple 平台；iOS 端另需检查大字号下的帮助、横竖屏、双指缩放、关闭后保留构图和导出预览。

## 独立验证

```sh
swift test --package-path Packages/CarPlayWallpaper --disable-automatic-resolution
```

整块裁剪验证：

```sh
Tools/ci/check-removable.py CarPlay壁纸 0-2
```
