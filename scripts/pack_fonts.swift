#!/usr/bin/env swift
// Packs each bundled font family's four weights into one LZMA-compressed
// .fontpack file for Apple On-Demand Resources.
//
// Compressing all four weights in a single stream deduplicates shared OpenType
// tables (GPOS, cmap, hmtx, name) across weights, shrinking the 20 TTFs from
// ~1.40 MB raw to ~437 KB total across the five ODR packs.
//
// Container format before NSData.compressed(using: .lzma):
//   [4 bytes] ASCII magic "SSFP"
//   [1 byte]  format version (1)
//   [1 byte]  entry count (N)
//   N entries, each:
//     [2 bytes] big-endian UInt16 UTF-8 filename length (L)
//     [L bytes] UTF-8 filename (e.g. "Literata-Regular.ttf")
//     [4 bytes] big-endian UInt32 TTF byte length (S)
//     [S bytes] raw TTF bytes
//
// Usage (from the repository root):
//   swift scripts/pack_fonts.swift

import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("pack_fonts: " + message + "\n").utf8))
    exit(1)
}

let fontsDir = URL(fileURLWithPath: "SpokenShelf/Resources/Fonts", isDirectory: true)
let packsDir = URL(fileURLWithPath: "SpokenShelf/Resources/FontPacks", isDirectory: true)

let families: [(choice: String, prefix: String)] = [
    ("literata", "Literata"),
    ("atkinson", "AtkinsonHyperlegibleNext"),
    ("manrope", "Manrope"),
    ("jetBrainsMono", "JetBrainsMono"),
    ("iosevkaTerm", "IosevkaTerm"),
]
let weights = ["Regular", "Medium", "SemiBold", "Bold"]

do {
    try FileManager.default.createDirectory(at: packsDir, withIntermediateDirectories: true)
} catch {
    fail("could not create \(packsDir.path): \(error)")
}

var totalRaw = 0
var totalPacked = 0

for (choice, prefix) in families {
    var payload = Data("SSFP".utf8)
    payload.append(1) // format version
    payload.append(UInt8(weights.count))

    var familyRaw = 0
    for weight in weights {
        let filename = "\(prefix)-\(weight).ttf"
        let fileURL = fontsDir.appendingPathComponent(filename)
        let ttf: Data
        do {
            ttf = try Data(contentsOf: fileURL)
        } catch {
            fail("missing \(fileURL.path): \(error)")
        }
        let nameBytes = Data(filename.utf8)
        guard nameBytes.count <= Int(UInt16.max), ttf.count <= Int(UInt32.max) else {
            fail("\(filename) exceeds container limits")
        }
        var nameLen = UInt16(nameBytes.count).bigEndian
        var ttfLen = UInt32(ttf.count).bigEndian
        withUnsafeBytes(of: &nameLen) { payload.append(contentsOf: $0) }
        payload.append(nameBytes)
        withUnsafeBytes(of: &ttfLen) { payload.append(contentsOf: $0) }
        payload.append(ttf)
        familyRaw += ttf.count
    }

    let compressed: Data
    do {
        compressed = try (payload as NSData).compressed(using: .lzma) as Data
        let roundTrip = try (compressed as NSData).decompressed(using: .lzma) as Data
        guard roundTrip == payload else { fail("\(choice): LZMA round-trip mismatch") }
    } catch {
        fail("\(choice): LZMA compression failed: \(error)")
    }

    let outURL = packsDir.appendingPathComponent("\(choice).fontpack")
    do {
        try compressed.write(to: outURL, options: .atomic)
    } catch {
        fail("could not write \(outURL.path): \(error)")
    }

    totalRaw += familyRaw
    totalPacked += compressed.count
    let pct = 100.0 * (1.0 - Double(compressed.count) / Double(familyRaw))
    let label = choice.padding(toLength: 16, withPad: " ", startingAt: 0)
    print(label + String(format: "%7d B -> %7d B (-%.1f%%)", familyRaw, compressed.count, pct))
}

let totalPct = 100.0 * (1.0 - Double(totalPacked) / Double(totalRaw))
let totalLabel = "TOTAL".padding(toLength: 16, withPad: " ", startingAt: 0)
print(totalLabel + String(format: "%7d B -> %7d B (-%.1f%%)", totalRaw, totalPacked, totalPct))
