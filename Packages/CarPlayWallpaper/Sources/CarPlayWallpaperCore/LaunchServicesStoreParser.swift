// 本文件中的 LaunchServices CSStore2（`bdsl`）记录布局表与有界字符串解析改写自：
// - kolbicz/WQFiles（https://github.com/kolbicz/WQFiles，提交 6ffccb4，GPL-3.0-or-later）的 `WQLaunchServices.m`。
// 完整开源声明见仓库根目录 `THIRD_PARTY_NOTICES.md`。

import Foundation

/// 有界解析 iOS `LaunchServices` 数据库（`com.apple.LaunchServices-*.csstore`，魔数 `bdsl`），
/// 提取数据容器路径与 Bundle Identifier 的映射关系（纯 Swift，跨平台可测）。
public enum LaunchServicesStoreParser: Sendable {
    public static let minStoreBytes = 256
    public static let maxStoreBytes = 64 * 1024 * 1024
    private static let maxStringID: UInt32 = 0x0100_0000
    private static let maxRecordsPerLayout = 100_000

    public struct RecordLayout: Sendable {
        public let label: String
        public let bundleSize: UInt32
        public let bundleIDOffset: UInt32
        public let containerOffset: UInt32
        public let pluginSize: UInt32
        public let pluginBundleIDOffset: UInt32
        public let pluginContainerOffset: UInt32
    }

