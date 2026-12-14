import Foundation
import AVFoundation
import CoreAudio
import os

/// Errors that can occur during audio recording
enum AudioRecorderError: LocalizedError {
    case invalidURL
    case failedToStart
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid recording file path"
        case .failedToStart:
            return "Failed to start audio recording"
        case .permissionDenied:
            return "Microphone permission denied"
        }
    }
}

private let logger = Logger(subsystem: "com.dictationapp.DictationApp", category: "AudioRecorder")

/// Records audio to m4a/AAC files compatible with Groq Whisper API (16kHz mono)
@MainActor
final class AudioRecorder: NSObject, AVAudioRecorderDelegate, AVCaptureFileOutputRecordingDelegate {
    static let shared = AudioRecorder()

    private var recorder: AVAudioRecorder?
    // Used instead of `recorder` to record from the Mac's own microphone: AVAudioRecorder only
    // follows the system input.
    // shortcut: a capture session loses the first 0.3 s of a recording, 0.6 s the first time
    // (AVAudioRecorder: none); write its buffers with an AVAssetWriter when dictations with a
    // headset start cut off.
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioFileOutput?
    private var recordingURL: URL?
    private(set) var isRecording: Bool = false
    /// True while stopRecording() is awaiting the AAC encoder's finalize delegate.
    /// Hotkey presses during this window are ignored to avoid overlapping recordings.
    private(set) var isFinalizing: Bool = false
    private var recordingError: Error?
    private var autoStopTask: Task<Void, Never>?

    /// Continuation resolved by either audioRecorderDidFinishRecording (success path)
    /// or audioRecorderEncodeErrorDidOccur (error path). Single-resume invariant
    /// enforced by nil-ing this property before calling resume() in resolveFinalization.
    private var finalizationContinuation: CheckedContinuation<Void, Never>?

    /// Maximum recording duration in seconds (10 min → ~2.3 MB at 32 kbps AAC, well under Groq's 25 MB limit)
    private let maxRecordingDuration: TimeInterval = 600

