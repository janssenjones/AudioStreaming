//
//  OggHeaderScanner.swift
//  AudioStreaming
//

import Foundation

/// Finds where the codec header pages of an Ogg stream end.
///
/// Seeking re-primes the decoder with these pages and then continues from a byte
/// offset in the middle of the stream. Both Ogg Vorbis and Ogg Opus require the
/// first audio packet to start on a fresh page, and every page that holds only
/// header data carries a granule position of 0 (or -1 when no packet ends on the
/// page, as happens when a large comment header, e.g. cover art, spans pages).
/// The first page with any other granule position is therefore the first audio
/// page, and everything before it is the header.
enum OggHeaderScanner {
    /// The granule position of a page on which no packet ends.
    private static let noPacketEnds: UInt64 = .max

    enum Result: Equatable {
        /// More bytes are needed to find the first audio page.
        case needMoreData
        /// The header occupies the first `length` bytes.
        case headerLength(Int)
        /// The data isn't a sequence of Ogg pages from the start of a stream.
        case invalid
    }

    /// Scans `data`, which must start at byte 0 of the stream.
    static func scan(_ data: Data) -> Result {
        data.withUnsafeBytes { raw -> Result in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            var headerPages = 0
            while true {
                // Fixed page header: "OggS", version, type, granule (8), serial (4),
                // sequence (4), CRC (4), segment count (1) = 27 bytes.
                guard bytes.count - offset >= 27 else { return .needMoreData }
                guard bytes[offset] == 0x4F, bytes[offset + 1] == 0x67,
                      bytes[offset + 2] == 0x67, bytes[offset + 3] == 0x53 else {
                    return .invalid
                }
                var granule: UInt64 = 0
                for i in 0..<8 {
                    granule |= UInt64(bytes[offset + 6 + i]) << (8 * UInt64(i))
                }
                let segmentCount = Int(bytes[offset + 26])
                guard bytes.count - offset >= 27 + segmentCount else { return .needMoreData }
                var bodyLength = 0
                for i in 0..<segmentCount {
                    bodyLength += Int(bytes[offset + 27 + i])
                }
                if granule != 0, granule != noPacketEnds {
                    // First audio page. A stream must have at least one header page.
                    return headerPages > 0 ? .headerLength(offset) : .invalid
                }
                let pageLength = 27 + segmentCount + bodyLength
                guard bytes.count - offset >= pageLength else { return .needMoreData }
                offset += pageLength
                headerPages += 1
            }
        }
    }
}
