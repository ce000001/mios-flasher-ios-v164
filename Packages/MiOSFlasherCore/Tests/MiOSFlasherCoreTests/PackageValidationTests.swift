import XCTest
import Foundation
@testable import MiOSFlasherCore

final class PackageValidationTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> [UInt8] {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let url = base.appendingPathComponent("\(name).\(ext)")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("第三方固件/主题夹具未随仓库分发：\(name).\(ext)")
        }
        return [UInt8](try Data(contentsOf: url))
    }

    func testInflateAndFirmwareValidation() throws {
        let firmware = try fixture("mios-tft", "bin")
        XCTAssertEqual(firmware.count, 4_164_709)
        let info = try FirmwareValidator.validate(firmware)
        XCTAssertEqual(info.partitions.count, 4)
        XCTAssertEqual(info.versionLabel, "2.5.15")
        XCTAssertEqual(Hex.encode(info.md5), "7b841b58c3ca4641f42882ed63f3baef")
        let apPart = info.partitions.first { $0.name == "nuttx_ap.bin" }
        XCTAssertEqual(apPart?.size, 2_424_700)
        let xipPart = info.partitions.first { $0.name == "nuttx_a7_psram_xip.bin" }
        XCTAssertEqual(xipPart?.size, 4_698_116)
    }

    func testFirmwareRejectsBadVersionHeader() throws {
        var firmware = try fixture("mios-tft", "bin")
        firmware[23] = 0x0E // fwVer 0x0002050E
        XCTAssertThrowsError(try FirmwareValidator.validate(firmware))
    }

    func testFirmwareRejectsCorruptedPartition() throws {
        var firmware = try fixture("mios-tft", "bin")
        firmware[firmware.count / 2] ^= 0xFF
        XCTAssertThrowsError(try FirmwareValidator.validate(firmware))
    }

    func testThemePackageValidation() throws {
        let theme = try fixture("eva_system01", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "eva_system01")
        XCTAssertEqual(package.title, "EVA 战术蜂窝")
        XCTAssertEqual(package.totalBytes, 463_316)
        XCTAssertEqual(package.fullCrc32, 0x41B7_517F)
        XCTAssertEqual(package.slugBytes20.prefix(12), Array("eva_system01".utf8).prefix(12)[...])
        XCTAssertEqual(package.slugBytes20.count, 20)
    }


    func testXiaomiOSThemePackageValidation() throws {
        let theme = try fixture("xiaomi_os", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "xiaomi_os")
        XCTAssertEqual(package.title, "小米澎湃 OS · 光域")
        XCTAssertEqual(package.totalBytes, 892_132)
        XCTAssertEqual(package.fullCrc32, 0x1FA2_D37F)
    }

    func testBMWId8ThemePackageValidation() throws {
        let theme = try fixture("bmw_id8", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "bmw_id8")
        XCTAssertEqual(package.title, "BMW iDrive 8")
        XCTAssertEqual(package.totalBytes, 950_664)
        XCTAssertEqual(package.fullCrc32, 0xD1DD_E60E)
    }

    func testKTMThemePackageValidation() throws {
        let theme = try fixture("ktm_track_big", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "ktm_track_big")
        XCTAssertEqual(package.totalBytes, 482_000)
        XCTAssertEqual(package.fullCrc32, 0x1227_00B0)
    }

    func testThemeRejectsTruncatedPayload() throws {
        var theme = try fixture("eva_system01", "ntm")
        theme.removeLast(16)
        XCTAssertThrowsError(try NtmPackage.validate(theme))
    }
}
