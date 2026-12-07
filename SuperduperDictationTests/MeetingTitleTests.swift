//
//  MeetingTitleTests.swift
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
struct MeetingTitleTests {
    private func makeStore() throws -> (MeetingStore, ModelContext, URL) {
        let schema = Schema(versionedSchema: TranscriptionRecordSchemaV13.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("superduper-meeting-title-\(UUID().uuidString)", isDirectory: true)
        let store = MeetingStore(modelContext: context, mediaLibrary: TitleTestMediaLibrary(root: root))
        return (store, context, root)
    }

    @Test func placeholderMeetingTakesInferredTitleInMeetingsAndHistory() throws {
        let (sut, context, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let occurrence = try sut.createManualOccurrence(scheduledStart: Date(timeIntervalSince1970: 1_700_000_000))
        let transcript = TranscriptionRecord(text: "Speaker 1: Thanks, Acme.", duration: 60, modelUsed: "test")
        context.insert(transcript)
        try sut.attachTranscript(id: occurrence.id, transcript: transcript)

        #expect(try sut.occurrencesWithPlaceholderNames().map(\.id) == [occurrence.id])
        #expect(try sut.applyInferredTitle(id: occurrence.id, title: "Acme — pricing follow-up"))

        let fetched = try #require(try sut.occurrence(id: occurrence.id))
        #expect(fetched.series?.displayName == "Acme — pricing follow-up")
        #expect(fetched.transcript?.preferredTitle == "Acme — pricing follow-up")
        #expect(try sut.occurrencesWithPlaceholderNames().isEmpty)
    }

    @Test func nameTheUserTypedIsNeverReplaced() throws {
        let (sut, _, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let occurrence = try sut.createManualOccurrence()
        try sut.renameSeries(id: occurrence.id, displayName: "Board prep")

        #expect(try sut.applyInferredTitle(id: occurrence.id, title: "Acme — pricing") == false)
        #expect(try sut.occurrence(id: occurrence.id)?.series?.displayName == "Board prep")
    }

    @Test func titledMeetingIsNeverReplaced() throws {
        let (sut, _, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let occurrence = try sut.createManualOccurrence(title: "Design review")

        #expect(try sut.applyInferredTitle(id: occurrence.id, title: "Acme — pricing") == false)
        #expect(try sut.occurrence(id: occurrence.id)?.series?.displayName == "Design review")
    }

    @Test func inferredTitleIsAppliedOnlyOnce() throws {
        let (sut, _, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let occurrence = try sut.createManualOccurrence()

        #expect(try sut.applyInferredTitle(id: occurrence.id, title: "Acme — pricing"))
        // Regenerating notes later must not rename a meeting that already has a name.
        #expect(try sut.applyInferredTitle(id: occurrence.id, title: "Globex — renewal") == false)
        #expect(try sut.occurrence(id: occurrence.id)?.series?.displayName == "Acme — pricing")
    }
}

private final class TitleTestMediaLibrary: MediaLibraryManaging {
    private let root: URL
    init(root: URL) { self.root = root }

    func makeJobDirectory(for jobID: UUID) throws -> URL {
        let url = root.appendingPathComponent(jobID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func importLocalFile(at sourceURL: URL, jobID: UUID) async throws -> ManagedMediaAsset {
        fatalError("Unused by MeetingStore tests")
    }
    func storeRecordedAudio(
        _ audioData: Data,
        jobID: UUID,
        displayName: String,
        sourceKind: MediaSourceKind
    ) throws -> ManagedMediaAsset { fatalError("Unused by MeetingStore tests") }
    func finalizeDownloadedAsset(
        in directoryURL: URL,
        sourceURL: String,
        suggestedTitle: String?
    ) async throws -> ManagedMediaAsset { fatalError("Unused by MeetingStore tests") }
}
