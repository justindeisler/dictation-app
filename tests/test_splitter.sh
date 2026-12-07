#!/bin/bash
# ─────────────────────────────────────────────────────────────
# Checks AudioSplitter: pause detection, cut points, FLAC pieces.
# Needs only the Swift compiler; no Xcode project, no network.
#
# Usage:
#   ./tests/test_splitter.sh
# ─────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/main.swift" <<'SWIFT'
import AVFoundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok    \(what)" : "  FAIL  \(what)")
    if !ok { failures += 1 }
}

let frameSeconds = AudioSplitter.frameSeconds
func frames(_ seconds: Double, _ level: Float) -> [Float] {
    Array(repeating: level, count: Int(seconds / frameSeconds))
}
func pieceLengths(_ levels: [Float]) -> (seconds: [Double], cuts: [Int]) {
    let cuts = AudioSplitter.cutPoints(levels: levels)
    let bounds = [0] + cuts + [levels.count]
    return (zip(bounds, bounds.dropFirst()).map { Double($1 - $0) * frameSeconds }, cuts)
}
let speech: Float = -20, silence: Float = -65

print("Pauses")
let talk = frames(20, speech) + frames(4, silence) + frames(12, speech) + frames(1, silence)
    + frames(12, speech) + frames(3, silence) + frames(25, speech) + frames(1, silence)
let ranges = AudioSplitter.speechRanges(levels: talk)
check(ranges.count == 3, "pauses of 4 s and 3 s are left out, the 1 s pause stays")
check(ranges.count == 3 && abs(Double(ranges[1].count) * frameSeconds - 25.6) < 0.1,
      "speech keeps 0.3 s of silence on each side")
check((ranges.last?.upperBound ?? talk.count) < talk.count, "trailing silence is trimmed")

print("Cuts")
let kept = ranges.flatMap { Array(talk[$0]) }
let (lengths, cuts) = pieceLengths(kept)
check(lengths.count == 3, "71 s of speech become 3 pieces")
check(lengths.allSatisfy { $0 <= AudioSplitter.maxPieceSeconds }, "no piece is longer than one Whisper window")
check(lengths.allSatisfy { $0 >= AudioSplitter.minPieceSeconds }, "no piece is shorter than the billing minimum")
check(cuts.allSatisfy { kept[$0] == silence }, "every cut lands in a pause")

var nonstop = frames(60, speech)
let dip = Int(25 / frameSeconds)
nonstop.replaceSubrange(dip..<dip + 17, with: frames(0.5, -40))
let (nonstopLengths, nonstopCuts) = pieceLengths(AudioSplitter.speechRanges(levels: nonstop).flatMap { Array(nonstop[$0]) })
check(nonstopCuts.first.map { nonstop[$0] == -40 } ?? false, "speech without pauses is cut at its quietest moment")
check(nonstopLengths.allSatisfy { $0 <= AudioSplitter.maxPieceSeconds && $0 >= AudioSplitter.minPieceSeconds },
      "and its pieces stay within the limits")

print("Edge cases")
check(AudioSplitter.speechRanges(levels: frames(30, -70)).isEmpty, "a silent recording holds no speech")
check(AudioSplitter.speechRanges(levels: []).isEmpty, "an empty recording holds no speech")
let short = frames(0.5, silence) + frames(6, speech) + frames(0.5, silence)
check(AudioSplitter.speechRanges(levels: short).count == 1 && AudioSplitter.cutPoints(levels: short).isEmpty,
      "a short dictation stays one piece")
let noisy = frames(40, -30) + frames(5, -38) + frames(40, -30)
check(AudioSplitter.speechRanges(levels: noisy) == [0..<noisy.count], "without clear silence nothing is removed")

print("Files")
let rate = 16_000.0
func tone(_ seconds: Double, _ amplitude: Float) -> [Float] {
    (0..<Int(seconds * rate)).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(rate)) }
}
let signal = tone(20, 0.2) + tone(4, 0.0002) + tone(20, 0.2) + tone(3, 0.0002) + tone(25, 0.2)
let source = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("source.m4a")
do {
    // Same settings as AudioRecorder.
    let file = try AVAudioFile(forWriting: source, settings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000
    ])
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(signal.count))!
    signal.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: signal.count) }
    buffer.frameLength = AVAudioFrameCount(signal.count)
    try file.write(from: buffer)
}
let pieces = try AudioSplitter.pieces(of: source)
check(pieces.count == 3, "a 72 s AAC recording with two long pauses becomes 3 pieces")
check(abs(pieces.reduce(0) { $0 + $1.seconds } - 66.2) < 0.5, "the pieces hold 66 s: the pauses are gone, the speech is not")
for piece in pieces {
    let file = try AVAudioFile(forReading: piece.url)
    check(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatFLAC
          && abs(Double(file.length) / rate - piece.seconds) < 0.05
          && piece.seconds <= AudioSplitter.maxPieceSeconds,
          "\(piece.url.pathExtension) piece of \(String(format: "%.1f", piece.seconds)) s reads back")
    try? FileManager.default.removeItem(at: piece.url)
}

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
SWIFT

swiftc -swift-version 6 -O "$REPO_ROOT/DictationApp/Sources/Services/AudioSplitter.swift" "$WORK/main.swift" -o "$WORK/test_splitter"
"$WORK/test_splitter" "$WORK"
