//
//  VoiceEnrollmentControllerTests.swift
//  SuperduperDictationTests
//
//  Created on 2026-12-07.
//

import Foundation
import SwiftData
import Testing
@testable import SuperduperDictation

@MainActor
@Suite
struct VoiceEnrollmentControllerTests {
    private func makeSUT(
        modelsReady: Bool = true,
        alreadyEnrolled: Bool = false
    ) -> (VoiceEnrollmentController, FakeVoiceEnrollment) {
        let fake = FakeVoiceEnrollment(modelsReady: modelsReady, enrolled: alreadyEnrolled)
        let sut = VoiceEnrollmentController(
            recorder: fake,
            models: fake,
            extractor: fake,
            learner: fake,
            tickInterval: .milliseconds(5)
        )
        return (sut, fake)
    }

    @Test func recordingThenFinishingTrainsTheVoice() async {
        let (sut, fake) = makeSUT()
        #expect(sut.phase == .idle)

        await sut.start()
        #expect(sut.phase == .recording)
        #expect(fake.startCount == 1)
        #expect(fake.prepareCount == 0)

        await sut.finish()

        #expect(sut.phase == .enrolled)
        #expect(sut.hasEnrolledVoice)
        #expect(fake.stopCount == 1)
        #expect(fake.enrolledSegments?.count == 1)
    }

    @Test func missingSpeakerModelsAreDownloadedFirst() async {
        let (sut, fake) = makeSUT(modelsReady: false)

        await sut.start()

        #expect(fake.prepareCount == 1)
        #expect(sut.phase == .recording)
    }

    @Test func failedModelDownloadNeverStartsTheMicrophone() async {
        let (sut, fake) = makeSUT(modelsReady: false)
        fake.prepareError = ModelManager.ModelError.downloadFailed("offline")

        await sut.start()

        #expect(fake.startCount == 0)
        guard case .failed = sut.phase else {
            Issue.record("Expected a failure, got \(sut.phase)")
            return
        }
    }

    @Test func tooLittleSpeechAsksToTryAgain() async {
        let (sut, fake) = makeSUT()
        fake.enrollError = SpeakerIdentityService.SpeakerIdentityError.notEnoughSpeech

        await sut.start()
        await sut.finish()

        #expect(sut.phase == .failed(VoiceEnrollmentController.message(
            for: SpeakerIdentityService.SpeakerIdentityError.notEnoughSpeech
        )))
        #expect(!sut.hasEnrolledVoice)

        // A refresh (for example after a dictation is saved) keeps the advice on screen.
        sut.refreshEnrollmentStatus()
        guard case .failed = sut.phase else {
            Issue.record("Refresh cleared the failure message")
            return
        }

        // Trying again starts a fresh recording.
        fake.enrollError = nil
        await sut.start()
        #expect(sut.phase == .recording)
    }

    @Test func cancelStopsTheMicrophoneAndKeepsAnEarlierRecording() async {
        let (sut, fake) = makeSUT(alreadyEnrolled: true)
        #expect(sut.phase == .enrolled)

        await sut.start()
        sut.cancel()

        #expect(fake.cancelCount == 1)
        #expect(sut.phase == .enrolled)
        #expect(sut.hasEnrolledVoice)
    }

    @Test func finishIsIgnoredUnlessRecording() async {
        let (sut, fake) = makeSUT()

        await sut.finish()

        #expect(fake.stopCount == 0)
        #expect(sut.phase == .idle)
    }
}

