import CastLinkPorts

/// 画面帧从内容源收到、到交给接收端，中间等了多久。只量、不改行为。
///
/// 发帧循环一帧一帧等接收端的 `send` 返回。`send` 卡着的时候（链路写不动、车机不收）内容源照旧交帧，这些帧
/// 在内容源和发帧循环之间排着——那一段没有上限，各接收端自己的排队检查也看不到它。放开之后排着的照发：
/// 屏上先追一段旧画面。要不要给这一段加上限、上限取多少，得先知道真机上它出不出现、有多长：这里把
/// 「取出来要交给接收端的那一刻，这一帧已经等了多久」记下来。
///
/// - 等过 `threshold` 的帧连着的一段算一段；这一段过去（取到一帧没等过限的）记一笔 `session.video.waited`：
///   `spell`（这条会话上的第几段）、`maxMs`（最久的一帧等了多久）、`frames` / `bytes`（这一段交出去几帧、
///   多少字节）、`forMs`（从头一帧迟的到缓过来用了多久）。
/// - 会话没了的时候那一段还开着：照记，多一项 `open=1`。
/// - 一条会话上逐段记的最多 `notedSpells` 段；再多的收场时并成一笔（`spells` 段、其中最久的、一共几帧多少
///   字节）。平常——没有帧等过限——一笔都不记。
///
/// 两条会话之间的帧取出来就丢，不交给下一条会话；所以这里数到的都是真交给了接收端的旧画面。卡着的那一次
/// `send` 自己不算：那一帧是按时取出来的。
///
/// 只对时间戳就是到手那一刻的内容源量（`SourceCapabilities.videoStampedOnArrival`）。
struct VideoWaitWatch {
    /// 等过这么久的帧才算「等过」：亿连那一头画面在发送队列里最多排 500 毫秒，这里取它的一半；平常的调度
    /// 抖动到不了这个数。
    static let threshold: TimeSpan = .milliseconds(250)
    /// 一条会话上逐段记的最多这么多段（记录的规矩：一次会话几十笔，不是每一帧一笔）。
    static let notedSpells = 8

    private struct Spell {
        var began: Int64
        var longest: Int64 = 0
        var frames = 0
        var bytes = 0
    }

    private var open: Spell?
    private var spells = 0
    /// 逐段记满了之后的那些段，并在一起。
    private var rest = Spell(began: 0)
    private var restSpells = 0

    /// 取出一帧、马上要交给接收端。`stamped` 是它的时间戳，`now` 是此刻，同一只钟上的纳秒数。
    /// - Returns: 要记的一笔（等过的那一段到这一帧为止过去了）；没有就是 nil。
    mutating func taking(stamped: Int64, bytes: Int, now: Int64) -> DiagnosticNote? {
        let waited = now - stamped
        guard waited >= Self.threshold.nanos else { return close(at: now, stillOpen: false) }
        var spell = open ?? Spell(began: now)
        spell.longest = max(spell.longest, waited)
        spell.frames += 1
        spell.bytes += bytes
        open = spell
        return nil
    }

    /// 这条会话没了。
    /// - Returns: 要记的一笔：还开着的那一段，或者逐段记满之后并起来的那些；没有就是 nil。
    mutating func ended(now: Int64) -> DiagnosticNote? {
        let wasOpen = open != nil
        let last = close(at: now, stillOpen: true)
        guard restSpells > 0 else { return last }
        var fields = [
            DiagnosticNote.Field("spells", "\(restSpells)"),
            DiagnosticNote.Field("maxMs", "\(rest.longest / 1_000_000)"),
            DiagnosticNote.Field("frames", "\(rest.frames)"),
            DiagnosticNote.Field("bytes", "\(rest.bytes)"),
        ]
        if wasOpen { fields.append(DiagnosticNote.Field("open", "1")) }
        restSpells = 0
        rest = Spell(began: 0)
        return DiagnosticNote(topic: "session.video.waited", fields: fields)
    }

    private mutating func close(at now: Int64, stillOpen: Bool) -> DiagnosticNote? {
        guard let spell = open else { return nil }
        open = nil
        spells += 1
        guard spells <= Self.notedSpells else {
            restSpells += 1
            rest.longest = max(rest.longest, spell.longest)
            rest.frames += spell.frames
            rest.bytes += spell.bytes
            return nil
        }
        var fields = [
            DiagnosticNote.Field("spell", "\(spells)"),
            DiagnosticNote.Field("maxMs", "\(spell.longest / 1_000_000)"),
            DiagnosticNote.Field("frames", "\(spell.frames)"),
            DiagnosticNote.Field("bytes", "\(spell.bytes)"),
            DiagnosticNote.Field("forMs", "\((now - spell.began) / 1_000_000)"),
        ]
        if stillOpen { fields.append(DiagnosticNote.Field("open", "1")) }
        return DiagnosticNote(topic: "session.video.waited", fields: fields)
    }
}
