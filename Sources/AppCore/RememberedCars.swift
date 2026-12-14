import CastLinkCore
import CastLinkPorts
import Foundation

/// 用过的一台车机：首页那张清单里「没搜到也列着」的那些。按网络身份认（协议加身份），地址会变。
public struct RememberedCar: Sendable, Equatable, Codable {
    public var sinkID: String
    public var identity: String
    /// 最近一次见到它时它报的名字。记下的那一刻不知道名字的（只给它存了热点、它不在清单里）为空。
    public var name: String
    /// 最近一次投出画面的时刻（墙上的钟）。没投成过（只给它存过热点）为 nil。
    public var lastUsedAt: Date?
    /// 最近一次出画面时它的端点（「地址:端口」）：它没搜到的时候，拿来看手机此刻在不在它的网段上。
    public var endpoint: String?
    /// 这台车机在握手里报的编号就是 `identity`，对上过（`true`）；没对上过、没报过为 nil。
    ///
    /// 给谁用：等它重新出现时，它原来的地址上是一行没有编号的（没人宣告、试连到的），连上之后握手里报的编号
    /// 不是它的——那不是它。只有对上过的车机才这样认：握手里的编号和宣告出来的身份是不是同一串，各家车机
    /// 不一定一样，这一台自己对上过才作数。对上过一次就一直算（之后哪一次握手里没报，不抹掉）。
    public var identityHeardInHandshake: Bool?

    public init(
        sinkID: String, identity: String, name: String, lastUsedAt: Date? = nil, endpoint: String? = nil,
        identityHeardInHandshake: Bool? = nil
    ) {
        self.sinkID = sinkID
        self.identity = identity
        self.name = name
        self.lastUsedAt = lastUsedAt
        self.endpoint = endpoint
        self.identityHeardInHandshake = identityHeardInHandshake
    }

    /// 这台车名下存东西用的键（热点、屏幕 DPI、「自动连接」开关），也是它在清单里的 `id`。
    public var key: String { ReceiverInterfaceSize.key(sinkID: sinkID, identity: identity) }

    public func matches(_ peer: DiscoveredPeer) -> Bool {
        peer.sinkID.raw == sinkID && peer.identity == identity
    }
}

/// 「用过的车机」那张表（JSON 进键值存储）。最近碰过的在前——投出了画面、刚给它存了热点。最多 `limit` 台，
/// 多了挤掉排在最后的。
///
/// 挤掉不是只从表里拿走：调用的人要把那一台名下存的东西一起删掉（`CarDataRegistry.delete`）——表里看不见的
/// 车机名下不留东西。所以挤掉了谁，这里说出来。
///
/// 表是这一版新加的（`AppDataSchema` 的格式号跟着加了一），没有从旧版本带东西过来的那一手：发布前不做旧数据
/// 兼容，格式一改启动时全清。
public struct RememberedCars: Sendable {
    public static let key = "castlink.rememberedCars"
    /// 最多记这么多台。每台车机名下那几份（热点、屏幕 DPI、「自动连接」开关、按着不自动连、有没有麦克风）的
    /// 上限都跟着它：表里列着的车机，名下的东西不该先被别的表挤掉。
    public static let limit = 32

    private let store: any KeyValueStore

    public init(store: any KeyValueStore) {
        self.store = store
    }

    /// 全部记着的，最近碰过的在前。
    public func all() -> [RememberedCar] {
        guard let data = store.data(forKey: Self.key),
            let cars = try? JSONDecoder().decode([RememberedCar].self, from: data)
        else { return [] }
        return cars
    }

    /// 这台车机投出了画面：记下——已经记着的更新名字、时刻、端点，挪到最前。没有稳定身份的记不了，返回 nil。
    /// - Parameter identityHeardInHandshake: 这一次握手里它报的编号就是它的身份
    ///   （`RememberedCar.identityHeardInHandshake`）。之前对上过的照旧算，不因为这一次没对而抹掉。
    /// - Returns: 因为超出上限被挤掉的那几台（平常是空的）。
    @discardableResult
    public func used(_ peer: DiscoveredPeer, at time: Date, identityHeardInHandshake: Bool = false)
        -> [RememberedCar]?
    {
        guard let identity = peer.identity else { return nil }
        var cars = all()
        let heardBefore = cars.first { $0.matches(peer) }?.identityHeardInHandshake == true
        cars.removeAll { $0.matches(peer) }
        cars.insert(
            RememberedCar(
                sinkID: peer.sinkID.raw, identity: identity, name: peer.name, lastUsedAt: time,
                endpoint: peer.id,
                identityHeardInHandshake: heardBefore || identityHeardInHandshake ? true : nil),
            at: 0)
        return write(cars)
    }

    /// 表里的这一台在握手里报的编号就是它的身份：记上（不挪位置，别的不动）。不在表里的、没有身份的、已经
    /// 记着的不写，返回 false。
    @discardableResult
    public func heardItsIdentityInHandshake(_ peer: DiscoveredPeer) -> Bool {
        var cars = all()
        guard let index = cars.firstIndex(where: { $0.matches(peer) }),
            cars[index].identityHeardInHandshake != true
        else { return false }
        cars[index].identityHeardInHandshake = true
        _ = write(cars)
        return true
    }

    /// 刚给这台车机存了热点、它还没投成过：补一台没有时刻的，排在最前。已经记着的不动（返回 nil）。
    /// - Returns: 因为超出上限被挤掉的那几台（平常是空的）。
    @discardableResult
    public func adopt(sinkID: String, identity: String, name: String, endpoint: String? = nil)
        -> [RememberedCar]?
    {
        var cars = all()
        guard !cars.contains(where: { $0.sinkID == sinkID && $0.identity == identity }) else { return nil }
        cars.insert(RememberedCar(sinkID: sinkID, identity: identity, name: name, endpoint: endpoint), at: 0)
        return write(cars)
    }

    /// 忘掉这一台。本来就没记着的返回 false。
    @discardableResult
    public func forget(key: String) -> Bool {
        var cars = all()
        let before = cars.count
        cars.removeAll { $0.key == key }
        guard cars.count != before else { return false }
        _ = write(cars)
        return true
    }

    private func write(_ cars: [RememberedCar]) -> [RememberedCar] {
        let kept = Array(cars.prefix(Self.limit))
        store.set(kept.isEmpty ? nil : try? JSONEncoder().encode(kept), forKey: Self.key)
        return Array(cars.dropFirst(Self.limit))
    }
}
