import AVFoundation

/// Cuts a recording into pieces that Whisper transcribes in a single pass.
///
/// Whisper reads audio in 30 s windows. In a longer file a pause can make it skip the rest of a
/// window or invent text. So every piece stays under one window, long silences are left out, and
/// cuts land on the quietest moment.
enum AudioSplitter {
    struct Piece: Sendable {
        let url: URL
        let seconds: TimeInterval
    }

    static let frameSeconds = 0.03
    /// Whisper's window is 30 s.
    static let maxPieceSeconds = 28.0
    /// Groq bills at least 10 s per request, so shorter pieces cost extra.
    static let minPieceSeconds = 10.0
    /// Silences at least this long are left out.
    static let gapSeconds = 2.0
    /// Silence kept around speech, so word edges survive.
    static let paddingSeconds = 0.3
    /// A recording whose loud parts stay below this (dBFS) holds no speech: muted or dead microphone.
    static let deadMicrophoneLevel: Float = -55

    // MARK: - Audio

    /// Writes the speech in `url` as FLAC pieces into the temp directory, in order.
    /// Empty when the recording holds no speech. The caller deletes the pieces.
    static func pieces(of url: URL) throws -> [Piece] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        let frame = Int(format.sampleRate * frameSeconds)

        let levels: [Float] = stride(from: 0, through: samples.count - frame, by: frame).map { start in
            var sum: Float = 0
            for sample in samples[start..<start + frame] { sum += sample * sample }
            return 20 * log10((sum / Float(frame)).squareRoot() + 1e-7)
        }

        var kept: [Float] = []
        var keptLevels: [Float] = []
        for range in speechRanges(levels: levels) {
            kept.append(contentsOf: samples[range.lowerBound * frame..<range.upperBound * frame])
            keptLevels.append(contentsOf: levels[range])
        }
        guard !kept.isEmpty else { return [] }

        let bounds = [0] + cutPoints(levels: keptLevels) + [keptLevels.count]
        let stem = "piece-\(UUID().uuidString)"
        return try zip(bounds, bounds.dropFirst()).enumerated().map { index, bound in
            let pieceURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(stem)-\(index).flac")
            let pieceSamples = kept[bound.0 * frame..<bound.1 * frame]
            try write(pieceSamples, sampleRate: format.sampleRate, to: pieceURL)
            return Piece(url: pieceURL, seconds: Double(pieceSamples.count) / format.sampleRate)
        }
    }

    /// FLAC is lossless and about half the size of WAV; Groq recommends it for uploads.
    private static func write(_ samples: ArraySlice<Float>, sampleRate: Double, to url: URL) throws {
        // 16-bit samples in, so the FLAC is 16-bit: from float input it would be 24-bit and larger than WAV.
        let file = try AVAudioFile(
            forWriting: url,
            settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1],
            commonFormat: .pcmFormatInt16,
            interleaved: false
        )
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData?[0] else {
            throw CocoaError(.fileWriteUnknown)
        }
        for (offset, sample) in samples.enumerated() {
            channel[offset] = Int16(max(-1, min(1, sample)) * 32767)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        try file.write(from: buffer)
    }

    // MARK: - Pure logic (checked by tests/test_splitter.sh)

    /// Level in dB below which a frame is silence, relative to this recording's own noise floor.
    /// Nil when floor and speech are too close to tell apart: then nothing counts as silence.
    static func silenceThreshold(levels: [Float]) -> Float? {
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 20]
        let range = sorted[sorted.count * 19 / 20] - floor
        guard range >= 20 else { return nil }
        return floor + min(12, max(6, range / 4))
    }

    /// Frame ranges that hold speech, padded. Silences of `gapSeconds` or more between them are left out.
    static func speechRanges(levels: [Float]) -> [Range<Int>] {
        guard !levels.isEmpty else { return [] }
        guard levels.sorted()[levels.count * 19 / 20] >= deadMicrophoneLevel else { return [] }
        guard let threshold = silenceThreshold(levels: levels) else { return [0..<levels.count] }

        let gap = Int(gapSeconds / frameSeconds)
        let padding = Int(paddingSeconds / frameSeconds)
        var ranges: [Range<Int>] = []
        var start: Int?
        var last = 0
        for (index, level) in levels.enumerated() where level >= threshold {
            if let open = start, index - last > gap {
                ranges.append(open..<last + 1)
                start = index
            } else if start == nil {
                start = index
            }
            last = index
        }
        if let open = start { ranges.append(open..<last + 1) }

        return ranges
            .filter { $0.count >= 3 }   // shorter than 90 ms is a click, not a word
            .map { max(0, $0.lowerBound - padding)..<min(levels.count, $0.upperBound + padding) }
    }

    /// Where to cut `levels` (long silences already left out) so that every piece is at most
    /// `maxPieceSeconds` and none is shorter than `minPieceSeconds`.
    static func cutPoints(levels: [Float]) -> [Int] {
        let maxFrames = Int(maxPieceSeconds / frameSeconds)
        let minFrames = Int(minPieceSeconds / frameSeconds)
        let window = 10   // 300 ms
        var cuts: [Int] = []
        var position = 0
        while levels.count - position > maxFrames {
            let low = position + maxFrames / 2
            var high = min(position + maxFrames, levels.count - minFrames)
            if high <= low { high = position + maxFrames }

            var best = low
            var quietest = Float.infinity
            for index in low...(high - window) {
                let level = levels[index..<index + window].reduce(0, +) / Float(window)
                if level <= quietest {   // "<=" takes the later of equally quiet moments: fewer pieces
                    best = index
                    quietest = level
                }
            }
            position = best + window / 2
            cuts.append(position)
        }
        return cuts
    }
}
