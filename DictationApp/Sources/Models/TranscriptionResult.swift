import Foundation

/// Response model for Groq Whisper API transcription endpoint
/// Matches the JSON response: { "text": "transcribed text...", "segments": [...] }
struct TranscriptionResult: Codable, Sendable {
    /// The transcribed text from the audio file
    let text: String
    /// Whisper's own confidence per segment; sent with `response_format=verbose_json`.
    let segments: [Segment]?

    struct Segment: Codable, Sendable {
        /// Closer to 0 is more confident; below about -0.5 the text is doubtful.
        let avgLogprob: Double?
        /// Closer to 1 means Whisper heard no speech here.
        let noSpeechProb: Double?

        enum CodingKeys: String, CodingKey {
            case avgLogprob = "avg_logprob"
            case noSpeechProb = "no_speech_prob"
        }
    }
}
