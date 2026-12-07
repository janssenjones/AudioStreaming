//
//  OggSeekTests.swift
//  AudioStreamingTests
//

import AudioCodecs
import XCTest
@testable import AudioStreaming

/// Covers the two pieces `OggStreamProcessor.processSeek()` relies on:
///
/// 1. `OggHeaderScanner` finds where the codec header pages end.
/// 2. Both C bridges decode when given those header pages followed by bytes
///    from the middle of the stream, i.e. starting mid-page. libogg resyncs on
///    the next capture pattern, the same way it does when an Icecast server
///    sends the headers and then joins a live stream.
final class OggSeekTests: XCTestCase {
    private let capacity = 2 * 1024 * 1024

    private func fixture(_ name: String, _ ext: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "ogg-fixtures/\(name)", withExtension: ext),
            "missing fixture \(name).\(ext)"
        )
        return try Data(contentsOf: url)
    }

    private func headerLength(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        guard case let .headerLength(length) = OggHeaderScanner.scan(data) else {
            XCTFail("no header length for fixture", file: file, line: line)
            throw XCTSkip("no header length")
        }
        return length
    }

    private func granule(_ data: Data, at offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[data.startIndex + offset + 6 + $1]) << (8 * UInt64($1)) }
    }

    /// Header pages plus the data from `fraction` of the way into the audio.
    private func seekStream(_ data: Data, fraction: Double) throws -> (stream: Data, fullAudioBytes: Int) {
        let header = try headerLength(data)
        let audioBytes = data.count - header
        let offset = header + Int(Double(audioBytes) * fraction)
        return (data.prefix(header) + data.suffix(from: data.startIndex + offset), audioBytes)
    }

    // MARK: - OggHeaderScanner

    func testScannerFindsFirstAudioPageInOpus() throws {
        let data = try fixture("opus-tone-mono-48k", "opus")
        let length = try headerLength(data)
        XCTAssertGreaterThan(length, 0)
        XCTAssertEqual(data[length..<length + 4], Data("OggS".utf8))
        let audioGranule = granule(data, at: length)
        XCTAssertNotEqual(audioGranule, 0)
        XCTAssertNotEqual(audioGranule, .max)
    }

    func testScannerFindsFirstAudioPageInVorbis() throws {
        let data = try fixture("vorbis-tone-stereo-44k", "ogg")
        let length = try headerLength(data)
        XCTAssertEqual(data[length..<length + 4], Data("OggS".utf8))
        XCTAssertNotEqual(granule(data, at: length), 0)
    }

    func testScannerCoversCommentHeaderSpanningPages() throws {
        // The comment header in this fixture is larger than one page.
        let data = try fixture("opus-large-header", "opus")
        let length = try headerLength(data)
        XCTAssertGreaterThan(length, 16384)
    }

    func testScannerAsksForMoreDataUntilTheFirstAudioPageHeaderArrives() throws {
        let data = try fixture("opus-tone-mono-48k", "opus")
        let length = try headerLength(data)
        XCTAssertEqual(OggHeaderScanner.scan(data.prefix(length - 1)), .needMoreData)
        XCTAssertEqual(OggHeaderScanner.scan(data.prefix(length + 26)), .needMoreData)
        XCTAssertEqual(OggHeaderScanner.scan(data.prefix(length + 27)), .headerLength(length))
    }

    func testScannerRejectsNonOggData() {
        XCTAssertEqual(OggHeaderScanner.scan(Data(repeating: 0x41, count: 64)), .invalid)
    }

    // MARK: - Decoding after a seek

    func testOpusDecodesFromMidStreamAfterHeaderPages() throws {
        // This fixture holds one second per page (opusenc's default page delay):
        // header pages, then pages ending at 1.0 s and 2.0 s, then a short tail.
        // A cut a quarter of the way in lands inside the first audio page, so
        // decoding resumes at the next page boundary, 1.0 s in.
        let data = try fixture("opus-tone-stereo-48k", "opus")
        let full = try decodeOpus(data)
        let seeked = try decodeOpus(try seekStream(data, fraction: 0.25).stream)

        XCTAssertGreaterThan(seeked.frames, 0, "no audio after the seek")
        XCTAssertLessThan(seeked.frames, full.frames, "decoded from the start instead of the offset")
        XCTAssertEqual(Double(seeked.frames), Double(full.frames) / 2, accuracy: Double(full.frames) * 0.1,
                       "should resume at the next page boundary and decode to the end")
        XCTAssertGreaterThan(seeked.peak, full.peak * 0.5, "decoded silence")
    }

    func testVorbisDecodesFromMidStreamAfterHeaderPages() throws {
        let data = try fixture("vorbis-tone-stereo-44k", "ogg")
        let full = try decodeVorbis(data)
        let seeked = try decodeVorbis(try seekStream(data, fraction: 0.5).stream)

        XCTAssertGreaterThan(seeked.frames, 0, "no audio after the seek")
        XCTAssertLessThan(seeked.frames, full.frames, "decoded from the start instead of the offset")
        XCTAssertGreaterThan(seeked.peak, full.peak * 0.5, "decoded silence")
    }

    // MARK: - Bridge helpers

    private struct Decoded {
        var frames: Int
        var peak: Float
    }

    private func push(_ data: Data, _ pushFn: (UnsafePointer<UInt8>, Int) -> Void) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            pushFn(base, raw.count)
        }
    }

    /// Pushes everything, then opens and drains, like the cached-file path.
    private func decodeOpus(_ data: Data) throws -> Decoded {
        let stream = try XCTUnwrap(OFStreamCreate(capacity))
        defer { OFStreamDestroy(stream) }
        push(data) { OFStreamPush(stream, $0, $1) }
        OFStreamMarkEOF(stream)

        var file: OFFileRef?
        XCTAssertEqual(OFOpen(stream, &file), 0, "OFOpen failed")
        let of = try XCTUnwrap(file)
        defer { OFClear(of) }

        var info = OFStreamInfo()
        XCTAssertEqual(OFGetInfo(of, &info), 0)
        let channels = Int(info.channels)
        let block = 4096
        let scratch = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: block) }
        defer { scratch.forEach { $0.deallocate() } }

        var total = 0
        var peak: Float = 0
        var holes = 0
        while total < 48000 * 60 {
            var pointers: [UnsafeMutablePointer<Float>?] = scratch.map { $0 }
            let got = pointers.withUnsafeMutableBufferPointer { buf -> Int in
                Int(OFReadFloatDeinterleaved(of, buf.baseAddress!, Int32(block), Int32(channels)))
            }
            if got == 0 { break }
            if got < 0 {
                // OP_HOLE once at the resync point is expected; anything more is a failure.
                holes += 1
                if holes > 2 { break }
                continue
            }
            for c in 0..<channels {
                for s in UnsafeBufferPointer(start: scratch[c], count: got) { peak = max(peak, abs(s)) }
            }
            total += got
        }
        return Decoded(frames: total, peak: peak)
    }

    private func decodeVorbis(_ data: Data) throws -> Decoded {
        let stream = try XCTUnwrap(VFStreamCreate(capacity))
        defer { VFStreamDestroy(stream) }
        push(data) { VFStreamPush(stream, $0, $1) }
        VFStreamMarkEOF(stream)

        var file: VFFileRef?
        XCTAssertEqual(VFOpen(stream, &file), 0, "VFOpen failed")
        let vf = try XCTUnwrap(file)
        defer { VFClear(vf) }

        var info = VFStreamInfo()
        XCTAssertEqual(VFGetInfo(vf, &info), 0)
        let channels = Int(info.channels)

        var total = 0
        var peak: Float = 0
        var holes = 0
        while total < 48000 * 60 {
            var pcm: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>?
            let got = Int(VFReadFloat(vf, &pcm, 4096))
            if got == 0 { break }
            if got < 0 {
                holes += 1
                if holes > 2 { break }
                continue
            }
            if let pcm {
                for c in 0..<channels {
                    if let ch = pcm[c] {
                        for s in UnsafeBufferPointer(start: ch, count: got) { peak = max(peak, abs(s)) }
                    }
                }
            }
            total += got
        }
        return Decoded(frames: total, peak: peak)
    }
}
