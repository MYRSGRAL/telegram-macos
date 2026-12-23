public struct PlatformAudioTimeline<Time> {
    private var anchor: (timestamp: Time, rate: Int32, next: Int64)?

    public init() {}

    public static func retainedSamples(count: Int, from minimum: Double?, start: Double, end: @autoclosure () -> Double, timeAt: (Int) -> Double?) -> Range<Int>? {
        guard count > 0 else { return nil }
        guard let minimum else { return 0 ..< count }
        guard minimum.isFinite, start.isFinite else { return nil }
        guard start < minimum else { return 0 ..< count }
        let limit = end()
        guard limit.isFinite, minimum < limit else { return nil }
        var lower = 1, upper = count
        while lower < upper {
            let index = lower + (upper - lower) / 2
            guard let time = timeAt(index), time.isFinite else { return nil }
            if time < minimum { lower = index + 1 } else { upper = index }
        }
        return lower < count ? lower ..< count : nil
    }

    public mutating func normalize<Packet>(_ packet: Packet, at timestamp: Time, rate: Double, count: Int,
                                          delta: (Time, Int64, Int32) -> (offset: Time, seconds: Double),
                                          shifted: (Time) -> Packet?) -> Packet {
        let rounded = rate.rounded()
        guard count > 0, let scale = Int32(exactly: rounded), scale > 0, abs(rate - rounded) < 0.001 else {
            anchor = nil
            return packet
        }
        let previous = anchor
        anchor = (timestamp, scale, Int64(count))
        guard let previous, previous.rate == scale else { return packet }
        let correction = delta(previous.timestamp, previous.next, scale)
        guard abs(correction.seconds) <= 0.002 else { return packet }
        let result: Packet
        if correction.seconds == 0 {
            result = packet
        } else if let adjusted = shifted(correction.offset) {
            result = adjusted
        } else {
            return packet
        }
        let (next, overflow) = previous.next.addingReportingOverflow(Int64(count))
        if !overflow { anchor = (previous.timestamp, scale, next) }
        return result
    }
}
