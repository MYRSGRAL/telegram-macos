import Foundation
import LottieFrameStorage
import PlatformServices
import ColorPalette

public final class ContentFilterVideoFrames {
    private let lock = NSLock()
    private lazy var frameFilter = Platform.current.makeVideoFrameFilter()
    private var chromaTable: (saturation: Double, table: [UInt8])?
    private var wideChroma: LottieChroma?

    public init() {}

    public func filtered<Buffer: AnyObject>(_ source: Buffer, filter: ContentFilter) -> Buffer? {
        guard !filter.isIdentity else { return nil }
        lock.lock()
        defer { lock.unlock() }

        guard let frameFilter, let format = frameFilter.format(of: source) else { return nil }
        guard let operation = format.operation(
            saturation: filter.saturation,
            hasTint: filter.tint != nil,
            chroma8: { chromaLookup(filter.saturation) },
            chroma10: { wideChromaLookup(filter.saturation) }
        ), let target = frameFilter.copy(source, operation: operation) as? Buffer else { return nil }
        if case .bgra = operation, !filter.apply(toNative: target) {
            return nil
        }
        return target
    }

    private func chromaLookup(_ saturation: Double) -> [UInt8] {
        if let chromaTable, chromaTable.saturation == saturation {
            return chromaTable.table
        }
        let table = LottieChroma.byteTable(saturation: saturation)
        chromaTable = (saturation, table)
        return table
    }

    private func wideChromaLookup(_ saturation: Double) -> [UInt16] {
        if let wideChroma, wideChroma.saturation == saturation {
            return wideChroma.samples
        }
        let lookup = LottieChroma(saturation: saturation)
        wideChroma = lookup
        return lookup.samples
    }
}
