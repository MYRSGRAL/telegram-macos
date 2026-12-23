import PlatformServices
import XCTest

final class PlatformAudioTimelineTests: XCTestCase {
    func testSeekKeepsTheFirstSampleAtOrAfterTheTarget() {
        let count = 1024
        let timeAt: (Int) -> Double = { Double(7 * 44_100 + $0) / 44_100 }
        func retained(from minimum: Double) -> Range<Int>? {
            PlatformAudioTimeline<Int64>.retainedSamples(count: count, from: minimum, start: timeAt(0), end: timeAt(count)) { timeAt($0) }
        }

        for index in [1, 44, 441, 512, count - 1] {
            XCTAssertEqual(retained(from: timeAt(index).nextDown), index..<count)
            XCTAssertEqual(retained(from: timeAt(index)), index..<count)
            XCTAssertEqual(retained(from: timeAt(index).nextUp), index + 1 == count ? nil : (index + 1)..<count)
        }
        XCTAssertNil(retained(from: timeAt(count).nextDown))
        XCTAssertNil(retained(from: timeAt(count)))
    }

    func testSeekSkipsUnneededTimingReadsAndRejectsInvalidTimes() {
        func unusedEnd() -> Double {
            XCTFail("Unexpected packet end read")
            return .nan
        }
        func unusedSample(_ index: Int) -> Double? {
            XCTFail("Unexpected sample read at \(index)")
            return nil
        }

        for minimum: Double? in [nil, 6, 7] {
            XCTAssertEqual(PlatformAudioTimeline<Int64>.retainedSamples(count: 4, from: minimum, start: 7, end: unusedEnd(), timeAt: unusedSample), 0..<4)
        }
        XCTAssertNil(PlatformAudioTimeline<Int64>.retainedSamples(count: 0, from: nil, start: 7, end: unusedEnd(), timeAt: unusedSample))
        XCTAssertNil(PlatformAudioTimeline<Int64>.retainedSamples(count: 4, from: .infinity, start: 7, end: unusedEnd(), timeAt: unusedSample))
        XCTAssertNil(PlatformAudioTimeline<Int64>.retainedSamples(count: 4, from: 7, start: .nan, end: unusedEnd(), timeAt: unusedSample))
        XCTAssertNil(PlatformAudioTimeline<Int64>.retainedSamples(count: 4, from: 8, start: 7, end: .infinity, timeAt: unusedSample))
        XCTAssertNil(PlatformAudioTimeline<Int64>.retainedSamples(count: 4, from: 8, start: 7, end: 8, timeAt: unusedSample))
        for invalidTime: Double? in [nil, .nan, .infinity] {
            XCTAssertNil(PlatformAudioTimeline<Int64>.retainedSamples(count: 4, from: 7.5, start: 7, end: 8) { _ in invalidTime })
        }
    }

    func testNormalizesMillisecondTimestampsWithoutAccumulatingDrift() {
        var timeline = PlatformAudioTimeline<Int64>()
        let sampleRate: Int32 = 44_100
        let samplesPerPacket = 1024
        let ticksPerSample: Int64 = 1000
        let ticksPerMillisecond = Int64(sampleRate)
        let start = 7000 * ticksPerMillisecond

        for index in 0..<32_768 {
            let expected = start + Int64(index) * Int64(samplesPerPacket) * ticksPerSample
            let input = (expected + ticksPerMillisecond / 2) / ticksPerMillisecond * ticksPerMillisecond
            let result = timeline.normalize(input, at: input, rate: Double(sampleRate), count: samplesPerPacket) { anchor, samples, rate in
                XCTAssertEqual(rate, sampleRate)
                let offset = anchor + samples * ticksPerSample - input
                return (offset, Double(offset) / (Double(rate) * 1000))
            } shifted: { offset in
                XCTAssertNotEqual(offset, 0)
                return input + offset
            }
            XCTAssertEqual(result, expected, "Packet \(index)")
        }
    }

    func testNormalizationRestartsAfterDiscontinuitiesAndInvalidPackets() {
        var timeline = PlatformAudioTimeline<Int64>()
        func normalize(_ timestamp: Int64, rate: Double = 1000, count: Int = 20, succeeds: Bool = true) -> Int64 {
            timeline.normalize(timestamp, at: timestamp, rate: rate, count: count) { anchor, samples, rate in
                let offset = anchor + samples * 1000 / Int64(rate) - timestamp
                return (offset, Double(offset) / 1000)
            } shifted: { offset in
                succeeds ? timestamp + offset : nil
            }
        }

        XCTAssertEqual(normalize(0), 0)
        XCTAssertEqual(normalize(20), 20)
        XCTAssertEqual(normalize(42), 40)
        XCTAssertEqual(normalize(58), 60)
        XCTAssertEqual(normalize(83), 83)
        XCTAssertEqual(normalize(104), 103)
        XCTAssertEqual(normalize(124, rate: 2000), 124)
        XCTAssertEqual(normalize(135, rate: 2000.0005), 134)
        XCTAssertEqual(normalize(144, rate: 2000, count: 0), 144)
        XCTAssertEqual(normalize(145, rate: 2000), 145)
        XCTAssertEqual(normalize(156, rate: 2000, succeeds: false), 156)
        XCTAssertEqual(normalize(167, rate: 2000), 166)
        XCTAssertEqual(normalize(175, rate: 2000.01), 175)
        XCTAssertEqual(normalize(177, rate: 2000), 177)
        XCTAssertEqual(normalize(188, rate: 2000), 187)
    }

    func testSampleCountOverflowRestartsAtTheInputTimestamp() throws {
        guard Int64(Int.max) == Int64.max else { throw XCTSkip("Int64 accumulation requires 64-bit Int for this fixture") }
        var timeline = PlatformAudioTimeline<Int64>()
        let unusedDelta: (Int64, Int64, Int32) -> (Int64, Double) = { _, _, _ in
            XCTFail("Unexpected delta calculation for the first packet")
            return (0, 0)
        }
        XCTAssertEqual(timeline.normalize(0, at: 0, rate: 1000, count: Int.max, delta: unusedDelta, shifted: { _ in nil }), 0)
        XCTAssertEqual(timeline.normalize(20, at: 20, rate: 1000, count: 1) { anchor, samples, _ in
            XCTAssertEqual(anchor, 0)
            XCTAssertEqual(samples, Int64.max)
            return (-1, -0.001)
        } shifted: { 20 + Int($0) }, 19)
        XCTAssertEqual(timeline.normalize(22, at: 22, rate: 1000, count: 1) { anchor, samples, _ in
            XCTAssertEqual(anchor, 20)
            XCTAssertEqual(samples, 1)
            return (0, 0)
        } shifted: { _ in
            XCTFail("Unexpected copy for a zero offset")
            return nil
        }, 22)
    }
}
