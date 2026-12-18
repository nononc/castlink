// swift-tools-version: 6.0
import PackageDescription

// CarPlayWallpaper — 独立无主包依赖子包（dependencies: []）。
// 不依赖 CastLink 主包任何 target，也不引入外部 SPM 包；可在当前目录独立执行 `swift test`。
let package = Package(
    name: "CarPlayWallpaper",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "CarPlayWallpaperCore", targets: ["CarPlayWallpaperCore"]),
        .library(name: "CarPlayWallpaperUI", targets: ["CarPlayWallpaperUI"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "WallpaperSandboxBridge"
        ),
        .target(
            name: "CarPlayWallpaperCore",
            dependencies: ["WallpaperSandboxBridge"]
        ),
        .target(
            name: "WallpaperEditing"
        ),
        .target(
            name: "CarPlayWallpaperUI",
            dependencies: [
                "CarPlayWallpaperCore",
                "WallpaperSandboxBridge",
                "WallpaperEditing",
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "CarPlayWallpaperCoreTests",
            dependencies: ["CarPlayWallpaperCore"]
        ),
        .testTarget(
            name: "WallpaperEditingTests",
            dependencies: ["WallpaperEditing", "CarPlayWallpaperUI", "CarPlayWallpaperCore"]
        ),
    ]
)
