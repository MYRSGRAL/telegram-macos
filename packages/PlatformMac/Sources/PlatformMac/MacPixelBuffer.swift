import CoreVideo
import Foundation
import PlatformServices
import VideoToolbox

private func withPixelContext<Result>(_ buffer: CVPixelBuffer, _ layout: UInt32, _ flags: CVPixelBufferLockFlags = [], _ body: (CGContext, CGRect) -> Result?) -> Result? {
    guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    guard let data = CVPixelBufferGetBaseAddress(buffer),
          let context = CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: layout) else { return nil }
    return body(context, CGRect(x: 0, y: 0, width: width, height: height))
}

private let videoLayout = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

public extension PlatformImage {
    init?(videoFrame buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let image = withPixelContext(buffer, videoLayout, .readOnly, { context, _ in context.makeImage() }) else { return nil }
        self.init(image)
    }

    func fill(videoFrame buffer: CVPixelBuffer) -> Bool {
        guard let image = cgImage, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return false }
        return withPixelContext(buffer, videoLayout) { context, bounds in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
            return true
        } ?? false
    }

    var opaquePixelBuffer: CVPixelBuffer? {
        guard let image = cgImage else { return nil }
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: kCFBooleanTrue, kCVPixelBufferCGBitmapContextCompatibilityKey: kCFBooleanTrue] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height, kCVPixelFormatType_32ARGB, attributes, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        return withPixelContext(buffer, CGImageAlphaInfo.noneSkipFirst.rawValue) { context, bounds in
            context.clear(bounds)
            context.draw(image, in: bounds)
            return buffer
        }
    }
}

extension MacPlatform {
    public func makeVideoFrameFilter() -> PlatformVideoFrameFilter? { MacVideoFrameFilter(platform: self) }
}

private final class MacVideoFrameFilter: PlatformVideoFrameFilter {
    private struct Key: Hashable {
        let width: Int
        let height: Int
        let format: OSType
    }

    private struct Rows {
        let bytes: Int
        let count: Int
        let sourceStride: Int
        let targetStride: Int

        init?(from source: CVPixelBuffer, to target: CVPixelBuffer, plane: Int?, bytesPerPixel: Int) {
            let width: Int, height: Int, targetWidth: Int, targetHeight: Int
            let sourceStride: Int, targetStride: Int
            if let plane {
                width = CVPixelBufferGetWidthOfPlane(source, plane)
                height = CVPixelBufferGetHeightOfPlane(source, plane)
                targetWidth = CVPixelBufferGetWidthOfPlane(target, plane)
                targetHeight = CVPixelBufferGetHeightOfPlane(target, plane)
                sourceStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                targetStride = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
            } else {
                width = CVPixelBufferGetWidth(source)
                height = CVPixelBufferGetHeight(source)
                targetWidth = CVPixelBufferGetWidth(target)
                targetHeight = CVPixelBufferGetHeight(target)
                sourceStride = CVPixelBufferGetBytesPerRow(source)
                targetStride = CVPixelBufferGetBytesPerRow(target)
            }
            guard width > 0, height > 0, width == targetWidth, height == targetHeight,
                  width <= min(sourceStride, targetStride) / bytesPerPixel,
                  max(sourceStride, targetStride) <= Int.max / height else { return nil }
            self.bytes = width * bytesPerPixel
            self.count = height
            self.sourceStride = sourceStride
            self.targetStride = targetStride
        }

        func copy(from source: UnsafeRawPointer, to target: UnsafeMutableRawPointer) {
            if sourceStride == targetStride {
                memcpy(target, source, sourceStride * (count - 1) + bytes)
                return
            }
            for row in 0 ..< count {
                memcpy(target + row * targetStride, source + row * sourceStride, bytes)
            }
        }
    }

    private let platform: MacPlatform
    private var pools: [Key: CVPixelBufferPool] = [:]
    private var order: [Key] = []
    private var transfer: VTPixelTransferSession?

    init(platform: MacPlatform) { self.platform = platform }

    deinit {
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }

    func format(of source: AnyObject) -> PlatformVideoFilterFormat? {
        guard CFGetTypeID(source) == CVPixelBufferGetTypeID() else { return nil }
        let buffer = source as! CVPixelBuffer
        switch Self.chromaSampleBytes(CVPixelBufferGetPixelFormatType(buffer)) {
        case 1: return .biPlanar8(hdr: Self.isHighDynamicRange(buffer))
        case 2: return .biPlanar10
        default: return .other(hdr: Self.isHighDynamicRange(buffer))
        }
    }

