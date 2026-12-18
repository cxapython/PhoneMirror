import AVFoundation
import XCTest
@testable import MirrorCore

final class MirrorMovieAudioTests: XCTestCase {
    func testNoPreRollAndBoundedBacklog() throws {
        let tap = MirrorMovieAudio()
        tap.offer(Data(repeating: 7, count: 4))
        tap.begin()
        XCTAssertTrue(tap.drain().bytes.isEmpty)
        tap.offer(Data(repeating: 4, count: 96_000))
        let packet = Data([1, 2, 3, 4])
        tap.offer(packet)
        XCTAssertEqual(tap.drain(stop: true).bytes, packet)
        tap.offer(packet)
        XCTAssertTrue(tap.drain().bytes.isEmpty)
    }

    func testUnavailableAudioStillSavesPlayableVideo() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 160, kCVPixelFormatType_32BGRA, nil, &pixels)
        let frame = try XCTUnwrap(pixels)
        let movie = try MirrorMovie(destination: url, first: frame, audio: MirrorMovieAudio())
        try await movie.append(frame, elapsed: 0)
        try await movie.finish(elapsed: 0.4)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    func testRecordedMOVContainsDecodableSynchronizedStereoAudio() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 160, kCVPixelFormatType_32BGRA, nil, &pixels)
        let frame = try XCTUnwrap(pixels)
        let tap = MirrorMovieAudio()
        let movie = try MirrorMovie(destination: url, first: frame, audio: tap)
        try await movie.append(frame, elapsed: 0)
        var tone = Data()
        for i in 0..<1920 {
            let sample = Int16(12_000 * sin(Double(i) * .pi / 24))
            withUnsafeBytes(of: sample.littleEndian) { tone.append(contentsOf: $0); tone.append(contentsOf: $0) }
        }
        // Exercise both the raw Android path and the USB sample-buffer path.
        tap.offer(try MirrorMovieAudio.sample(tone, at: .zero))
        try await movie.append(frame, elapsed: 0.04)
        for n in 2...25 {
            let elapsed = Double(n) * 0.04
            tap.offer(tone, at: movie.start + elapsed)
            try await movie.append(frame, elapsed: elapsed)
            try await Task.sleep(for: .milliseconds(4))
        }
        try await movie.finish(elapsed: 1.04)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let range = try await track.load(.timeRange)
        XCTAssertEqual(range.duration.seconds, 1.04, accuracy: 0.045)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(video.count, 1)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var heard = false
        while let sample = output.copyNextSampleBuffer() {
            tap.begin()
            tap.offer(sample)
            let data = tap.drain(stop: true).bytes
            if data.withUnsafeBytes({ $0.bindMemory(to: Int16.self).contains(where: { $0 > 5000 }) }) { heard = true }
        }
        XCTAssertTrue(heard)
        XCTAssertEqual(reader.status, .completed)
    }
}
