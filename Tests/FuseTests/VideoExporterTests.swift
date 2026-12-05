import AVFoundation
import XCTest
@testable import Fuse

final class VideoExporterTests: XCTestCase {
    func testFileTypeMapping() {
        XCTAssertEqual(VideoExporter.fileType(forPathExtension: "mp4"), .mp4)
        XCTAssertEqual(VideoExporter.fileType(forPathExtension: "MP4"), .mp4)
        XCTAssertEqual(VideoExporter.fileType(forPathExtension: "mov"), .mov)
        XCTAssertEqual(VideoExporter.fileType(forPathExtension: ""), .mov)
    }

    func testKeptAudioTracks() {
        // Two tracks: 0 = computer sound, 1 = microphone.
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 2, computer: true, microphone: true), [0, 1])
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 2, computer: false, microphone: true), [1])
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 2, computer: true, microphone: false), [0])
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 2, computer: false, microphone: false), [])
        // One track: the computer toggle is the only ("Sound") switch.
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 1, computer: true, microphone: false), [0])
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 1, computer: false, microphone: true), [])
        XCTAssertEqual(VideoExporter.keptAudioTracks(trackCount: 0, computer: true, microphone: true), [])
    }

    func testNeedsRewrite() {
        let trim = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
        XCTAssertFalse(VideoExporter.needsRewrite(trim: nil, trackCount: 0, kept: []))
        XCTAssertFalse(VideoExporter.needsRewrite(trim: nil, trackCount: 1, kept: [0]))
        XCTAssertTrue(VideoExporter.needsRewrite(trim: nil, trackCount: 1, kept: []))
        XCTAssertTrue(VideoExporter.needsRewrite(trim: nil, trackCount: 2, kept: [0, 1]))   // always mixed to one
        XCTAssertTrue(VideoExporter.needsRewrite(trim: trim, trackCount: 1, kept: [0]))
    }
}
