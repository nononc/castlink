import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnSink

final class PromptPCMTests: XCTestCase {
    private func frame(_ samples: Data, _ rate: Int, _ channels: Int) -> AudioFrame {
        AudioFrame(
            encoding: .pcm, payload: samples, ptsNanos: 12_345,
            sampleRate: rate, channels: channels, lane: .alternate)
    }

    /// 同一句话整块送，和从任意完整采样处分块送，产生的每个字节应该相同。
    func testChangingPacketBoundariesCannotChangeDurationOrSamples() throws {
        let rates = [8000, 16000, 24000, 32000, 44100, 48000]
        let lengths = [1, 3, 17, 1, 103, 5, 157]
        let count = lengths.reduce(0, +)
        for inputChannels in 1...2 {
            var bytes = Data()
            for i in 0..<count {
                let value = Int16(truncatingIfNeeded: i * 1319 + 32767)
                for sample in [value, ~value].prefix(inputChannels) {
                    bytes.append(UInt8(truncatingIfNeeded: sample))
                    bytes.append(UInt8(truncatingIfNeeded: sample >> 8))
                }
            }
            for input in rates {
                for output in rates {
                    for channels in 1...2 {
                        var whole = PromptPCM()
                        let expected = try XCTUnwrap(
                            whole.convert(frame(bytes, input, inputChannels), to: output, channels: channels))
                        XCTAssertEqual(expected.payload.count, count * output / input * channels * 2)
                        XCTAssertEqual(expected.channels, channels)
                        XCTAssertEqual(expected.sampleRate, output)
                        XCTAssertEqual(expected.lane, .alternate)
                        XCTAssertEqual(expected.ptsNanos, 12_345)
                        if input == output, channels == inputChannels {
                            XCTAssertEqual(expected.payload, bytes)
                        }
                        var pieces = PromptPCM()
                        var result = Data()
                        var index = 0
                        for length in lengths {
                            let end = index + length * inputChannels * 2
                            let part = frame(bytes[index..<end], input, inputChannels)
                            let converted = try XCTUnwrap(
                                pieces.convert(part, to: output, channels: channels))
                            result.append(converted.payload)
                            index = end
                        }
                        XCTAssertEqual(
                            result, expected.payload, "\(input)/\(inputChannels) → \(output)/\(channels)")
                    }
                }
            }
        }
    }

    func testIncompleteSamplesAndUnsupportedShapesAreNotPlayedAsAnotherFormat() {
        var converter = PromptPCM()
        for bad in [
            frame(Data([1]), 48000, 1), frame(Data([1, 2]), 48000, 2),
            frame(Data(count: 4), 0, 1), frame(Data(count: 4), 24000, 0),
        ] {
            XCTAssertNil(converter.convert(bad, to: 48000, channels: 1))
        }
    }

    func testInterleavedSourcesKeepTheirOwnFractionalSamplesUntilTheirStreamIsReplaced() throws {
        let prompt = AudioFrame.Origin(.alternate)
        let alert = AudioFrame.Origin(.main)
        func input(_ source: AudioFrame.Origin, samples: Int, mark: UInt8) -> AudioFrame {
            var piece = frame(Data(repeating: mark, count: 2 * samples), 44100, 1)
            piece.origin = source
            return piece.onLane(.alternate)
        }
        var a = PromptPCM()
        var b = PromptPCM()
        let first = try XCTUnwrap(a.convert(input(alert, samples: 73, mark: 9), to: 48000, channels: 1))
        let other = try XCTUnwrap(b.convert(input(prompt, samples: 147, mark: 7), to: 48000, channels: 1))
        let last = try XCTUnwrap(a.convert(input(alert, samples: 74, mark: 9), to: 48000, channels: 1))
        XCTAssertEqual(first.payload + last.payload, Data(repeating: 9, count: 160 * 2))
        XCTAssertEqual(other.payload, Data(repeating: 7, count: 160 * 2))
        let next = try XCTUnwrap(
            a.convert(input(AudioFrame.Origin(.main), samples: 73, mark: 12), to: 48000, channels: 1))
        XCTAssertEqual(next.payload, Data(repeating: 12, count: first.payload.count))
    }
}
