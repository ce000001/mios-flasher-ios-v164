import Foundation
import MiOSFlasherCore

// Machine-readable validator used by CI auto-sync.
// Usage: mios-validate <firmware.bin> [theme.ntm ...]
// Output lines (space separated key=value):
//   FW size=<n> md5=<hex> parts=<n> ver=<label>
//   PART name=<name> size=<n> md5=<hex>
//   THEME slug=<slug> total=<n> crc=<dec> flags=<n> title=<title>
// Exits non-zero on validation failure.

let args = Array(CommandLine.arguments.dropFirst())
guard let fwPath = args.first else {
    FileHandle.standardError.write(Data("usage: mios-validate <firmware.bin> [theme.ntm ...]\n".utf8))
    exit(2)
}

func fail(_ message: String) -> Never {
    print("ERR \(message)")
    exit(1)
}

do {
    let firmware = [UInt8](try Data(contentsOf: URL(fileURLWithPath: fwPath)))
    let info = try FirmwareValidator.validate(firmware)
    print("FW size=\(firmware.count) md5=\(Hex.encode(info.md5)) parts=\(info.partitions.count) ver=\(info.versionLabel)")
    for part in info.partitions {
        print("PART name=\(part.name) size=\(part.size) md5=\(Hex.encode(part.md5))")
    }
} catch {
    fail("firmware \(fwPath): \(error)")
}

for path in args.dropFirst() {
    do {
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        let pkg = try NtmPackage.validate(bytes)
        let title = pkg.title.replacingOccurrences(of: " ", with: "_")
        print("THEME slug=\(pkg.slug) total=\(pkg.totalBytes) crc=\(pkg.fullCrc32) flags=\(pkg.flags) title=\(title)")
    } catch {
        fail("theme \(path): \(error)")
    }
}