    /// Audio settings for Groq API compatibility: AAC/m4a, 16kHz, mono, 32kbps.
    /// Using compressed AAC instead of uncompressed PCM WAV reduces file sizes ~8x
    /// (2.3 MB vs 19.2 MB for a 10-minute recording), making long recordings reliable.
    /// Groq Whisper API fully supports m4a/AAC format.
    private let audioSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: 16000.0,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 32000  // 32 kbps — good quality for speech, tiny files
    ]

    private override init() {
        super.init()
    }

    /// The Mac's own microphone when the system input is a Bluetooth headset, nil otherwise.
    /// macOS makes AirPods the input while they play another device's audio, then refuses to
    /// take them over for a recording, and the recording gets only silence.
    private var microphoneInsteadOfBluetooth: AVCaptureDevice? {
        // Asked from Core Audio: the first AVCaptureDevice lookup would delay the first recording.
        var device = AudioDeviceID(0), transport = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        address.mSelector = kAudioDevicePropertyTransportType
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        guard [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport) else {
            return nil
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.first { UInt32(bitPattern: $0.transportType) == kAudioDeviceTransportTypeBuiltIn }
    }

    /// Starts recording from the given microphone; false leaves the system input to try.
    private func startCapture(from microphone: AVCaptureDevice, to url: URL) -> Bool {
        let session = AVCaptureSession()
        let output = AVCaptureAudioFileOutput()
        guard let input = try? AVCaptureDeviceInput(device: microphone),
              session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.addInput(input)
        session.addOutput(output)
        output.audioSettings = audioSettings  // after joining the session: set before, the sample rate is ignored
        session.startRunning()
        guard session.isRunning else { return false }
        logger.info("System input is a Bluetooth headset, recording from \(microphone.localizedName, privacy: .public)")
        output.startRecording(to: url, outputFileType: .m4a, recordingDelegate: self)
        self.session = session
        self.output = output
        return true
    }

    private func releaseMicrophone() {
        session?.stopRunning()
        recorder = nil
        session = nil
        output = nil
    }

    /// Start recording audio to a temporary file
    /// - Throws: AudioRecorderError if recording cannot start
    func startRecording() throws {
        // Re-entrancy guard: refuse if already recording OR still finalizing a prior recording.
        // Without the isFinalizing check, a hotkey press during the AAC flush window would
        // overwrite recordingURL and orphan the in-flight continuation.
        guard !isRecording, !isFinalizing else {
            logger.warning("startRecording called while busy (recording=\(self.isRecording), finalizing=\(self.isFinalizing)) — ignoring")
            return
        }

        recordingError = nil

        // Generate unique temp file path (m4a/AAC for compressed audio)
        let filename = "recording-\(UUID().uuidString).m4a"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        logger.info("Starting recording to \(tempURL.lastPathComponent, privacy: .public)")

        let usesCapture = microphoneInsteadOfBluetooth.map { startCapture(from: $0, to: tempURL) } ?? false
        if !usesCapture {
            // Initialize recorder with settings
            do {
                recorder = try AVAudioRecorder(url: tempURL, settings: audioSettings)
            } catch {
                logger.error("Failed to create AVAudioRecorder: \(error.localizedDescription, privacy: .public)")
                throw AudioRecorderError.invalidURL
            }

            guard let recorder = recorder else {
                throw AudioRecorderError.failedToStart
            }

            recorder.delegate = self
            recorder.isMeteringEnabled = true  // feeds the recording pill's waveform

            // Prepare and start recording
            recorder.prepareToRecord()

            guard recorder.record() else {
                logger.error("AVAudioRecorder.record() returned false")
                throw AudioRecorderError.failedToStart
            }
        }

        recordingURL = tempURL
        isRecording = true
        logger.info("Recording started successfully")

        // Start auto-stop safety timer
        autoStopTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(self?.maxRecordingDuration ?? 600) * 1_000_000_000)
            } catch {
                return  // Task was cancelled (normal stop)
            }
            guard let self = self, self.isRecording else { return }
            logger.warning("Auto-stopping recording at \(self.maxRecordingDuration)s limit")
            if let url = await self.stopRecording() {
                NotificationCenter.default.post(
                    name: .recordingDidAutoStop,
                    object: url
                )
            }
        }
    }

    /// Stop recording and return the URL of the finalized file.
    ///
    /// Awaits the AVAudioRecorderDelegate's finish callback to guarantee the AAC encoder
    /// has flushed all pending frames before returning. Returning the URL before flush
    /// completes was the root cause of failed transcriptions for longer recordings.
    ///
    /// - Returns: URL to the fully-finalized recording, or nil on error / no active recording.
    func stopRecording() async -> URL? {
        guard isRecording else {
            logger.warning("stopRecording called but not recording")
            return nil
        }

        // Flip state flags BEFORE awaiting so re-entrant calls are rejected.
        isRecording = false
        isFinalizing = true
        autoStopTask?.cancel()
        autoStopTask = nil

        // Short-circuit if encoder reported an error mid-recording.
        if let captureError = recordingError {
            logger.error("Capture error before stop: \(captureError.localizedDescription, privacy: .public)")
            recorder?.stop()                 // still flush; ignore the result
            isFinalizing = false
            releaseMicrophone()
            return nil
        }

        // Suspend until the delegate fires. resolveFinalization() enforces single-resume,
        // so whichever of {success delegate, error delegate, 5s timeout watchdog} wins first
        // resumes the continuation; later callers are no-ops.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.finalizationContinuation = cont
            recorder?.stop()                        // delegate fires AFTER frames flushed
            output?.stopRecording()                 // likewise, after the file is written
            // Safety net: rare AVAudioRecorder corner case where the finish delegate never fires,
            // and a capture that already ended by itself with a complete file (microphone unplugged).
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self.resolveFinalization(success: false)
            }
        }

        isFinalizing = false
        releaseMicrophone()

        // Verify the finalized file is present and non-trivial.
        guard let url = recordingURL,
              FileManager.default.fileExists(atPath: url.path) else {
            logger.error("Recording file missing after finalization")
            return nil
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = attrs[.size] as? Int64 {
            // AAC at 32kbps ≈ 4000 bytes/s
            let durationEstimate = Double(fileSize) / 4000.0
            logger.info("Recording finalized: size=\(fileSize) bytes, ~\(String(format: "%.1f", durationEstimate), privacy: .public)s")
        }

        return url
    }

    /// Input level 0…1 for the recording pill's waveform; 0 when not recording.
    var normalizedLevel: Float {
        guard isRecording else { return 0 }
        recorder?.updateMeters()
        let power = recorder?.averagePower(forChannel: 0)
            ?? output?.connections.first?.audioChannels.first?.averagePowerLevel ?? -160
        // Speech sits roughly between -50 dB (quiet) and -10 dB (loud).
        return max(0, min(1, (power + 50) / 40))
    }

    /// Resolve the pending finalization continuation exactly once.
    /// Nil-ing the property before resume() prevents double-resume when the success
    /// delegate fires together with an encode error or with the timeout fallback.
    @MainActor
    private func resolveFinalization(success: Bool) {
        guard let cont = finalizationContinuation else { return }
        finalizationContinuation = nil
        if !success {
            logger.warning("Recording finalization resolved with failure")
        }
        cont.resume()
    }

    // MARK: - AVAudioRecorderDelegate

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let errorDesc = error?.localizedDescription ?? "unknown"
        logger.error("Recorder encode error: \(errorDesc, privacy: .public)")
        Task { @MainActor in
            self.recordingError = error
            self.resolveFinalization(success: false)
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        if !flag {
            logger.warning("Recorder finished unsuccessfully")
        }
        Task { @MainActor in
            self.resolveFinalization(success: flag)
        }
    }

    // MARK: - AVCaptureFileOutputRecordingDelegate

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection], error: Error?) {
        // An error can still leave a complete file, for example when the microphone is unplugged.
        let complete = error == nil
            || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        if let error {
            logger.error("Capture ended with error: \(error.localizedDescription, privacy: .public)")
        }
        Task { @MainActor in
            if !complete { self.recordingError = error }
            self.resolveFinalization(success: complete)
        }
    }
}
