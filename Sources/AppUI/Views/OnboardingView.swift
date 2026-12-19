#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI

/// 第一次打开的引导，盖住整个界面。走完之前不找车机，见 `Onboarding`。
///
/// 用按钮翻页、不用左右滑：权限说明那一页不能被滑过去。
@MainActor
struct OnboardingView: View {
    @ObservedObject var model: CastViewModel
    let onboarding: Onboarding

    /// 第 1 页用插画，另两页用系统图标。
    static let symbols = ["car", "checkmark.circle"]
    /// 完整的三步说明在连接帮助页。
    static let optionSymbols = ["car.fill", "iphone.radiowaves.left.and.right", "airplayvideo"]

    var body: some View {
        OnboardingContent(
            onboarding: onboarding, copy: model.copy,
            advance: { model.advanceOnboarding() }, skip: { model.skipOnboarding() })
    }
}

struct OnboardingContent: View {
    let onboarding: Onboarding
    let copy: CastCopy
    let advance: () -> Void
    let skip: () -> Void
    @Environment(\.isCompactHeight) private var isCompactHeight
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var colors: CastPalette { CastPalette(scheme: scheme) }

    var body: some View {
        VStack(spacing: 0) {
            skipBar
            GeometryReader { area in
                let wide = isCompactHeight && !typeSize.isAccessibilitySize
                if wide {
                    HStack(spacing: 24) {
                        art(small: true).frame(width: area.size.width * 0.37)
                        ScrollView {
                            pageText(leading: true).frame(minHeight: area.size.height)
                        }
                        .id(onboarding.page)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: onboarding.page == 0 ? 54 : 28) {
                            art(small: area.size.height < 450)
                            pageText(leading: false)
                        }
                        .padding(.vertical, 16)
                        .padding(.bottom, area.size.height >= 450 ? 43 : 0)
                        .frame(maxWidth: 440, minHeight: area.size.height)
                        .frame(maxWidth: .infinity)
                    }
                    .id(onboarding.page)
                    .bouncesOnlyWhenTaller()
                }
            }
            // 390 点画幅：插画宽 345、示例与权限卡宽 346，标题栏和按钮仍各留 24 点。
            .padding(.horizontal, isCompactHeight ? 0 : -2)
            if isCompactHeight {
                HStack(spacing: 20) {
                    pageDots
                    Spacer(minLength: 0)
                    nextButton.frame(maxWidth: 320)
                }
                .padding(.top, 6)
            } else {
                VStack(spacing: 28) {
                    pageDots
                    nextButton
                }
                .frame(maxWidth: 440)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, isCompactHeight ? 6 : 19)
        .foregroundStyle(colors.ink)
        .background(colors.backdrop.ignoresSafeArea())
    }

    private var skipBar: some View {
        HStack {
            Text(verbatim: "CastLink").castFont(17, weight: .bold).dynamicTypeSize(
                ...DynamicTypeSize.xxxLarge)
            Spacer()
            if onboarding.canSkip {
                Button(action: skip) {
                    Text(copy.onboardingSkip)
                        .castFont(16, weight: .medium)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .padding(.trailing, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(colors.highlight)
            }
        }
        .padding(.bottom, isCompactHeight ? 0 : 8)
        .frame(minHeight: isCompactHeight ? 44 : 71)
    }

    @ViewBuilder private func art(small: Bool) -> some View {
        if onboarding.page == 0 {
            WelcomeArtwork().frame(maxWidth: 345)
        } else {
            CastHalo(symbol: OnboardingView.symbols[onboarding.page - 1], side: small ? 106 : 156)
        }
    }

    private func pageText(leading: Bool) -> some View {
        let page = copy.onboardingPages[onboarding.page]
        let alignment: TextAlignment = leading ? .leading : .center
        let explanation =
            onboarding.isOnPermissionPage
            ? copy.onboardingPermissionNote
            : onboarding.page == 1 ? copy.onboardingNearby : page.body
        return VStack(alignment: leading ? .leading : .center, spacing: 18) {
            Text(page.title)
                .castFont(leading ? 24 : 26, weight: .bold)
                .frame(minHeight: 31)
                .multilineTextAlignment(alignment)
                .accessibilityAddTraits(.isHeader)
            Text(explanation)
                .castFont(16)
                .foregroundStyle(colors.info)
                .lineSpacing(6)
                .frame(minHeight: 56)
                .multilineTextAlignment(alignment)
                .fixedSize(horizontal: false, vertical: true)
            if onboarding.isOnPermissionPage {
                VStack(alignment: .leading, spacing: 0) {
                    permission(title: copy.onboardingLocal, purpose: copy.onboardingLocalPurpose, link: .wifi)
                        .overlay(alignment: .bottom) {
                            colors.hairline.frame(height: 1).padding(.leading, 46)
                        }
                    permission(
                        title: copy.bluetoothPermissionTitle, purpose: copy.onboardingBluetoothPurpose,
                        link: .bluetooth)
                }
                .padding(.horizontal, 17)
                .castSurface(colors)
                .padding(.top, 12)
            } else if onboarding.page == 1 {
                example.padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: leading ? .leading : .center)
    }

    private var example: some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize { CarAvatar(found: true, showsDot: false) }
            AdaptiveValueLine {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(copy.onboardingSampleName).castFont(17, weight: .semibold)
                        CarLinkIcon(link: .bluetooth, lit: false).accessibilityHidden(true)
                    }
                    Text(copy.bluetoothHeard).castFont(14).foregroundStyle(colors.info)
                }
            } value: {
                Text(copy.onboardingSample).castFont(14, weight: .medium).foregroundStyle(colors.info)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 17)
        .padding(.vertical, 10)
        .frame(minHeight: 80)
        .castSurface(colors)
        .accessibilityElement(children: .combine)
    }

    private func permission(title: String, purpose: String, link: CarLink) -> some View {
        HStack(spacing: 13) {
            CarLinkIcon(link: link, lit: false, guide: true).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).castFont(16, weight: .semibold)
                Text(purpose).castFont(14).foregroundStyle(colors.info)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var pageDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<Onboarding.pageCount, id: \.self) { index in
                Circle()
                    .fill(index == onboarding.page ? colors.action : colors.pageDot)
                    .frame(width: 9, height: 9)
            }
        }
        .accessibilityHidden(true)
    }

    private var nextButton: some View {
        let next = onboarding.page == 0 ? copy.onboardingStart : copy.onboardingStep
        return Button(action: advance) {
            Text(onboarding.isOnPermissionPage ? copy.onboardingDone : next)
        }
        .buttonStyle(CastButtonStyle(kind: .primary, height: isCompactHeight ? 48 : 56))
    }
}
#endif
