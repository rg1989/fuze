import AVFoundation

/// Save-time export for finished recordings: optional trim plus the audio
/// the user kept. Video is copied untouched (no re-encode); the kept audio
/// tracks are mixed down to ONE AAC track, because players and chat apps
/// play only a file's first audio track. Output container matches the
/// destination's extension.
enum VideoExporter {
    static func fileType(forPathExtension ext: String) -> AVFileType {
        ext.lowercased() == "mp4" ? .mp4 : .mov
    }

    /// Audio tracks a Save keeps, from the review toggles. Recordings carry
    /// computer sound as audio track 0 and the microphone as track 1 (see
    /// ScreenRecorder); in a one-track file the computer toggle is a plain
    /// "Sound" switch.
    static func keptAudioTracks(trackCount: Int, computer: Bool, microphone: Bool) -> [Int] {
        switch trackCount {
        case 0: return []
        case 1: return computer ? [0] : []
        default: return (computer ? [0] : []) + (microphone ? [1] : [])
        }
    }

    /// False when Save can leave the file exactly as it is.
    static func needsRewrite(trim: CMTimeRange?, trackCount: Int, kept: [Int]) -> Bool {
        trim != nil || trackCount > 1 || kept.count != trackCount
    }

    /// Writes `source` to `destination` (overwriting it), trimmed to `range`
    /// when given, with `audioTracks` (indices into the file's audio tracks)
    /// mixed into one track. Calls back on the main queue with success.
    static func export(source: URL, range: CMTimeRange?, audioTracks: [Int], to destination: URL,
                       completion: @escaping (Bool) -> Void) {
        Task {
            do {
                try await write(source: source, range: range, audioTracks: audioTracks, to: destination)
                DispatchQueue.main.async { completion(true) }
            } catch {
                Log.capture.error("video export failed: \(error.localizedDescription, privacy: .public)")
                try? FileManager.default.removeItem(at: destination)
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    /// Rewrites the movie at `url` IN PLACE: exports to a hidden sibling temp
    /// file, then atomically replaces `url`. The export can't write onto the
    /// file it is reading, hence the two-step.
    static func rewriteInPlace(url: URL, range: CMTimeRange?, audioTracks: [Int],
                               completion: @escaping (Bool) -> Void) {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".fuse-trim-\(UUID().uuidString).\(url.pathExtension)")
        export(source: url, range: range, audioTracks: audioTracks, to: tmp) { ok in
            guard ok else {
                completion(false)
                return
            }
            do {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
                completion(true)
            } catch {
                Log.capture.error("trim replace failed: \(error.localizedDescription, privacy: .public)")
                try? FileManager.default.removeItem(at: tmp)
                completion(false)
            }
        }
    }

    private static func write(source: URL, range: CMTimeRange?, audioTracks keep: [Int],
                              to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination,
                                       fileType: fileType(forPathExtension: destination.pathExtension))

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
        for track in videoTracks {
            let hint = try await track.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
            input.transform = try await track.load(.preferredTransform)
            pairs.append((AVAssetReaderTrackOutput(track: track, outputSettings: nil), input))
        }
        let chosen = keep.filter(audioTracks.indices.contains).map { audioTracks[$0] }
        if !chosen.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(audioTracks: chosen,
                                                  audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            pairs.append((mix, AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])))
        }
        for (output, input) in pairs {
            reader.add(output)
            writer.add(input)
        }
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: range?.start ?? .zero)

        // Video and audio must be fed side by side: the writer interleaves.
        let group = DispatchGroup()
        for (i, (output, input)) in pairs.enumerated() {
            group.enter()
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "com.rgv250cc.fuse.export.\(i)")) {
                while input.isReadyForMoreMediaData {
                    guard let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }
        await withCheckedContinuation { done in group.notify(queue: .global()) { done.resume() } }

        if writer.status == .failed {   // finishWriting on a failed writer raises
            reader.cancelReading()
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
