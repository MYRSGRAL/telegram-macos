import CoreMedia

public struct MacSampleTiming {
    private let sample: CMSampleBuffer
    public let start: CMTime
    public let count: Int

    public init(_ sample: CMSampleBuffer) {
        self.sample = sample
        start = CMSampleBufferGetPresentationTimeStamp(sample)
        count = CMSampleBufferGetNumSamples(sample)
    }

    public var end: Double { CMTimeAdd(start, CMSampleBufferGetDuration(sample)).seconds }

    public var sampleRate: Double? {
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        return CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mSampleRate
    }

    public func time(at index: Int) -> Double? {
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == noErr else { return nil }
        return timing.presentationTimeStamp.seconds
    }

    public func keeping(_ range: Range<Int>) -> CMSampleBuffer? {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count else { return nil }
        if range.count == count { return sample }
        var result: CMSampleBuffer?
        let selection = CFRange(location: range.lowerBound, length: range.count)
        guard CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sample, sampleRange: selection, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }

    public func correction(from anchor: CMTime, frames: Int64, rate: Int32) -> (offset: CMTime, seconds: Double) {
        let expected = CMTimeAdd(anchor, CMTime(value: frames, timescale: rate))
        let offset = CMTimeSubtract(expected, start)
        return (offset, offset.seconds)
    }

    public func shifted(by seconds: Double) -> CMSampleBuffer? {
        shifted(by: CMTimeMakeWithSeconds(seconds, preferredTimescale: start.timescale))
    }

    public func shifted(by offset: CMTime) -> CMSampleBuffer? {
        var entries = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &entries) == noErr,
              entries > 0, entries <= count else { return nil }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: entries)
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: entries, arrayToFill: &timings, entriesNeededOut: nil) == noErr else { return nil }
        for index in timings.indices {
            timings[index].decodeTimeStamp = CMTimeAdd(timings[index].decodeTimeStamp, offset)
            timings[index].presentationTimeStamp = CMTimeAdd(timings[index].presentationTimeStamp, offset)
        }
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: entries, sampleTimingArray: &timings, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }
}
