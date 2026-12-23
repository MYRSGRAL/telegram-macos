public protocol PlatformVideoFrameFilter: AnyObject {
    func format(of source: AnyObject) -> PlatformVideoFilterFormat?
    func copy(_ source: AnyObject, operation: PlatformVideoFilterOperation) -> AnyObject?
}

public enum PlatformVideoFilterFormat {
    case biPlanar8(hdr: Bool)
    case biPlanar10
    case other(hdr: Bool)

    public func operation(
        saturation: Double,
        hasTint: Bool,
        chroma8: () -> [UInt8],
        chroma10: () -> [UInt16]
    ) -> PlatformVideoFilterOperation? {
        guard saturation < 1 || hasTint else { return nil }
        switch (self, hasTint) {
        case (.biPlanar8, false):
            return saturation > 0 ? .chroma8(chroma8()) : .neutralChroma
        case (.biPlanar10, false):
            return saturation > 0 ? .chroma10(chroma10()) : .neutralChroma
        case (.biPlanar8(hdr: false), true), (.other(hdr: false), _):
            return .bgra
        case (.biPlanar8(hdr: true), true), (.biPlanar10, true), (.other(hdr: true), _):
            return nil
        }
    }
}

public enum PlatformVideoFilterOperation: Equatable {
    case chroma8([UInt8])
    case chroma10([UInt16])
    case neutralChroma
    case bgra
}