    /// 覆盖 iOS 16–18 与 iOS 26–27.3 已知 CSStore2 记录尺寸与字段偏移。
    public static let knownLayouts: [RecordLayout] = [
        RecordLayout(
            label: "27.3s", bundleSize: 0x260, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x0F4,
            pluginBundleIDOffset: 0x0C, pluginContainerOffset: 0x6C),
        RecordLayout(
            label: "27.3r", bundleSize: 0x260, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x134,
            pluginBundleIDOffset: 0x04, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.3t", bundleSize: 0x260, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x0F4,
            pluginBundleIDOffset: 0x04, pluginContainerOffset: 0x6C),
        RecordLayout(
            label: "27.3d", bundleSize: 0x25C, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x0F0,
            pluginBundleIDOffset: 0x04, pluginContainerOffset: 0x6C),
        RecordLayout(
            label: "27.3", bundleSize: 0x25C, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x134,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.3b", bundleSize: 0x25C, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x134,
            pluginBundleIDOffset: 0x04, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.3c", bundleSize: 0x25C, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x0F0,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x6C),
        RecordLayout(
            label: "27.2", bundleSize: 0x25C, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x120,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.2b", bundleSize: 0x25C, bundleIDOffset: 0x10, containerOffset: 0x6C, pluginSize: 0x120,
            pluginBundleIDOffset: 0x04, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.2c", bundleSize: 0x25C, bundleIDOffset: 0x0C, containerOffset: 0x6C, pluginSize: 0x120,
            pluginBundleIDOffset: 0x04, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.2d", bundleSize: 0x25C, bundleIDOffset: 0x10, containerOffset: 0x6C, pluginSize: 0x120,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x58),
        RecordLayout(
            label: "27.0", bundleSize: 0x250, bundleIDOffset: 0x0C, containerOffset: 0x68, pluginSize: 0x118,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x54),
        RecordLayout(
            label: "26", bundleSize: 0x23C, bundleIDOffset: 0x0C, containerOffset: 0x64, pluginSize: 0x104,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x50),
        RecordLayout(
            label: "26.5", bundleSize: 0x23C, bundleIDOffset: 0x0C, containerOffset: 0x60, pluginSize: 0x104,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x4C),
        RecordLayout(
            label: "26.5b", bundleSize: 0x23C, bundleIDOffset: 0x08, containerOffset: 0x60, pluginSize: 0x104,
            pluginBundleIDOffset: 0x00, pluginContainerOffset: 0x4C),
        RecordLayout(
            label: "18.5", bundleSize: 0x230, bundleIDOffset: 0x0C, containerOffset: 0x60, pluginSize: 0x0EC,
            pluginBundleIDOffset: 0x0C, pluginContainerOffset: 0x60),
        RecordLayout(
            label: "17.7", bundleSize: 0x22C, bundleIDOffset: 0x0C, containerOffset: 0x60, pluginSize: 0x0E8,
            pluginBundleIDOffset: 0x0C, pluginContainerOffset: 0x60),
        RecordLayout(
            label: "17.3", bundleSize: 0x228, bundleIDOffset: 0x0C, containerOffset: 0x60, pluginSize: 0x0E8,
            pluginBundleIDOffset: 0x0C, pluginContainerOffset: 0x60),
        RecordLayout(
            label: "16.4", bundleSize: 0x21C, bundleIDOffset: 0x0C, containerOffset: 0x60, pluginSize: 0x0E8,
            pluginBundleIDOffset: 0x0C, pluginContainerOffset: 0x60),
    ]

    /// 解析 `bdsl` 二进制并返回规范化容器路径（`/var/mobile/Containers/Data/.../<UUID>`）到 Bundle ID 的无冲突映射。
    public static func parseContainerMap(from data: Data) -> [String: String] {
        guard data.count >= minStoreBytes,
            data.count <= maxStoreBytes,
            data.prefix(4) == Data("bdsl".utf8)
        else {
            return [:]
        }

        return data.withUnsafeBytes { raw -> [String: String] in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return [:]
            }
            let total = raw.count
            let heapStart = findHeapOffset(in: data) ?? 0
            let maxRecordBody = 0x260

            var appPairsByLayout = Array(repeating: [(UInt32, UInt32)](), count: knownLayouts.count)
            var pluginPairsByLayout = Array(repeating: [(UInt32, UInt32)](), count: knownLayouts.count)
            var neededStringIDs = Set<UInt32>()

            var offset = 4
            while offset + 8 <= total {
                let recSize = readUInt32LE(base, at: offset + 4)
                let bodyOffset = offset + 8
                if bodyOffset + Int(recSize) <= total, recSize <= UInt32(maxRecordBody) {
                    for (idx, layout) in knownLayouts.enumerated() {
                        if recSize == layout.bundleSize,
                            appPairsByLayout[idx].count < maxRecordsPerLayout
                        {
                            let bidRef = readUInt32LE(base, at: bodyOffset + Int(layout.bundleIDOffset))
                            let contRef = readUInt32LE(base, at: bodyOffset + Int(layout.containerOffset))
                            if isPlausibleRef(bidRef), isPlausibleRef(contRef) {
                                appPairsByLayout[idx].append((bidRef >> 2, contRef >> 2))
                                neededStringIDs.insert(bidRef >> 2)
                                neededStringIDs.insert(contRef >> 2)
                            }
                        }
                        if recSize == layout.pluginSize,
                            pluginPairsByLayout[idx].count < maxRecordsPerLayout
                        {
                            let bidRef = readUInt32LE(base, at: bodyOffset + Int(layout.pluginBundleIDOffset))
                            let contRef = readUInt32LE(
                                base, at: bodyOffset + Int(layout.pluginContainerOffset))
                            if isPlausibleRef(bidRef), isPlausibleRef(contRef) {
                                pluginPairsByLayout[idx].append((bidRef >> 2, contRef >> 2))
                                neededStringIDs.insert(bidRef >> 2)
                                neededStringIDs.insert(contRef >> 2)
                            }
                        }
                    }
                }
                offset += 4
            }

            guard !neededStringIDs.isEmpty else { return [:] }

            var generalStrings: [UInt32: String] = [:]
            var inHeapStrings = Set<UInt32>()
            var containerPathStrings: [UInt32: String?] = [:]

            var strOffset = 4
            while strOffset + 8 <= total {
                let sid = readUInt32LE(base, at: strOffset)
                if sid > 0, sid < maxStringID, neededStringIDs.contains(sid) {
                    let isHeap = strOffset >= heapStart
                    let alreadyGeneral = generalStrings[sid] != nil
                    let keepGeneral = !alreadyGeneral || (isHeap && !inHeapStrings.contains(sid))
                    let peekLen = readUInt32LE(base, at: strOffset + 4)
                    let maybePath =
                        peekLen >= 6 && peekLen < 0x400 && strOffset + 8 < total
                        && base[strOffset + 8] == 0x2F

                    if keepGeneral || maybePath, let text = decodeCSString(base, count: total, at: strOffset)
                    {
                        if maybePath && text.contains("/mobile/Containers/Data/") {
                            if let existing = containerPathStrings[sid] {
                                if existing != text {
                                    containerPathStrings[sid] = .some(nil)  // 冲突标记
                                }
                            } else {
                                containerPathStrings[sid] = .some(text)
                            }
                        }
                        if keepGeneral {
                            generalStrings[sid] = text
                            if isHeap { inHeapStrings.insert(sid) }
                        }
                    }
                }
                strOffset += 4
            }

            func resolveContainerPath(_ sid: UInt32) -> String? {
                if let entry = containerPathStrings[sid] {
                    guard let value = entry else { return nil }
                    return WallpaperWhitelist.canonicalContainerPath(cleanPath(value))
                }
                guard let fallback = generalStrings[sid] else { return nil }
                return WallpaperWhitelist.canonicalContainerPath(cleanPath(fallback))
            }

            var bestMap: [String: String] = [:]
            for idx in knownLayouts.indices {
                var candidate: [String: String?] = [:]
                for (bidSID, contSID) in appPairsByLayout[idx] {
                    guard let bid = generalStrings[bidSID], looksLikeBundleID(bid),
                        let path = resolveContainerPath(contSID),
                        path.contains("/Data/Application/")
                    else { continue }
                    if let prev = candidate[path] {
                        if prev != bid { candidate[path] = .some(nil) }
                    } else {
                        candidate[path] = .some(bid)
                    }
                }
                for (bidSID, contSID) in pluginPairsByLayout[idx] {
                    guard let bid = generalStrings[bidSID], looksLikeBundleID(bid),
                        let path = resolveContainerPath(contSID),
                        path.contains("/Data/PluginKitPlugin/")
                    else { continue }
                    if let prev = candidate[path] {
                        if prev != bid { candidate[path] = .some(nil) }
                    } else {
                        candidate[path] = .some(bid)
                    }
                }
                var resolved: [String: String] = [:]
                for (path, maybeID) in candidate {
                    if let validID = maybeID {
                        resolved[path] = validID
                    }
                }
                if resolved.count > bestMap.count {
                    bestMap = resolved
                }
            }
            return bestMap
        }
    }

    /// 查找指定 Bundle ID（如 `com.apple.CarPlayWallpaper`）在 CSStore2 中登记的全部候选容器路径。
    public static func containerPaths(forBundleIdentifier bundleID: String, in data: Data) -> [String] {
        let map = parseContainerMap(from: data)
        return map.compactMap { path, id in
            id == bundleID ? path : nil
        }.sorted()
    }

    /// 构造合法的最小 `bdsl` 样本数据（供跨平台单元测试验证容器查表）。
    public static func makeSyntheticStore(
        layout: RecordLayout = knownLayouts[0],
        appEntries: [(bundleID: String, containerPath: String)]
    ) -> Data {
        var out = Data("bdsl".utf8)
        // 对齐填充头与 8 空格字符串表分界标记
        out.append(Data(repeating: 0, count: 28))

        var stringTable = Data("        ".utf8)  // 8 spaces heap marker
        var nextSID: UInt32 = 10

        func addString(_ text: String) -> UInt32 {
            let sid = nextSID
            nextSID += 1
            let utf8 = Data(text.utf8)
            appendUInt32LE(sid, to: &stringTable)
            appendUInt32LE(UInt32(utf8.count), to: &stringTable)
            stringTable.append(utf8)
            if utf8.count % 4 != 0 {
                while stringTable.count % 4 != 0 {
                    stringTable.append(0)
                }
            }
            return sid
        }

        for entry in appEntries {
            let bidSID = addString(entry.bundleID)
            let pathSID = addString(entry.containerPath)
            let isPlugin = entry.containerPath.contains("/Data/PluginKitPlugin/")
            let recSize = isPlugin ? layout.pluginSize : layout.bundleSize
            let bidOff = isPlugin ? layout.pluginBundleIDOffset : layout.bundleIDOffset
            let contOff = isPlugin ? layout.pluginContainerOffset : layout.containerOffset
            appendUInt32LE(1, to: &out)  // record header word 0
            appendUInt32LE(recSize, to: &out)  // record size
            var recordBody = Data(repeating: 0, count: Int(recSize))
            writeUInt32LE(bidSID << 2, into: &recordBody, at: Int(bidOff))
            writeUInt32LE(pathSID << 2, into: &recordBody, at: Int(contOff))
            out.append(recordBody)
        }

        out.append(stringTable)
        if out.count < minStoreBytes {
            out.append(Data(repeating: 0, count: minStoreBytes - out.count))
        }
        return out
    }

    // MARK: - 内部辅助

    private static func isPlausibleRef(_ ref: UInt32) -> Bool {
        ref != 0 && (ref & 3) == 0 && (ref >> 2) < maxStringID
    }

    private static func findHeapOffset(in data: Data) -> Int? {
        let marker = Data("        ".utf8)
        return data.range(of: marker)?.lowerBound
    }

    private static func cleanPath(_ raw: String) -> String {
        var s = raw
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    private static func looksLikeBundleID(_ text: String) -> Bool {
        guard text.count > 2, text.contains("."), !text.hasPrefix(".") else { return false }
        for b in text.utf8 {
            let ok =
                (b >= 0x61 && b <= 0x7A)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x30 && b <= 0x39)
                || b == 0x2E || b == 0x2D || b == 0x5F
            if !ok { return false }
        }
        return true
    }

    private static func decodeCSString(
        _ base: UnsafePointer<UInt8>,
        count: Int,
        at offset: Int
    ) -> String? {
        guard offset >= 0, count - offset >= 8 else { return nil }
        let len = Int(readUInt32LE(base, at: offset + 4))
        guard len > 0, len < 0x800, offset + 8 + len <= count else { return nil }
        if len % 4 != 0 {
            guard offset + 8 + len < count, base[offset + 8 + len] == 0 else { return nil }
        }
        let payload = UnsafeBufferPointer(start: base.advanced(by: offset + 8), count: len)
        if payload.contains(0) { return nil }
        return String(decoding: payload, as: UTF8.self)
    }

    private static func readUInt32LE(_ base: UnsafePointer<UInt8>, at offset: Int) -> UInt32 {
        let b0 = UInt32(base[offset])
        let b1 = UInt32(base[offset + 1]) << 8
        let b2 = UInt32(base[offset + 2]) << 16
        let b3 = UInt32(base[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func writeUInt32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { raw in
            data.replaceSubrange(offset..<(offset + 4), with: raw)
        }
    }
}
