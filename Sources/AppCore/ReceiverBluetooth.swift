import CastLinkCore
import CastLinkPorts
import Foundation

/// 每台接收端的蓝牙地址记在这里（JSON 进键值存储）。最近动过的排前面，最多留 `maxEntries` 台。
/// 认接收端用的键和「有没有麦克风」那一份一样（`ReceiverInterfaceSize.key(for:)`）。
///
/// 只记有稳定身份的接收端（`keeps`）。没有身份的（蓝牙里刚听到、带着热点去连的那一行；手填的地址）同一种协议
/// 共用一把键：屏幕 DPI 那样的设置共用一份无妨，蓝牙地址是某一台车机的标识，记在共用的键下面就会被下一台
/// 没有身份的拿去报给手机，删掉这台车机时也删不到它（删的是它认出身份之后的那把键）。这样的接收端开投时
/// 手机正用着的蓝牙音频设备照样当场带上，只是不记；等它认出身份，下一次开投再记到它自己名下。
///
/// 给谁用：实验功能「向手机报告车机蓝牙地址」开着的那一遍投屏，车载界面的源把它写进报给手机的 `bluetoothIDs`
/// （`SourceRequest.receiverBluetoothAddress`）。
///
/// 地址有两个来处（`Source`）：
/// - 开投那一刻手机正用着的蓝牙音频设备（`BluetoothAudioPort`，系统给的端口标识里带着地址）：手机的蓝牙通话
///   和蓝牙音乐连的就是它，当场就能带上。真机上那台亿连车机握手里不给地址，靠的是这一个。
/// - 接收端在握手里自己报的：要连上了才知道，这一次连上时记下，**下一次**给这一台造内容源时才带得上；它报的
///   是不是手机蓝牙上的那一台也无从验证。所以前一种记着的时候，这一种不盖它。
///
/// 地址是这台车机的标识：只存在本机这一处，不进诊断记录（记录里只说「记着 / 没记着」）；删掉这台车机时一起删
/// （`CarDataRegistry.Slot.bluetoothAddress`）。
struct ReceiverBluetoothStore: Sendable {
    static let key = "castlink.receiverBluetooth"
    static let maxEntries = RememberedCars.limit

    private let store: any KeyValueStore

    init(store: any KeyValueStore) {
        self.store = store
    }

    /// 存进去的样子。`source` 只在是手机看到的那一种时写；没有的（连同旧存档）是接收端报的。
    private struct Entry: Codable, Equatable {
        let receiver: String
        var address: String
        var source: Source?
    }

    /// 这台接收端名下记不记蓝牙地址：扫描到的不记（和别的几份一样），没有稳定身份的也不记（见类型说明）。
    private static func keeps(_ peer: DiscoveredPeer) -> Bool {
        ReceiverInterfaceSize.isKept(peer) && peer.identity != nil
    }

    /// 存着的这一条算不算数：键里「身份」那一段是空的不算——以前的版本在共用的那把键下面记过的，读的时候当
    /// 没有，下一次写存储时一并丢掉。
    private static func counts(_ entry: Entry) -> Bool { !entry.receiver.hasSuffix("|") }

    /// 这一台上次报的蓝牙地址；没报过、这一台名下不记（或者存档读不出来）为 nil。
    func address(of peer: DiscoveredPeer) -> String? {
        guard Self.keeps(peer) else { return nil }
        let key = ReceiverInterfaceSize.key(for: peer)
        return entries().first { $0.receiver == key }?.address
    }

    /// 记着的地址是谁给的。
    enum Source: String, Codable, Sendable {
        /// 接收端在握手里自己报的。
        case receiver
        /// 开投那一刻手机正用着的蓝牙音频设备（`BluetoothAudioPort`）。
        case phone
    }

    /// 这一台这一次的地址。和记着的一样时不往前挪。返回地址有没有变。
    ///
    /// 手机看到的盖得了接收端报的；接收端报的不盖手机看到的（返回 false，记着的不动）。两头给的是同一个地址时，
    /// 记成手机看到的——地址没变，返回 false。
    @discardableResult
    func remember(_ address: String, of peer: DiscoveredPeer, from source: Source = .receiver) -> Bool {
        // 扫描到的、没有稳定身份的车机名下什么都不记。
        guard Self.keeps(peer) else { return false }
        let key = ReceiverInterfaceSize.key(for: peer)
        var all = entries()
        let index = all.firstIndex { $0.receiver == key }
        if let index {
            let known = all[index]
            if source == .receiver, known.source == .phone { return false }
            if known.address == address {
                guard source == .phone, known.source != .phone else { return false }
                all[index].source = .phone
                store.set(try? JSONEncoder().encode(all), forKey: Self.key)
                return false
            }
            all.remove(at: index)
        }
        all.insert(Entry(receiver: key, address: address, source: source == .phone ? .phone : nil), at: 0)
        store.set(try? JSONEncoder().encode(Array(all.prefix(Self.maxEntries))), forKey: Self.key)
        return true
    }

    /// 读不出来（没存过、存档损坏）就当没有。不算数的那几条（`counts`）不在里面。
    private func entries() -> [Entry] {
        guard let stored = store.data(forKey: Self.key) else { return [] }
        return ((try? JSONDecoder().decode([Entry].self, from: stored)) ?? []).filter(Self.counts)
    }

    func contains(_ key: String) -> Bool {
        entries().contains { $0.receiver == key }
    }

    func remove(for key: String) {
        var all = entries()
        let before = all.count
        all.removeAll { $0.receiver == key }
        if all.count != before {
            store.set(all.isEmpty ? nil : try? JSONEncoder().encode(all), forKey: Self.key)
        }
    }
}

/// 手机这一刻的声音出口里蓝牙音频设备那几个端口。系统给每个端口一个标识（`AVAudioSessionPortDescription.uid`），
/// 蓝牙音频设备的形如 `AA:BB:CC:DD:EE:FF-tacl`（蓝牙音乐）、`AA:BB:CC:DD:EE:FF-tsco`（蓝牙通话）：前十七个字符
/// 是这台设备的蓝牙地址。
enum BluetoothAudioPort {
    /// 从端口标识里取出蓝牙地址，写成 `AA:BB:CC:DD:EE:FF`；不是这个样子的为 nil。
    ///
    /// 只认「六段两位十六进制、冒号隔开」打头，后面要么没有了、要么跟一个 `-`（再后面是什么不看）。扬声器、有线
    /// 耳机的标识是词，低功耗蓝牙设备的是一串编号，都不是这个样子。全零、全 F 是占位的，不认。照字节看——标识
    /// 是系统给的，可这里不该因为一串没见过的字符出界。
    static func address(fromUID uid: String) -> String? {
        let bytes = Array(uid.utf8)
        guard bytes.count >= 17, bytes.count == 17 || bytes[17] == UInt8(ascii: "-") else { return nil }
        var address: [UInt8] = []
        address.reserveCapacity(17)
        for (index, byte) in bytes.prefix(17).enumerated() {
            if index % 3 == 2 {
                guard byte == UInt8(ascii: ":") else { return nil }
                address.append(byte)
                continue
            }
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "F"):
                address.append(byte)
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                address.append(byte - 32)
            default:
                return nil
            }
        }
        let text = String(decoding: address, as: UTF8.self)
        guard text != "00:00:00:00:00:00", text != "FF:FF:FF:FF:FF:FF" else { return nil }
        return text
    }
}
