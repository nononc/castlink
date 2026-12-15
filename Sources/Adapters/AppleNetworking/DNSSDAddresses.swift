import CastLinkPorts

/// 一个服务实例的 A 记录和上一次交给浏览者的值。服务还在、最后一条 A 记录却没了时，
/// 要撤回旧实例，等新地址来了再报出现。没有地址的 TXT 刷新不能使它重新上线。
struct DNSSDAddresses: Sendable {
    private struct Record {
        let literal: String
        var interfaces: Set<UInt32>
    }
    private var records: [Record] = []
    private var announced: ServiceInstance?
    var isEmpty: Bool { records.isEmpty }
    var isAnnounced: Bool { announced != nil }

    mutating func record(_ literal: String, on interface: UInt32, added: Bool) {
        // 同一地址可同时在两块网卡上出现；重复的 Add 不要计两次。
        if let index = records.firstIndex(where: { $0.literal == literal }) {
            if added {
                records[index].interfaces.insert(interface)
            } else {
                records[index].interfaces.remove(interface)
                if records[index].interfaces.isEmpty { records.remove(at: index) }
            }
        } else if added {
            records.append(Record(literal: literal, interfaces: [interface]))
        }
    }

    mutating func removeInterface(_ interface: UInt32) {
        for index in records.indices { records[index].interfaces.remove(interface) }
        records.removeAll { $0.interfaces.isEmpty }
    }

    mutating func withdraw() -> ServiceEvent? {
        guard let previous = announced else { return nil }
        announced = nil
        return .disappeared(previous.id)
    }

    mutating func event(id: ServiceInstanceID, port: UInt16, txt: [String: String]) -> ServiceEvent? {
        guard !isEmpty else { return withdraw() }
        // 只要一个地址还有网卡能用，保留它最初的次序。回环排到最后。
        let addresses = records.map(\.literal)
        func loopback(_ ip: String) -> Bool { ip.hasPrefix("127.") || ip == "::1" }
        let instance = ServiceInstance(
            id: id, addresses: addresses.filter { !loopback($0) } + addresses.filter(loopback),
            port: port, txt: txt)
        guard instance != announced else { return nil }
        defer { announced = instance }
        return announced == nil ? .appeared(instance) : .updated(instance)
    }
}
