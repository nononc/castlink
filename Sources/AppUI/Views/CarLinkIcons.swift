#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI

/// 首页那张车机表里紧跟在车机名字后面的小图标：这台车是哪一路搜到的（蓝牙、Wi‑Fi），此刻正在用的是哪一路。
///
/// 正在用的那一路是蓝底白字，其余是浅底线形标记。旁白不念它们，怎么搜到的并在那一行的一整句里
/// （`CastPresentation.spokenHowFound`）。
struct CarLinkIcons: View {
    let links: [CarLink]
    let inUse: CarLink?

    var body: some View {
        HStack(spacing: 5) {
            ForEach(links, id: \.self) { link in
                CarLinkIcon(link: link, lit: link == inUse)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 一个小图标。两种一样大、一样的角；蓝牙那一个系统图标库里没有，照同一个样子自己画（色块里把那一笔折线挖掉）。
struct CarLinkIcon: View {
    let link: CarLink
    let lit: Bool
    var guide = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = CastPalette(scheme: scheme)
        let side: CGFloat = guide ? 30 : 20
        glyph
            .foregroundStyle(guide ? colors.highlight : lit ? Color.white : colors.info)
            .frame(width: side, height: side)
            .background(
                guide ? colors.soft : lit ? colors.action : colors.muted,
                in: RoundedRectangle(cornerRadius: guide ? 9 : 5.5, style: .continuous))
    }

    @ViewBuilder private var glyph: some View {
        switch link {
        case .bluetooth:
            BluetoothMark().frame(width: guide ? 10 : 8, height: guide ? 18 : 14)
        case .wifi:
            Image(systemName: "wifi").font(.system(size: guide ? 15 : 11, weight: .semibold))
        }
    }
}

/// 蓝牙的标记，一笔折线画成：系统图标库里没有它。
struct BluetoothMark: View {
    var body: some View {
        GeometryReader { box in
            let (width, height) = (box.size.width, box.size.height)
            Path { path in
                path.move(to: CGPoint(x: 0, y: height * 0.25))
                path.addLine(to: CGPoint(x: width, y: height * 0.75))
                path.addLine(to: CGPoint(x: width * 0.5, y: height))
                path.addLine(to: CGPoint(x: width * 0.5, y: 0))
                path.addLine(to: CGPoint(x: width, y: height * 0.25))
                path.addLine(to: CGPoint(x: 0, y: height * 0.75))
            }
            .stroke(style: StrokeStyle(lineWidth: max(1.4, width * 0.2), lineCap: .round, lineJoin: .round))
        }
    }
}
#endif