@MainActor
@Suite
struct VoiceEnrollmentLearningTests {
    private func makeSUT() throws -> (SpeakerIdentityService, ModelContext) {
        let container = try ModelContainer(
            for: TranscriptionRecord.self,
            MediaFolder.self,
            ParticipantProfile.self,
            ParticipantTrainingEvidence.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        return (SpeakerIdentityService(modelContext: context), context)
    }

    private func segment(_ speaker: String, from start: TimeInterval, to end: TimeInterval) -> DiarizedTranscriptSegment {
        DiarizedTranscriptSegment(
            speakerId: speaker,
            speakerLabel: "",
            speakerEmbedding: speaker == "you" ? [0.2, 0.4, 0.6] : [0.9, 0.1, 0.0],
            startTime: start,
            endTime: end,
            confidence: 0.95,
            text: ""
        )
    }

    @Test func onlyTheDominantVoiceTrainsYourProfile() throws {
        let (sut, context) = try makeSUT()

        let learned = try sut.enrollCurrentUserVoice(segments: [
            segment("you", from: 0, to: 6),
            segment("background", from: 6, to: 8),
            segment("you", from: 8, to: 14),
        ])

        let profiles = try sut.fetchAllProfiles()
        let evidence = try context.fetch(FetchDescriptor<ParticipantTrainingEvidence>())
        #expect(learned == 12)
        #expect(profiles.count == 1)
        #expect(profiles.first?.isCurrentUser == true)
        #expect(evidence.count == 2)
        #expect(evidence.allSatisfy { $0.sourceSpeakerID == "you" })
        #expect(try sut.hasEnrolledVoice())
    }

    @Test func recordingAgainReplacesTheEarlierSample() throws {
        let (sut, context) = try makeSUT()
        try sut.enrollCurrentUserVoice(segments: [segment("you", from: 0, to: 4), segment("you", from: 4, to: 8)])

        try sut.enrollCurrentUserVoice(segments: [segment("you", from: 0, to: 10)])

        let evidence = try context.fetch(FetchDescriptor<ParticipantTrainingEvidence>())
        #expect(evidence.count == 1)
        #expect(evidence.first?.segmentDuration == 10)
    }

    @Test func tooLittleSpeechSavesNothing() throws {
        let (sut, context) = try makeSUT()

        #expect(throws: SpeakerIdentityService.SpeakerIdentityError.self) {
            try sut.enrollCurrentUserVoice(segments: [segment("you", from: 0, to: 3)])
        }

        #expect(try context.fetch(FetchDescriptor<ParticipantTrainingEvidence>()).isEmpty)
        #expect(try sut.hasEnrolledVoice() == false)
    }
}

@MainActor
private final class FakeVoiceEnrollment: VoiceEnrollmentRecording, VoiceEnrollmentModelPreparing,
    VoiceEnrollmentExtracting, VoiceEnrollmentLearning {
    var modelsReady: Bool
    var enrolled: Bool
    var prepareError: Error?
    var enrollError: Error?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    private(set) var prepareCount = 0
    private(set) var enrolledSegments: [DiarizedTranscriptSegment]?

    init(modelsReady: Bool, enrolled: Bool) {
        self.modelsReady = modelsReady
        self.enrolled = enrolled
    }

    func start(onLevel: @escaping @Sendable (Float) -> Void) async throws {
        startCount += 1
        onLevel(0.5)
    }

    func stop() async throws -> Data {
        stopCount += 1
        return Data(repeating: 0, count: 16_000 * MemoryLayout<Float>.size)
    }

    func cancel() { cancelCount += 1 }

    func isReady() async -> Bool { modelsReady }

    func prepare(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        prepareCount += 1
        if let prepareError { throw prepareError }
        onProgress(1)
        modelsReady = true
    }

    func extractVoiceSegments(audioData: Data) async throws -> [DiarizedTranscriptSegment] {
        [DiarizedTranscriptSegment(
            speakerId: "you",
            speakerLabel: "",
            speakerEmbedding: [0.2, 0.4, 0.6],
            startTime: 0,
            endTime: 10,
            confidence: 0.9,
            text: ""
        )]
    }

    func enrollCurrentUserVoice(segments: [DiarizedTranscriptSegment]) throws -> TimeInterval {
        if let enrollError { throw enrollError }
        enrolledSegments = segments
        enrolled = true
        return 10
    }

    func hasEnrolledVoice() throws -> Bool { enrolled }
}
