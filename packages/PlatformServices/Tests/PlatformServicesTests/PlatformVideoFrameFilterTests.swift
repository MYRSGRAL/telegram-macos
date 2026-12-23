import PlatformServices
import XCTest

final class PlatformVideoFrameFilterTests: XCTestCase {
    func testHeadlessHasNoFrameFilter() {
        XCTAssertNil(Platform.headless().makeVideoFrameFilter())
    }

    func testIdentityNeedsNoOperation() {
        let formats: [PlatformVideoFilterFormat] = [.biPlanar8(hdr: false), .biPlanar8(hdr: true), .biPlanar10, .other(hdr: false), .other(hdr: true)]
        for format in formats {
            XCTAssertNil(operation(format, saturation: 1))
        }
    }

    func testUntintedBiplanarFramesUseChromaEvenWithHDR() {
        XCTAssertEqual(.chroma8([128]), operation(.biPlanar8(hdr: false), chroma8: { [128] }))
        XCTAssertEqual(.chroma8([128]), operation(.biPlanar8(hdr: true), chroma8: { [128] }))
        XCTAssertEqual(.chroma10([0x8000]), operation(.biPlanar10, chroma10: { [0x8000] }))
    }

    func testZeroSaturationUsesNeutralChromaForBiplanarFrames() {
        XCTAssertEqual(.neutralChroma, operation(.biPlanar8(hdr: false), saturation: 0))
        XCTAssertEqual(.neutralChroma, operation(.biPlanar8(hdr: true), saturation: 0))
        XCTAssertEqual(.neutralChroma, operation(.biPlanar10, saturation: 0))
    }

    func testHDRSkipsBGRAEvenWhenTinted() {
        XCTAssertNil(operation(.biPlanar8(hdr: true), saturation: 0, hasTint: true))
        XCTAssertNil(operation(.biPlanar10, saturation: 0, hasTint: true))
        XCTAssertNil(operation(.other(hdr: true)))
        XCTAssertNil(operation(.other(hdr: true), hasTint: true))
    }

    func testSDRUsesBGRAForTintOrOtherFormats() {
        XCTAssertEqual(.bgra, operation(.biPlanar8(hdr: false), saturation: 0, hasTint: true))
        XCTAssertEqual(.bgra, operation(.biPlanar8(hdr: false), saturation: 1, hasTint: true))
        XCTAssertEqual(.bgra, operation(.other(hdr: false), saturation: 0))
        XCTAssertEqual(.bgra, operation(.other(hdr: false), saturation: 1, hasTint: true))
    }

    private func operation(
        _ format: PlatformVideoFilterFormat,
        saturation: Double = 0.5,
        hasTint: Bool = false,
        chroma8: () -> [UInt8] = {
            XCTFail("Неожиданный запрос 8-битной таблицы")
            return []
        },
        chroma10: () -> [UInt16] = {
            XCTFail("Неожиданный запрос 10-битной таблицы")
            return []
        }
    ) -> PlatformVideoFilterOperation? {
        format.operation(saturation: saturation, hasTint: hasTint, chroma8: chroma8, chroma10: chroma10)
    }
}
