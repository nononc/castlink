import Foundation

/// 传输端点标识（真实=host:port 的编码；仿真=逻辑 id）。
public struct TransportEndpoint: Sendable, Hashable {
    public let id: String
    public init(_ id: String) { self.id = id }
}

/// 网卡类型（避开 Network.framework 的 `NWInterface.InterfaceType`；真实 Adapter 负责映射）。
public enum InterfaceKind: Sendable, Equatable {
    case wifi
    case wiredEthernet
    case cellular
    case loopback
    case other
}

/// 连接的网卡/路由约束。真实=`NWParameters.requiredInterfaceType` 或按子网选接口；仿真=按登记信息匹配。
/// 比硬编网卡名稳：iPhone 热点给车机常是 bridge100/ap1 而非 en0。
public enum RouteHint: Sendable, Equatable {
    case any
    case interface(InterfaceKind)
    /// 没有预选接口时，由适配器按本机真实前缀查找与给定 IPv4 同网段的地址。
    case matchingSubnet(String)
    /// 已由投屏选定的直连地址。地址或接口失效就拒绝，换路与否由调用方决定。
    case localIPv4(LocalAddress)
}

/// 按端点建立一条传输连接。真实=NWConnection；仿真=内存网络。
/// 放在 Ports（而非 Core），用 `TransportEndpoint` 而不是上层 `DiscoveredPeer`，保持分层。
public protocol TransportConnector: Sendable {
    /// 调用它的任务被取消时，还在等对端应答的连接在 1 秒内放弃并抛错（真实适配器抛 `CancellationError`），
    /// 不等到连接超时；放弃的连接不留下描述符。
    func connect(to endpoint: TransportEndpoint) async throws -> any Transport
    /// 带路由约束的连接。旧的提示不支持时仍忽略；明确指定本地地址而不支持时拒绝，由上层决定是否回退。
    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport
    /// 最近一次连 `endpoint` 没成、系统给的原因（哪一种路由约束连的都算）；只给诊断用（唯一的例外见
    /// `TransportConnectFailure`）。
    ///
    /// 没失败过、之后又连上了、调用方自己取消的、实现没有这个概念（仿真的）、包装层没转给里层时都是 nil。
    /// 用法：`connect` 抛了错，紧接着问一句，记「没连上」那一笔时带上。同一个端点同时有两处在连的话，拿到的
    /// 可能是另一处的那一次——目的地一样，原因多半也一样。
    func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure?
}

extension TransportConnector {
    public func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? { nil }

    public func connect(
        to endpoint: TransportEndpoint, route: RouteHint
    ) async throws -> any Transport {
        if case .localIPv4 = route { throw TransportError.refused }
        return try await connect(to: endpoint)
    }
}

/// 双向传输网络：既能连出去，也能在某端点监听（亿连是车机反向连手机，手机需监听）。
/// 真实=Network.framework(NWConnection + NWListener)；仿真=内存 fabric。
public protocol TransportFabric: TransportConnector {
    /// 在某端点监听，返回入站连接流。
    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener
}
