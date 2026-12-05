import AVFoundation
import ScreenCaptureKit

/// Screen + the Mac's own sound + the microphone to a .mov, via ScreenCaptureKit
/// (microphone capture is macOS 15+). Replaces `screencapture -v`, which can add
/// a microphone but never system audio. We write the file ourselves instead of
/// using SCRecordingOutput: that one mixes everything into a single audio track
/// (so the review window could not drop the voice) and never reported finishing.
///
/// File layout is the contract CaptureReview reads: audio track 0 = computer
/// sound, audio track 1 = microphone (present only with mic permission).
///
/// Threading: start/stop on main; sample callbacks and the writer on `queue`.
@available(macOS 15.0, *)
final class ScreenRecorder: NSObject, SCStreamDelegate, SCStreamOutput {
    private var stream: SCStream?
    private var stopRequested = false
    private var onFinish: (() -> Void)?

    private let queue = DispatchQueue(label: "com.rgv250cc.fuse.screen-recorder")
    private var writer: AVAssetWriter?                          // queue-only once capture runs
    private var inputs: [SCStreamOutputType: AVAssetWriterInput] = [:]
    private var sessionStarted = false

    /// `rect` is GLOBAL points, top-left origin (the `screencapture -R`
    /// space); the display holding its center is recorded. `onFinish` runs
    /// once, on main, after the file is closed (or nothing was written).
    func start(rect: CGRect, to url: URL, microphone: Bool, onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            DispatchQueue.main.async {
                self.begin(content: content, error: error, rect: rect, url: url, microphone: microphone)
            }
        }
    }

    func stop() {
        stopRequested = true
        guard let stream else { return }   // still starting: begin() sees stopRequested
        stream.stopCapture { _ in
            self.queue.async { self.finishWriting() }   // after the last sample callback
        }
    }

    private func begin(content: SCShareableContent?, error: Error?,
                       rect: CGRect, url: URL, microphone: Bool) {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard !stopRequested, let displays = content?.displays,
              let display = displays.first(where: { $0.frame.contains(center) }) ?? displays.first
        else { return fail(error) }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scale = CGFloat(SCShareableContent.info(for: filter).pointPixelScale)
        let source = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            .intersection(CGRect(origin: .zero, size: display.frame.size))
        // ponytail: H.264 caps out near 4096 px a side; a full 5K display would need HEVC.
        let width = Int(source.width * scale) & ~1    // the encoder wants even sizes
        let height = Int(source.height * scale) & ~1

        let config = SCStreamConfiguration()
        config.sourceRect = source
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true      // no Fuse UI sounds
        config.captureMicrophone = microphone

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            var inputs: [SCStreamOutputType: AVAssetWriterInput] = [
                .screen: AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                ]),
                .audio: Self.audioInput(),
            ]
            if microphone { inputs[.microphone] = Self.audioInput() }
            // Add order = track order: video, computer sound, microphone.
            for type: SCStreamOutputType in [.screen, .audio, .microphone] {
                guard let input = inputs[type] else { continue }
                input.expectsMediaDataInRealTime = true
                writer.add(input)
                try stream.addStreamOutput(self, type: type, sampleHandlerQueue: queue)
            }
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            self.writer = writer
            self.inputs = inputs
        } catch {
            return fail(error)
        }
        self.stream = stream
        stream.startCapture { error in
            DispatchQueue.main.async {
                if let error {
                    Log.capture.error("screen capture did not start: \(error.localizedDescription, privacy: .public)")
                    self.queue.async { self.finishWriting() }
                } else if self.stopRequested {   // Stop was pressed while starting
                    stream.stopCapture { _ in self.queue.async { self.finishWriting() } }
                }
            }
        }
    }

    private static func audioInput() -> AVAssetWriterInput {
        AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ])
    }

    // MARK: queue

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, let writer, let input = inputs[type] else { return }
        if type == .screen {
            // Idle/blank frames carry no pixels; only complete frames are video.
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                                as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
            else { return }
            if !sessionStarted {
                writer.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
                sessionStarted = true
            }
        }
        guard sessionStarted, input.isReadyForMoreMediaData else { return }
        input.append(sampleBuffer)
    }

    /// Stopped from outside, e.g. the menu-bar recording indicator: keep what we have.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.capture.error("screen capture stopped: \(error.localizedDescription, privacy: .public)")
        queue.async { self.finishWriting() }
    }

    private func finishWriting() {
        guard let writer else { return }   // already finished
        self.writer = nil
        guard sessionStarted, writer.status == .writing else {
            // No frame ever arrived (or the encoder failed): no usable file.
            if writer.status == .writing { writer.cancelWriting() }
            Log.capture.error("recording wrote nothing: \(String(describing: writer.error), privacy: .public)")
            return DispatchQueue.main.async { self.finish() }
        }
        inputs.values.forEach { $0.markAsFinished() }
        writer.finishWriting {
            if writer.status != .completed {
                Log.capture.error("recording file not finished: \(String(describing: writer.error), privacy: .public)")
            }
            DispatchQueue.main.async { self.finish() }
        }
    }

    // MARK: main

    private func fail(_ error: Error?) {
        if let error {
            Log.capture.error("screen recording failed: \(error.localizedDescription, privacy: .public)")
        }
        finish()
    }

    private func finish() {
        let done = onFinish
        onFinish = nil
        stream = nil
        done?()
    }
}
