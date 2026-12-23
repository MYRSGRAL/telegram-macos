import CoreVideo
import PlatformMac
import PlatformServices
import XCTest

final class MacPixelBufferTests: XCTestCase {
    func testPixelBufferKeepsRowsAndColorsWithoutAlpha() throws {
        let colors: [[UInt8]] = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255], [0, 0, 0], [90, 168, 234]]
        let rgba = Data(colors.flatMap { $0 + [255] })
        let source = try XCTUnwrap(PlatformImage(width: 3, height: 2, pixels: PlatformPixels(premultipliedRGBA: rgba, colorSpace: .sRGB)))
        let buffer = try XCTUnwrap(source.opaquePixelBuffer)
        XCTAssertEqual([CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)], [3, 2])
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32ARGB)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        for (index, color) in colors.enumerated() {
            let start = index / 3 * CVPixelBufferGetBytesPerRow(buffer) + index % 3 * 4
            for channel in 0 ..< 3 {
                XCTAssertEqual(Int(bytes[start + 1 + channel]), Int(color[channel]), accuracy: 2, "\(index), \(channel)")
            }
        }
    }

    func testVideoFrameRoundTripKeepsPixelsOverBlack() throws {
        let rgba = Data([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 0] as [UInt8])
        let source = try XCTUnwrap(PlatformImage(width: 2, height: 2, pixels: PlatformPixels(premultipliedRGBA: rgba, colorSpace: .sRGB)))
        var frame: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &frame), kCVReturnSuccess)
        let buffer = try XCTUnwrap(frame)
        XCTAssertTrue(source.fill(videoFrame: buffer))
        let result = [UInt8](try XCTUnwrap(PlatformImage(videoFrame: buffer)?.pixels).premultipliedRGBA)
        for (index, value) in ([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 255] as [Int]).enumerated() {
            XCTAssertEqual(Int(result[index]), value, accuracy: 2, "\(index)")
        }
        let planar = try XCTUnwrap(source.opaquePixelBuffer)
        XCTAssertFalse(source.fill(videoFrame: planar))
        XCTAssertNil(PlatformImage(videoFrame: planar))
    }

    func testNeutralChromaPreservesLumaAndPropagatingAttachments() throws {
        let width = 18, height = 8
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey as String: 128] as CFDictionary
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attributes, &buffer), kCVReturnSuccess)
        let source = try XCTUnwrap(buffer)
        func fillLuma() throws {
            guard CVPixelBufferLockBaseAddress(source, []) == kCVReturnSuccess else { throw CocoaError(.fileWriteUnknown) }
            defer { CVPixelBufferUnlockBaseAddress(source, []) }
            let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(source, 0))
            memset(luma, 42, CVPixelBufferGetBytesPerRowOfPlane(source, 0) * height)
        }
        try fillLuma()
        let transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        CVBufferSetAttachment(source, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        let customKey = "test-filter-attachment" as CFString
        CVBufferSetAttachment(source, customKey, kCFBooleanTrue, .shouldNotPropagate)
        let filter = try XCTUnwrap(MacPlatform().makeVideoFrameFilter())
        XCTAssertNil(filter.format(of: NSObject()))
        XCTAssertNil(filter.copy(source, operation: .bgra))
        XCTAssertNil(filter.copy(source, operation: .chroma8([])))
        let native = try XCTUnwrap(filter.copy(source, operation: .neutralChroma))
        XCTAssertEqual(CFGetTypeID(native), CVPixelBufferGetTypeID())
        let target = native as! CVPixelBuffer
        XCTAssertFalse(target === source)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(target), format)
        XCTAssertEqual(CVBufferGetAttachment(target, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue() as? String, transfer as String)
        XCTAssertEqual(CVBufferGetAttachment(target, kCVImageBufferColorPrimariesKey, nil)?.takeUnretainedValue() as? String, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertNil(CVBufferGetAttachment(target, customKey, nil))
        guard CVPixelBufferLockBaseAddress(target, .readOnly) == kCVReturnSuccess else { throw CocoaError(.fileReadUnknown) }
        defer { CVPixelBufferUnlockBaseAddress(target, .readOnly) }
        for (plane, expected) in [(0, UInt8(42)), (1, UInt8(128))] {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(target, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
            for row in 0 ..< CVPixelBufferGetHeightOfPlane(target, plane) {
                XCTAssertTrue(Data(bytes: base + row * stride, count: width).allSatisfy { $0 == expected })
            }
        }
    }

    func testP010ChromaLookupPreservesLumaAndSource() throws {
        let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        guard CVPixelFormatDescriptionCreateWithPixelFormatType(nil, format) != nil else { throw XCTSkip("P010 unavailable") }
        let width = 18, height = 8, bytes = width * 2
        let source = try makeFrame(width: width, height: height, format: format)
        try withLockedFrame(source, flags: []) {
            for plane in 0 ..< 2 {
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(source, plane))
                let stride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                XCTAssertGreaterThan(stride, bytes)
                for row in 0 ..< CVPixelBufferGetHeightOfPlane(source, plane) {
                    memset(base + row * stride, 0xFE, stride)
                    for sample in 0 ..< width {
                        memset(base + row * stride + sample * 2, (row + sample).isMultiple(of: 2) ? 0x40 : 0xC0, 2)
                    }
                }
            }
        }
        let originalLuma = try planeRows(source, plane: 0)
        let originalChroma = try planeRows(source, plane: 1)
        let matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020
        CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        let filter = try XCTUnwrap(MacPlatform().makeVideoFrameFilter())
        var lookup = [UInt16](repeating: 0, count: 65_536)
        lookup[0x4040] = 0x8000
        lookup[0xC0C0] = 0x6000
        let target = try filteredBuffer(filter, source: source, operation: .chroma10(lookup))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(target), format)
        XCTAssertEqual([CVPixelBufferGetWidth(target), CVPixelBufferGetHeight(target)], [width, height])
        XCTAssertEqual(CVBufferGetAttachment(target, kCVImageBufferYCbCrMatrixKey, nil)?.takeUnretainedValue() as? String, matrix as String)
        let expected = (0 ..< height / 2).map { row in
            Data((0 ..< width).flatMap { sample -> [UInt8] in
                [0, (row + sample).isMultiple(of: 2) ? 0x80 : 0x60]
            })
        }
        XCTAssertEqual(try planeRows(target, plane: 0, bytes: bytes), originalLuma.map { Data($0.prefix(bytes)) })
        XCTAssertEqual(try planeRows(target, plane: 1, bytes: bytes), expected)
        XCTAssertEqual(try planeRows(source, plane: 0), originalLuma)
        XCTAssertEqual(try planeRows(source, plane: 1), originalChroma)
    }

    func testSDRNV12MapsChromaAndConvertsToBGRA() throws {
        let width = 18, height = 8
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let source = try makeFrame(width: width, height: height, format: format)
        try withLockedFrame(source, flags: []) {
            let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(source, 0))
            let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
            for row in 0 ..< height {
                memset(luma + row * lumaStride, row < height / 2 ? 40 : 200, lumaStride)
            }
            let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(source, 1))
            memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(source, 1) * (height / 2))
        }
        let transfer = kCVImageBufferTransferFunction_ITU_R_709_2
        CVBufferSetAttachment(source, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let filter = try XCTUnwrap(MacPlatform().makeVideoFrameFilter())
        let luma = try planeRows(source, plane: 0, bytes: width)
        let chroma = try planeRows(source, plane: 1, bytes: width)
        let mapped = try filteredBuffer(filter, source: source, operation: .chroma8([UInt8](repeating: 90, count: 256)))
        XCTAssertEqual(try planeRows(mapped, plane: 0, bytes: width), luma)
        XCTAssertEqual(try planeRows(mapped, plane: 1, bytes: width), Array(repeating: Data(repeating: 90, count: width), count: height / 2))
        let bgra = try filteredBuffer(filter, source: source, operation: .bgra)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(bgra), kCVPixelFormatType_32BGRA)
        XCTAssertEqual([CVPixelBufferGetWidth(bgra), CVPixelBufferGetHeight(bgra)], [width, height])
        XCTAssertEqual(CVBufferGetAttachment(bgra, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue() as? String, transfer as String)
        try withLockedFrame(bgra, flags: .readOnly) {
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(bgra))
            let stride = CVPixelBufferGetBytesPerRow(bgra)
            let dark = Data(bytes: pixels, count: 3)
            let bright = Data(bytes: pixels + (height - 1) * stride, count: 3)
            XCTAssertTrue(zip(dark, bright).allSatisfy { $0.0 < $0.1 })
        }
        XCTAssertEqual(try planeRows(source, plane: 0, bytes: width), luma)
        XCTAssertEqual(try planeRows(source, plane: 1, bytes: width), chroma)
    }

    private func makeFrame(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        let attributes = [
            kCVPixelBufferBytesPerRowAlignmentKey as String: 128,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ] as CFDictionary
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attributes, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func withLockedFrame<Result>(_ buffer: CVPixelBuffer, flags: CVPixelBufferLockFlags, _ body: () throws -> Result) throws -> Result {
        guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { throw CocoaError(.fileReadUnknown) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
        return try body()
    }

    private func planeRows(_ buffer: CVPixelBuffer, plane: Int, bytes: Int? = nil) throws -> [Data] {
        try withLockedFrame(buffer, flags: .readOnly) {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            return (0 ..< CVPixelBufferGetHeightOfPlane(buffer, plane)).map { row in
                Data(bytes: base + row * stride, count: bytes ?? stride)
            }
        }
    }

    private func filteredBuffer(_ filter: PlatformVideoFrameFilter, source: CVPixelBuffer, operation: PlatformVideoFilterOperation) throws -> CVPixelBuffer {
        let native = try XCTUnwrap(filter.copy(source, operation: operation))
        guard CFGetTypeID(native) == CVPixelBufferGetTypeID() else { throw CocoaError(.fileReadCorruptFile) }
        let buffer = native as! CVPixelBuffer
        XCTAssertFalse(buffer === source)
        return buffer
    }
}
