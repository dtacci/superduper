//
//  VoiceEnrollmentController.swift
//  SuperduperDictation
//
//  Created on 2026-12-07.
//

import Foundation
import Observation

/// Records the user reading a short passage and trains their own voice profile from
/// it, so meeting transcripts can label them "Me" even when only one track was
/// recorded. Shared by onboarding and Dictation settings.
@MainActor
@Observable
final class VoiceEnrollmentController {
    enum Phase: Equatable {
        case idle
        /// Downloading the speaker models; progress is 0...1 when known.
        case preparing(progress: Double?)
        case recording
        case learning
        case enrolled
        case failed(String)
    }

    /// The passage takes about this long to read aloud.
    static let targetRecordingSeconds: TimeInterval = 20
    static let minimumRecordingSeconds: TimeInterval = 8
    static let maximumRecordingSeconds: TimeInterval = 45

    private(set) var phase: Phase = .idle
    private(set) var elapsed: TimeInterval = 0
    private(set) var level: Float = 0
    private(set) var hasEnrolledVoice = false

    private let recorder: any VoiceEnrollmentRecording
    private let models: any VoiceEnrollmentModelPreparing
    private let extractor: any VoiceEnrollmentExtracting
    private let learner: any VoiceEnrollmentLearning
    private let locale: () -> Locale
    private let tickInterval: Duration
    private var tickTask: Task<Void, Never>?
    private var recordingStartedAt: ContinuousClock.Instant?

    init(
        recorder: any VoiceEnrollmentRecording,
        models: any VoiceEnrollmentModelPreparing,
        extractor: any VoiceEnrollmentExtracting,
        learner: any VoiceEnrollmentLearning,
        locale: @escaping () -> Locale = { .current },
        tickInterval: Duration = .milliseconds(100)
    ) {
        self.recorder = recorder
        self.models = models
        self.extractor = extractor
        self.learner = learner
        self.locale = locale
        self.tickInterval = tickInterval
        refreshEnrollmentStatus()
    }

    var canFinish: Bool {
        phase == .recording && elapsed >= Self.minimumRecordingSeconds
    }

    var isBusy: Bool {
        switch phase {
        case .preparing, .recording, .learning: return true
        case .idle, .enrolled, .failed: return false
        }
    }

    func refreshEnrollmentStatus() {
        do {
            hasEnrolledVoice = try learner.hasEnrolledVoice()
        } catch {
            Log.audio.warning("Could not read voice enrollment status: \(error.localizedDescription)")
        }
        // Leave in-progress work and a visible failure message alone.
        if phase == .idle || phase == .enrolled {
            phase = hasEnrolledVoice ? .enrolled : .idle
        }
    }

    func start() async {
        guard !isBusy else { return }
        do {
            if !(await models.isReady()) {
                phase = .preparing(progress: nil)
                try await models.prepare { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, case .preparing = self.phase else { return }
                        self.phase = .preparing(progress: progress)
                    }
                }
            }
            try await recorder.start { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.phase == .recording else { return }
                    self.level = level
                }
            }
            elapsed = 0
            level = 0
            recordingStartedAt = .now
            phase = .recording
            startTicking()
            Log.audio.info("Voice enrollment recording started")
        } catch {
            fail(error, stage: "start")
        }
    }

    func finish() async {
        guard phase == .recording else { return }
        stopTicking()
        phase = .learning
        level = 0
        do {
            let audio = try await recorder.stop()
            let segments = try await extractor.extractVoiceSegments(audioData: audio)
            let learnedSeconds = try learner.enrollCurrentUserVoice(segments: segments)
            hasEnrolledVoice = true
            phase = .enrolled
            Log.audio.info("Voice enrollment learned \(String(format: "%.1f", learnedSeconds))s of speech")
        } catch {
            fail(error, stage: "learn")
        }
    }

    func cancel() {
        guard isBusy else { return }
        stopTicking()
        if phase == .recording {
            recorder.cancel()
        }
        level = 0
        phase = hasEnrolledVoice ? .enrolled : .idle
    }

    private func fail(_ error: Error, stage: String) {
        stopTicking()
        recorder.cancel()
        level = 0
        Log.audio.warning("Voice enrollment failed at \(stage): \(error.localizedDescription)")
        phase = .failed(Self.message(for: error, locale: locale()))
    }

    /// Too little speech is the one failure people can fix themselves, so it gets
    /// specific advice; anything else reports what went wrong.
    static func message(for error: Error, locale: Locale = .current) -> String {
        if case .notEnoughSpeech = error as? SpeakerIdentityService.SpeakerIdentityError {
            return localized(
                "That recording didn't have enough clear speech. Try again a little closer to the microphone.",
                locale: locale
            )
        }
        return error.localizedDescription
    }

    private func startTicking() {
        tickTask?.cancel()
        let interval = tickInterval
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, self.phase == .recording, let startedAt = self.recordingStartedAt else { return }
                self.elapsed = startedAt.duration(to: .now).seconds
                if self.elapsed >= Self.maximumRecordingSeconds {
                    await self.finish()
                    return
                }
            }
        }
    }

    private func stopTicking() {
        tickTask?.cancel()
        tickTask = nil
        recordingStartedAt = nil
    }
}