    func copy(_ source: AnyObject, operation: PlatformVideoFilterOperation) -> AnyObject? {
        guard CFGetTypeID(source) == CVPixelBufferGetTypeID() else { return nil }
        let buffer = source as! CVPixelBuffer
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let sampleBytes = Self.chromaSampleBytes(format)
        let outputFormat: OSType
        switch operation {
        case .chroma8(let table):
            guard sampleBytes == 1, table.count == 256 else { return nil }
            outputFormat = format
        case .chroma10(let table):
            guard sampleBytes == 2, table.count == 65_536 else { return nil }
            outputFormat = format
        case .neutralChroma:
            guard sampleBytes > 0 else { return nil }
            outputFormat = format
        case .bgra:
            guard sampleBytes != 2, !Self.isHighDynamicRange(buffer) else { return nil }
            outputFormat = kCVPixelFormatType_32BGRA
        }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, let target = makeBuffer(width: width, height: height, format: outputFormat) else { return nil }
        if case .bgra = operation, format != kCVPixelFormatType_32BGRA {
            guard transferImage(from: buffer, to: target) else { return nil }
        } else {
            guard copyPixels(from: buffer, to: target, operation: operation, sampleBytes: sampleBytes) else { return nil }
            if case .chroma8(let table) = operation {
                guard platform.mapChroma8(from: buffer, to: target, table: table) else { return nil }
            }
        }
        CVBufferPropagateAttachments(buffer, target)
        return target
    }

    private static func chromaSampleBytes(_ format: OSType) -> Int {
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return 1
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return 2
        default: return 0
        }
    }

    private static func isHighDynamicRange(_ buffer: CVPixelBuffer) -> Bool {
        guard let transfer = CVBufferGetAttachment(buffer, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue() as? String else { return false }
        return transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) || transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
    }

    private func transferImage(from source: CVPixelBuffer, to target: CVPixelBuffer) -> Bool {
        if transfer == nil {
            var session: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session) == noErr else { return false }
            transfer = session
        }
        guard let transfer else { return false }
        return VTPixelTransferSessionTransferImage(transfer, from: source, to: target) == noErr
    }

    private func copyPixels(from source: CVPixelBuffer, to target: CVPixelBuffer, operation: PlatformVideoFilterOperation, sampleBytes: Int) -> Bool {
        guard CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(target),
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        if case .bgra = operation {
            guard !CVPixelBufferIsPlanar(source), !CVPixelBufferIsPlanar(target),
                  let rows = Rows(from: source, to: target, plane: nil, bytesPerPixel: 4),
                  let input = CVPixelBufferGetBaseAddress(source), let output = CVPixelBufferGetBaseAddress(target) else { return false }
            rows.copy(from: input, to: output)
            return true
        }
        guard CVPixelBufferGetPlaneCount(source) == 2, CVPixelBufferGetPlaneCount(target) == 2,
              let luma = Rows(from: source, to: target, plane: 0, bytesPerPixel: sampleBytes),
              let chroma = Rows(from: source, to: target, plane: 1, bytesPerPixel: sampleBytes * 2),
              let sourceLuma = CVPixelBufferGetBaseAddressOfPlane(source, 0), let targetLuma = CVPixelBufferGetBaseAddressOfPlane(target, 0) else { return false }
        luma.copy(from: sourceLuma, to: targetLuma)
        if case .chroma8 = operation { return true }
        guard let targetChroma = CVPixelBufferGetBaseAddressOfPlane(target, 1) else { return false }
        if case .chroma10(let table) = operation {
            guard let sourceChroma = CVPixelBufferGetBaseAddressOfPlane(source, 1),
                  chroma.sourceStride.isMultiple(of: 2), chroma.targetStride.isMultiple(of: 2),
                  Int(bitPattern: sourceChroma).isMultiple(of: 2), Int(bitPattern: targetChroma).isMultiple(of: 2) else { return false }
            for row in 0 ..< chroma.count {
                let input = (sourceChroma + row * chroma.sourceStride).assumingMemoryBound(to: UInt16.self)
                let output = (targetChroma + row * chroma.targetStride).assumingMemoryBound(to: UInt16.self)
                for index in 0 ..< chroma.bytes / 2 {
                    output[index] = table[Int(input[index])]
                }
            }
        } else if sampleBytes == 2 {
            var neutral: UInt32 = 0x80008000
            memset_pattern4(targetChroma, &neutral, chroma.targetStride * chroma.count)
        } else {
            memset(targetChroma, 0x80, chroma.targetStride * chroma.count)
        }
        return true
    }

    private func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        let key = Key(width: width, height: height, format: format)
        let pool: CVPixelBufferPool
        if let existing = pools[key] {
            pool = existing
        } else {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary, attributes as CFDictionary, &created) == kCVReturnSuccess, let created else { return nil }
            pools[key] = created
            order.append(key)
            if order.count > 2 { pools[order.removeFirst()] = nil }
            pool = created
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }
}
