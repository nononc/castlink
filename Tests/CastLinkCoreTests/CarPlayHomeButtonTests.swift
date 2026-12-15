import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 验的是模拟手机实际拿到的控制口应答；AppIcon 目录有图标不等于 CarPlay 桌面收到了图标。
final class CarPlayHomeButtonTests: XCTestCase {
    func testThePhoneReceivesTheVehicleButtonOnBothLayoutsAndWithAudioOff() async throws {
        for (width, height, audio) in [(1904, 672, true), (2336, 816, false)] {
            let env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
            let accessory = CarPlayCrypto.generateEd25519()
            let phone = CarPlayCrypto.generateEd25519()
            let controller = Data("scripted-phone".utf8)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("test-receiver".utf8),
                accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
                knownControllers: [controller: phone.publicKey], deviceName: "设备自定义名称",
                capabilities: SourceCapabilities(
                    codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: audio))
            let format = NegotiatedFormat(
                width: width, height: height, fps: 60, videoCodec: .h264, hasAudio: audio)
            _ = try await source.start(prefer: format, env: env)
            var opened = try await VirtualCarPlayPhone.open(
                env: env, controlEndpoint: TransportEndpoint("carplay-receiver:7000"),
                host: "carplay-receiver",
                controllerID: controller, controllerLTSK: phone.privateKey,
                accessoryLTPK: accessory.publicKey,
                streamConnectionID: 10, wantsAudio: false, answersCommands: true, onCommand: { _ in })
            let again = try await opened.ask("POST", "/info", what: "重复获取能力表")
            _ = try await opened.ask(
                "POST", "/command", body: .dict(["type": .string("requestUI")]), what: "车机入口请求")
            opened.eventTask?.cancel()
            await opened.event?.close()
            await opened.control.close()
            await source.stop()

            guard case .dict(let info)? = opened.info else { return XCTFail("手机没收到 GET /info") }
            XCTAssertEqual(try BinaryPlist.parse(again.body), opened.info)
            XCTAssertLessThan(again.body.count, 60 * 1024, "给控制通道单帧上限留出响应头余量")
            XCTAssertEqual(info["name"], .string("设备自定义名称"))
            XCTAssertEqual(info["audioFormats"] != nil, audio)
            XCTAssertEqual(info["oemIconVisible"], .bool(true))
            XCTAssertEqual(info["oemIconLabel"], .string("CastLink"))
            guard case .array(let icons)? = info["oemIcons"] else {
                XCTFail("缺少 CarPlay 桌面车机按钮的图片数组")
                continue
            }
            XCTAssertEqual(icons.count, 3)
            for (entry, size) in zip(icons, [60, 120, 180]) {
                guard case .dict(let icon) = entry, case .data(let png)? = icon["imageData"] else {
                    return XCTFail("需要内嵌图片字节，不是资源名或 URL")
                }
                XCTAssertEqual(icon["prerendered"], .bool(true))
                XCTAssertEqual(icon["widthPixels"], .integer(Int64(size)))
                XCTAssertEqual(icon["heightPixels"], .integer(Int64(size)))
                XCTAssertGreaterThan(png.count, 100)
                let side = Data([0, 0, 0, UInt8(size)])
                XCTAssertEqual(
                    png.prefix(24),
                    Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13])
                        + Data("IHDR".utf8) + side + side, "PNG 尺寸必须和声明一致")
                XCTAssertEqual(png.suffix(8), Data([73, 69, 78, 68, 174, 66, 96, 130]))
            }
        }
    }
}