private extension Duration {
    var seconds: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

#if DEBUG
extension VoiceEnrollmentController {
    /// For SwiftUI previews: never touches the microphone or the speaker models.
    static var preview: VoiceEnrollmentController {
        VoiceEnrollmentController(
            recorder: PreviewVoiceEnrollmentDependencies(),
            models: PreviewVoiceEnrollmentDependencies(),
            extractor: PreviewVoiceEnrollmentDependencies(),
            learner: PreviewVoiceEnrollmentDependencies()
        )
    }
}

@MainActor
private final class PreviewVoiceEnrollmentDependencies: VoiceEnrollmentRecording,
    VoiceEnrollmentModelPreparing, VoiceEnrollmentExtracting, VoiceEnrollmentLearning {
    func start(onLevel: @escaping @Sendable (Float) -> Void) async throws {}
    func stop() async throws -> Data { Data() }
    func cancel() {}
    func isReady() async -> Bool { true }
    func prepare(onProgress: @escaping @Sendable (Double) -> Void) async throws {}
    func extractVoiceSegments(audioData: Data) async throws -> [DiarizedTranscriptSegment] { [] }
    func enrollCurrentUserVoice(segments: [DiarizedTranscriptSegment]) throws -> TimeInterval { 0 }
    func hasEnrolledVoice() throws -> Bool { false }
}
#endif

// MARK: - Dependencies

@MainActor
protocol VoiceEnrollmentRecording: AnyObject {
    func start(onLevel: @escaping @Sendable (Float) -> Void) async throws
    /// 16 kHz mono Float32 PCM.
    func stop() async throws -> Data
    func cancel()
}

@MainActor
protocol VoiceEnrollmentModelPreparing: AnyObject {
    func isReady() async -> Bool
    func prepare(onProgress: @escaping @Sendable (Double) -> Void) async throws
}

@MainActor
protocol VoiceEnrollmentExtracting: AnyObject {
    func extractVoiceSegments(audioData: Data) async throws -> [DiarizedTranscriptSegment]
}

@MainActor
protocol VoiceEnrollmentLearning: AnyObject {
    @discardableResult
    func enrollCurrentUserVoice(segments: [DiarizedTranscriptSegment]) throws -> TimeInterval
    func hasEnrolledVoice() throws -> Bool
}

extension SpeakerIdentityService: VoiceEnrollmentLearning {}

extension TranscriptionService: VoiceEnrollmentExtracting {
    func extractVoiceSegments(audioData: Data) async throws -> [DiarizedTranscriptSegment] {
        try await extractSpeakerProfileSegments(audioData: audioData)
    }
}

/// Records on its own `AudioRecorder`, so enrollment never touches dictation state
/// and a dictation hotkey can't stop or transcribe it. Uses the chosen microphone.
@MainActor
final class AudioRecorderVoiceEnrollmentRecording: VoiceEnrollmentRecording {
    private let permissionManager: any PermissionProviding
    private let preferredInputDeviceUID: () -> String
    private var recorder: AudioRecorder?

    init(permissionManager: any PermissionProviding, preferredInputDeviceUID: @escaping () -> String) {
        self.permissionManager = permissionManager
        self.preferredInputDeviceUID = preferredInputDeviceUID
    }

    func start(onLevel: @escaping @Sendable (Float) -> Void) async throws {
        let recorder = try self.recorder ?? AudioRecorder(permissionManager: permissionManager)
        self.recorder = recorder
        let deviceUID = preferredInputDeviceUID()
        if !deviceUID.isEmpty {
            try? recorder.setPreferredInputDeviceUID(deviceUID)
        }
        recorder.onAudioLevel = { level in onLevel(level) }
        guard try await recorder.startRecording() else {
            recorder.onAudioLevel = nil
            throw AudioRecorderError.engineStartFailed("The microphone is already in use.")
        }
    }

    func stop() async throws -> Data {
        guard let recorder else { throw AudioRecorderError.notRecording }
        defer { recorder.onAudioLevel = nil }
        return try await recorder.stopRecording()
    }

    func cancel() {
        recorder?.onAudioLevel = nil
        if recorder?.isRecording == true {
            recorder?.cancelRecording()
        }
    }
}

/// Speaker models download on demand. Enrollment only needs them present; unlike the
/// diarization download in Settings it doesn't also turn on learning from every
/// dictation.
@MainActor
final class ModelManagerVoiceEnrollmentModels: VoiceEnrollmentModelPreparing {
    private let modelManager: ModelManager

    init(modelManager: ModelManager) {
        self.modelManager = modelManager
    }

    func isReady() async -> Bool {
        modelManager.offlineDiarizationReadiness(at: modelManager.fluidAudioModelsRootURL).isReady
    }

    func prepare(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let readiness = modelManager.offlineDiarizationReadiness(at: modelManager.fluidAudioModelsRootURL)
        if readiness.requiresRepair {
            try await modelManager.repairOfflineDiarizationModel(onProgress: { onProgress($0) })
        } else {
            try await modelManager.downloadFeatureModel(.diarization, onProgress: { onProgress($0) })
        }
        await modelManager.refreshDownloadedFeatureModels()
    }
}
