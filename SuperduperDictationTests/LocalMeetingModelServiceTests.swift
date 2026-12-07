//
//  LocalMeetingModelServiceTests.swift
//  SuperduperDictationTests
//
//  Created on 2026-08-25.
//

import Foundation
import Testing
@testable import SuperduperDictation

@Suite
struct LocalMeetingModelServiceTests {
    @Test func generatorRetriesInvalidJSONAndGroundsOwnerAndDueDate() async throws {
        let inference = MeetingInferenceMock(outputs: [
            "not json",
            #"{"summary":"A summary","decisions":["Ship Friday"],"action_items":[{"text":"Send draft","owner":"Alice","due_date":"Friday"},{"text":"Invented","owner":"Bob","due_date":"Tuesday"}]}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)
        let result = try await sut.generate(
            from: "Alice will Send draft by Friday. The team decided: Ship Friday."
        )

        #expect(inference.prompts.count == 2)
        #expect(inference.prompts[0].contains("Do not infer"))
        #expect(result.summaryMarkdown == "A summary")
        #expect(result.actionItems[0].owner == "Alice")
        #expect(result.actionItems[0].dueDate == "Friday")
        #expect(result.actionItems[1].owner == nil)
        #expect(result.actionItems[1].dueDate == nil)
    }

    @Test func longTranscriptUsesChunkedMapReduce() async throws {
        let valid = #"{"summary":"Grounded","decisions":[],"action_items":[]}"#
        let inference = MeetingInferenceMock(outputs: Array(repeating: valid, count: 8))
        let sut = MeetingInsightGenerator(inference: inference, maximumChunkCharacters: 1_000)
        let transcript = Array(repeating: "A concrete meeting sentence.", count: 120).joined(separator: " ")

        _ = try await sut.generate(from: transcript)

        #expect(inference.prompts.count > 2)
        #expect(inference.prompts.last?.contains("CHUNK NOTES:") == true)
    }

    // A chunk the model can't answer in valid JSON (even after the retry) must not
    // throw away the notes from the chunks that did work.
    @Test func failedChunkKeepsNotesFromTheOtherChunks() async throws {
        let inference = MeetingInferenceMock(outputs: [
            "not json",
            "still not json",
            #"{"summary":"Second half","decisions":["Keep the launch date"],"action_items":[]}"#,
        ])
        let sut = MeetingInsightGenerator(inference: inference, maximumChunkCharacters: 1_000)
        let transcript = Array(repeating: "A concrete meeting sentence.", count: 60).joined(separator: " ")

        let result = try await sut.generate(from: transcript)

        #expect(inference.prompts.count == 3)
        #expect(result.summaryMarkdown == "Second half")
        #expect(result.decisions == ["Keep the launch date"])
    }

    @Test func groundedWhoAndTopicBecomeTheTitle() async throws {
        let inference = MeetingInferenceMock(outputs: [
            #"{"summary":"Pricing","decisions":[],"action_items":[],"who":"Acme","topic":"pricing follow-up"}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)

        let result = try await sut.generate(from: "Speaker 1: Thanks for joining from Acme. Let's cover pricing.")

        #expect(inference.prompts[0].contains("For who"))
        #expect(result.title == "Acme — pricing follow-up")
    }

    // The on-device model can guess a plausible company; only names actually said count.
    @Test func whoNeverSaidInTheTranscriptIsDropped() async throws {
        let inference = MeetingInferenceMock(outputs: [
            #"{"summary":"Pricing","decisions":[],"action_items":[],"who":"Globex","topic":"pricing follow-up"}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)

        let result = try await sut.generate(from: "Speaker 1: Let's cover pricing.")

        #expect(result.title == "pricing follow-up")
    }

    @Test func speakerLabelIsNeverTheWho() async throws {
        let inference = MeetingInferenceMock(outputs: [
            #"{"summary":"Roadmap","decisions":[],"action_items":[],"who":"Speaker 2","topic":"Q3 roadmap"}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)

        let result = try await sut.generate(from: "Speaker 1: Hi. Speaker 2: Let's look at the Q3 roadmap.")

        #expect(result.title == "Q3 roadmap")
    }

    @Test func answerWithoutTitleFieldsStillYieldsNotes() async throws {
        let inference = MeetingInferenceMock(outputs: [
            #"{"summary":"A summary","decisions":[],"action_items":[]}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)

        let result = try await sut.generate(from: "We talked.")

        #expect(result.summaryMarkdown == "A summary")
        #expect(result.title == nil)
    }

    @Test func whoNamedByMostChunksWinsOverTheMergeStep() async throws {
        let chunkAnswer = { (who: String) in
            #"{"summary":"Notes","decisions":[],"action_items":[],"who":"\#(who)","topic":"renewal"}"#
        }
        let filler = Array(repeating: "A concrete meeting sentence.", count: 50).joined(separator: " ")
        let transcript = ["Acme joined.", filler, "Globex came up.", filler, filler].joined(separator: " ")
        let chunkCount = MeetingInsightGenerator.chunks(transcript, limit: 1_000).count
        try #require(chunkCount >= 4)
        // Every chunk but the last says Acme; the last chunk and the merge say Globex.
        let inference = MeetingInferenceMock(
            outputs: Array(repeating: chunkAnswer("Acme"), count: chunkCount - 1)
                + [chunkAnswer("Globex"), chunkAnswer("Globex")]
        )
        let sut = MeetingInsightGenerator(inference: inference, maximumChunkCharacters: 1_000)

        let result = try await sut.generate(from: transcript)

        #expect(result.title == "Acme — renewal")
    }

    @Test func ownCompanyIsNeverTheWho() async throws {
        let inference = MeetingInferenceMock(outputs: [
            #"{"summary":"Latency","decisions":[],"action_items":[],"who":"LiveKit","topic":"voice agent latency"}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)

        let result = try await sut.generate(from: "Speaker 1: At Live Kit we measure latency.") { name in
            MeetingNameMatcher.key(name) == "livekit"
        }

        #expect(result.title == "voice agent latency")
    }

    @Test func nameMatchingToleratesSplitWordsButNotPartialWords() {
        let sut = MeetingNameMatcher(text: "Speaker 1: Thanks, Sky Deal team. We use Live Kit. Market update from Bland's platform.")

        #expect(sut.mentions("SkyDeal"))
        #expect(sut.mentions("LiveKit"))
        #expect(sut.mentions("Bland's platform"))
        #expect(sut.mentions("Mark") == false)
        #expect(sut.mentions("Globex") == false)
    }

    @Test func nameInHalfOfOtherMeetingsIsTheUsersOwn() {
        let others = [
            "We at LiveKit shipped it.", "Live Kit agents.", "Acme pricing.", "Roadmap review."
        ].map(MeetingNameMatcher.init(text:))

        #expect(MeetingInsightGenerator.isOwnName("LiveKit", otherMeetings: others))
        #expect(MeetingInsightGenerator.isOwnName("Acme", otherMeetings: others) == false)
        // Too little history to tell.
        #expect(MeetingInsightGenerator.isOwnName("LiveKit", otherMeetings: Array(others.prefix(2))) == false)
    }

    @Test(arguments: ["Healthcare customers", "The other side of the meeting", "Live Kit team"])
    func descriptionsAndEchoedPhrasesAreNotNames(who: String) async throws {
        let inference = MeetingInferenceMock(outputs: [
            #"{"summary":"Pilot","decisions":[],"action_items":[],"who":"\#(who)","topic":"pilot results"}"#
        ])
        let sut = MeetingInsightGenerator(inference: inference)

        let result = try await sut.generate(from: "\(who) talked about the pilot.")

        #expect(result.title == "pilot results")
    }

    @Test func meetingTitleCleansPartsAndRejectsSentences() {
        #expect(MeetingInsightGenerator.meetingTitle(who: "\"Acme Corp.\"", topic: " onboarding ") == "Acme Corp — onboarding")
        #expect(MeetingInsightGenerator.meetingTitle(who: "Priya", topic: nil) == "Priya")
        #expect(MeetingInsightGenerator.meetingTitle(who: "null", topic: "null") == nil)
        #expect(MeetingInsightGenerator.meetingTitle(who: "me", topic: "standup") == "standup")
        #expect(
            MeetingInsightGenerator.meetingTitle(
                who: nil,
                topic: "We discussed how the team should approach the migration next quarter"
            ) == nil
        )
    }

    @Test func everyChunkFailingStillThrows() async {
        let inference = MeetingInferenceMock(outputs: Array(repeating: "not json", count: 4))
        let sut = MeetingInsightGenerator(inference: inference, maximumChunkCharacters: 1_000)
        let transcript = Array(repeating: "A concrete meeting sentence.", count: 60).joined(separator: " ")

        await #expect(throws: LocalMeetingModelError.self) {
            _ = try await sut.generate(from: transcript)
        }
    }

    @Test func pinnedModelIdentityAndLicenseSizedDownloadAreStable() {
        #expect(LocalMeetingModelService.repositoryID == "Qwen/Qwen3-4B-MLX-4bit")
        #expect(LocalMeetingModelService.pinnedRevision == "52a5ab34fa604bc8af6d3ce0cac0cab10b7eb495")
        #expect(LocalMeetingModelService.approximateDownloadBytes == 2_150_000_000)
    }

    @Test func missingMarkerIsDiagnosedWithoutStartingNetworkWork() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-model-missing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sut = LocalMeetingModelService(
            rootURL: root,
            diskSpaceProvider: FixedMeetingDiskSpaceProvider(bytes: Int64.max)
        )

        #expect(await sut.readiness() == .missing)
    }

    @Test func insufficientDiskFailsBeforeTheDownloaderIsCreated() async throws {
        guard LocalMeetingModelService.isAppleSilicon else { return }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-model-disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sut = LocalMeetingModelService(
            rootURL: root,
            diskSpaceProvider: FixedMeetingDiskSpaceProvider(bytes: 100)
        )

        do {
            _ = try await sut.download()
            Issue.record("Expected insufficient disk-space failure")
        } catch LocalMeetingModelError.insufficientDisk(let required, let available) {
            #expect(required == LocalMeetingModelService.requiredAvailableDiskBytes)
            #expect(available == 100)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

private struct FixedMeetingDiskSpaceProvider: MeetingDiskSpaceProviding {
    let bytes: Int64
    func availableBytes(at url: URL) throws -> Int64 { bytes }
}

private final class MeetingInferenceMock: LocalMeetingModelInferencing, @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [String]
    private(set) var prompts: [String] = []

    init(outputs: [String]) { self.outputs = outputs }

    func generate(prompt: String) async throws -> String {
        lock.withLock {
            prompts.append(prompt)
            return outputs.isEmpty
                ? #"{"summary":"Grounded","decisions":[],"action_items":[]}"#
                : outputs.removeFirst()
        }
    }
}
