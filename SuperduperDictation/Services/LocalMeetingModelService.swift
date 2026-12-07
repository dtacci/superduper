//
//  LocalMeetingModelService.swift
//  SuperduperDictation
//
//  Created on 2026-08-25.
//

import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon

enum LocalMeetingModelReadiness: Equatable, Sendable {
    case unsupportedArchitecture
    case missing
    case incomplete(String)
    case ready(URL)
}

enum LocalMeetingModelError: Error, LocalizedError {
    case unsupportedArchitecture
    case insufficientDisk(requiredBytes: Int64, availableBytes: Int64)
    case insufficientMemory(requiredBytes: UInt64, availableBytes: UInt64)
    case missingWeights
    case invalidWeights(String)
    case invalidModelOutput(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture:
            return "On-device meeting insights require an Apple Silicon Mac."
        case .insufficientDisk(let required, let available):
            return "The meeting-notes model needs \(required / 1_000_000_000) GB free; \(available / 1_000_000_000) GB is available."
        case .insufficientMemory(let required, let available):
            return "On-device meeting insights need at least \(required / 1_000_000_000) GB RAM; this Mac has \(available / 1_000_000_000) GB."
        case .missingWeights:
            return "Download the on-device meeting-notes model first."
        case .invalidWeights(let detail):
            return "The on-device meeting-notes model is incomplete: \(detail)"
        case .invalidModelOutput(let detail):
            return "The on-device model returned invalid meeting notes: \(detail)"
        }
    }
}

protocol LocalMeetingModelInferencing: Sendable {
    func generate(prompt: String) async throws -> String
}

/// Owns the only model download and inference route used for meeting insights.
/// Inference loads a local directory, so transcript generation cannot silently
/// fall through to any configured HTTP AI provider.
actor LocalMeetingModelService: LocalMeetingModelInferencing {
    static let repositoryID = "Qwen/Qwen3-4B-MLX-4bit"
    static let pinnedRevision = "52a5ab34fa604bc8af6d3ce0cac0cab10b7eb495"
    static let approximateDownloadBytes: Int64 = 2_150_000_000
    static let requiredAvailableDiskBytes: Int64 = 3_500_000_000
    static let requiredPhysicalMemoryBytes: UInt64 = 8_000_000_000

    private let rootURL: URL
    private let fileManager: FileManager
    private let diskSpaceProvider: any MeetingDiskSpaceProviding
    private var container: MLXLMCommon.ModelContainer?
    /// The model (~2.3 GB in memory) is released this long after the last notes
    /// finish, so a quick regenerate reuses it but it doesn't sit in memory all day.
    static let idleUnloadDelay: Duration = .seconds(120)
    private var activeGenerations = 0
    private var unloadTask: Task<Void, Never>?

    init(
        rootURL: URL = ModelManager.meetingNotesModelRootURL,
        fileManager: FileManager = .default,
        diskSpaceProvider: any MeetingDiskSpaceProviding = SystemMeetingDiskSpaceProvider()
    ) {
        self.rootURL = rootURL
        self.fileManager = fileManager
        self.diskSpaceProvider = diskSpaceProvider
    }

    nonisolated static var isAppleSilicon: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    func readiness() -> LocalMeetingModelReadiness {
        guard Self.isAppleSilicon else { return .unsupportedArchitecture }
        guard let directory = resolvedModelDirectory() else { return .missing }
        do {
            try validateModelDirectory(directory)
            return .ready(directory)
        } catch {
            return .incomplete(error.localizedDescription)
        }
    }

    @discardableResult
    func download(onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard Self.isAppleSilicon else { throw LocalMeetingModelError.unsupportedArchitecture }
        if case .ready(let directory) = readiness() {
            onProgress(1)
            return directory
        }
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let available = try diskSpaceProvider.availableBytes(at: rootURL)
        guard available >= Self.requiredAvailableDiskBytes else {
            throw LocalMeetingModelError.insufficientDisk(
                requiredBytes: Self.requiredAvailableDiskBytes,
                availableBytes: available
            )
        }
        let memory = ProcessInfo.processInfo.physicalMemory
        guard memory >= Self.requiredPhysicalMemoryBytes else {
            throw LocalMeetingModelError.insufficientMemory(
                requiredBytes: Self.requiredPhysicalMemoryBytes,
                availableBytes: memory
            )
        }

        let hub = HubApi(downloadBase: rootURL)
        let configuration = MLXLMCommon.ModelConfiguration(
            id: Self.repositoryID,
            revision: Self.pinnedRevision
        )
        let directory = try await downloadModel(
            hub: hub,
            configuration: configuration,
            progressHandler: { progress in onProgress(progress.fractionCompleted) }
        )
        try Task.checkCancellation()
        try validateModelDirectory(directory)
        try directory.path.write(
            to: markerURL,
            atomically: true,
            encoding: .utf8
        )
        onProgress(1)
        return directory
    }

    func removeWeightsForRepair() throws {
        container = nil
        guard fileManager.fileExists(atPath: rootURL.path) else { return }
        try fileManager.removeItem(at: rootURL)
    }

    func generate(prompt: String) async throws -> String {
        guard Self.isAppleSilicon else { throw LocalMeetingModelError.unsupportedArchitecture }
        unloadTask?.cancel()
        unloadTask = nil
        activeGenerations += 1
        defer {
            activeGenerations -= 1
            scheduleIdleUnload()
        }
        let modelContainer: MLXLMCommon.ModelContainer
        if let container {
            modelContainer = container
        } else {
            guard case .ready(let directory) = readiness() else {
                throw LocalMeetingModelError.missingWeights
            }
            // Importing MLXLLM registers Qwen3's model factory. Loading from an
            // explicit local directory prevents network access during inference.
            modelContainer = try await MLXLMCommon.loadModelContainer(directory: directory)
            container = modelContainer
        }
        let session = ChatSession(
            modelContainer,
            instructions: "Return only strict JSON. Do not invent facts that are not present in the transcript.",
            generateParameters: GenerateParameters(
                maxTokens: 2_048,
                temperature: 0.1,
                topP: 0.9
            ),
            // Qwen3 otherwise spends the output budget on a <think> block before
            // the JSON, which can truncate or crowd out the answer.
            additionalContext: ["enable_thinking": false]
        )
        return try await session.respond(to: prompt)
    }

    private func scheduleIdleUnload() {
        guard activeGenerations == 0, container != nil else { return }
        unloadTask?.cancel()
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleUnloadDelay)
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() {
        guard activeGenerations == 0, container != nil else { return }
        container = nil
        unloadTask = nil
        Memory.clearCache()
        Log.aiEnhancement.info("Released the on-device notes model after it went idle")
    }

    private var markerURL: URL {
        rootURL.appendingPathComponent("resolved-model-path.txt")
    }

    private func resolvedModelDirectory() -> URL? {
        guard let path = try? String(contentsOf: markerURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            return nil
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let rootPath = rootURL.standardizedFileURL.path + "/"
        guard directory.path.hasPrefix(rootPath) else { return nil }
        return directory
    }

    private func validateModelDirectory(_ directory: URL) throws {
        let required = ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"]
        let missing = required.filter {
            !fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        guard missing.isEmpty else {
            throw LocalMeetingModelError.invalidWeights("missing \(missing.joined(separator: ", "))")
        }
        let weightsURL = directory.appendingPathComponent("model.safetensors")
        let size = (try? weightsURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size >= 2_000_000_000 else {
            throw LocalMeetingModelError.invalidWeights("model.safetensors is truncated")
        }
    }
}

// MARK: - Name matching for meeting titles

/// Word-aware name lookup in a transcript. Speech recognition often splits names
/// ("Live Kit" for LiveKit), so a name may span adjacent words, but it never matches
/// inside a word: "Mark" does not match "market".
struct MeetingNameMatcher: Sendable {
    private let tokens: [String]

    init(text: String) {
        tokens = text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    static func key(_ name: String) -> String {
        String(name.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    func mentions(_ name: String) -> Bool {
        let key = Self.key(name)
        guard !key.isEmpty else { return false }
        let nameWordCount = name.split { !$0.isLetter && !$0.isNumber }.count
        let maximumWindow = min(max(nameWordCount, 1) + 1, 5)
        for start in tokens.indices {
            var joined = ""
            for offset in 0..<maximumWindow {
                let index = start + offset
                guard index < tokens.count else { break }
                joined += tokens[index]
                if joined == key { return true }
                guard key.hasPrefix(joined) else { break }
            }
        }
        return false
    }
}

// MARK: - Structured map/reduce insights

actor MeetingInsightGenerator {
    private struct WireInsights: Codable {
        struct WireActionItem: Codable {
            let text: String
            let owner: String?
            let dueDate: String?

            enum CodingKeys: String, CodingKey {
                case text
                case owner
                case dueDate = "due_date"
            }
        }

        let summary: String
        let decisions: [String]
        let actionItems: [WireActionItem]
        /// Optional so an answer without them still yields notes.
        let who: String?
        let topic: String?

        enum CodingKeys: String, CodingKey {
            case summary
            case decisions
            case actionItems = "action_items"
            case who
            case topic
        }
    }

    private static let jsonShape =
        #"{"summary":"...","decisions":["..."],"action_items":[{"text":"...","owner":null,"due_date":null}],"who":null,"topic":"..."}"#

    private let inference: any LocalMeetingModelInferencing
    private let maximumChunkCharacters: Int

    init(
        inference: any LocalMeetingModelInferencing,
        maximumChunkCharacters: Int = 12_000
    ) {
        self.inference = inference
        self.maximumChunkCharacters = max(1_000, maximumChunkCharacters)
    }

    /// - Parameter isOwnName: names that belong to the person recording (their company,
    ///   their own name), which must never be the "who" of the title.
    func generate(
        from transcript: String,
        isOwnName: @escaping @Sendable (String) -> Bool = { _ in false }
    ) async throws -> MeetingInsights {
        let normalized = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw LocalMeetingModelError.invalidModelOutput("the transcript is empty")
        }
        let chunks = Self.chunks(normalized, limit: maximumChunkCharacters)
        var mapped: [WireInsights] = []
        mapped.reserveCapacity(chunks.count)
        var lastChunkError: Error?
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let prompt = """
            Extract grounded notes from transcript chunk \(index + 1) of \(chunks.count).
            Return exactly this JSON shape:
            \(Self.jsonShape)
            Include an owner or due_date only when explicitly stated. Do not infer them.
            For who, give the name of the company or person the host is meeting with, copied \
            exactly as it is said in the transcript. Skip the host's own company, the one they \
            call "we" or "our". Use null if no name is said. Never use a speaker label.
            For topic, name the main subject in 2 to 5 words.

            TRANSCRIPT:
            \(chunk)
            """
            // One unparseable chunk shouldn't discard the notes from the others.
            do {
                mapped.append(try await generateValidated(prompt: prompt))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastChunkError = error
                Log.aiEnhancement.warning("Meeting notes chunk \(index + 1) of \(chunks.count) failed: \(error.localizedDescription)")
            }
        }
        guard !mapped.isEmpty else {
            throw lastChunkError ?? LocalMeetingModelError.invalidModelOutput("no chunk produced notes")
        }

        let wire: WireInsights
        if mapped.count == 1 {
            wire = mapped[0]
        } else {
            let mappedJSON = try mapped.map {
                String(data: try JSONEncoder().encode($0), encoding: .utf8) ?? "{}"
            }.joined(separator: "\n")
            let prompt = """
            Merge these grounded chunk notes into one non-repetitive result.
            Return exactly this JSON shape:
            \(Self.jsonShape)
            Preserve only facts present in the chunk notes. Do not invent owners or due dates.
            For who, keep the company, team, or person named most clearly in the chunk notes, or null.
            For topic, name the main subject of the whole meeting in 2 to 5 words.

            CHUNK NOTES:
            \(mappedJSON)
            """
            wire = try await generateValidated(prompt: prompt)
        }

        let actions = wire.actionItems.compactMap { action -> MeetingActionItem? in
            let text = action.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let owner = Self.explicitlyGrounded(action.owner, in: normalized)
            let dueDate = Self.explicitlyGrounded(action.dueDate, in: normalized)
            return MeetingActionItem(text: text, owner: owner, dueDate: dueDate)
        }
        return MeetingInsights(
            summaryMarkdown: wire.summary.trimmingCharacters(in: .whitespacesAndNewlines),
            decisions: wire.decisions.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
            actionItems: actions,
            title: Self.meetingTitle(
                // Each chunk votes; the merge step tends to drop or garble the name.
                who: Self.preferredWho(
                    candidates: mapped.map(\.who) + (mapped.count > 1 ? [wire.who] : []),
                    transcript: MeetingNameMatcher(text: normalized),
                    isOwnName: isOwnName
                ),
                topic: wire.topic
            )
        )
    }

    /// The usable "who" named by the most chunks; the earliest wins a tie. Usable means
    /// said in the transcript, short, capitalized like a name, and not the user's own.
    static func preferredWho(
        candidates: [String?],
        transcript: MeetingNameMatcher,
        isOwnName: (String) -> Bool
    ) -> String? {
        var votes: [String: (name: String, count: Int, firstIndex: Int)] = [:]
        for (index, candidate) in candidates.enumerated() {
            guard let name = titlePart(candidate),
                  isUsableWho(name),
                  transcript.mentions(name),
                  !isOwnName(name) else { continue }
            let key = MeetingNameMatcher.key(name)
            if let existing = votes[key] {
                votes[key] = (existing.name, existing.count + 1, existing.firstIndex)
            } else {
                votes[key] = (name, 1, index)
            }
        }
        return votes.values.max { lhs, rhs in
            lhs.count != rhs.count ? lhs.count < rhs.count : lhs.firstIndex > rhs.firstIndex
        }?.name
    }

    /// A name said in at least half of the user's other meetings is their own company
    /// or their own name, not who a particular meeting was with.
    static func isOwnName(_ name: String, otherMeetings: [MeetingNameMatcher]) -> Bool {
        guard otherMeetings.count >= 3 else { return false }
        let mentions = otherMeetings.reduce(0) { $0 + ($1.mentions(name) ? 1 : 0) }
        return mentions * 2 >= otherMeetings.count
    }

    private static func isUsableWho(_ name: String) -> Bool {
        let words = name.split(separator: " ")
        guard words.count <= 4, !isGenericParticipant(name) else { return false }
        // "Healthcare customers" or "Live Kit team" describe a group; they don't name it.
        let groupNouns: Set<String> = [
            "customers", "clients", "users", "team", "teams", "people", "folks", "side", "group", "organization"
        ]
        if let last = words.last, groupNouns.contains(last.lowercased()) { return false }
        // A name has a capitalized word other than "The", "Our"…, so a sentence the
        // model echoed back ("The other side of the meeting") doesn't count.
        let fillers: Set<String> = ["the", "a", "an", "our", "their", "other", "this", "that"]
        return words.contains { word in
            word.first?.isUppercase == true && !fillers.contains(word.lowercased())
        }
    }

    /// "Who — topic", e.g. "Acme — pricing follow-up". The who part must be said in
    /// the transcript, so a guessed company never reaches the title; a topic alone
    /// still beats a timestamp.
    static func meetingTitle(who: String?, topic: String?) -> String? {
        let who = titlePart(who).flatMap { isGenericParticipant($0) ? nil : $0 }
        // A long "topic" is a sentence, not a name.
        let topic = titlePart(topic).flatMap { part in
            part.split(separator: " ").count <= 8 ? part : nil
        }
        switch (who, topic) {
        case let (who?, topic?): return "\(who) — \(topic)"
        case let (who?, nil): return who
        case let (nil, topic?): return topic
        case (nil, nil): return nil
        }
    }

    private static func titlePart(_ value: String?) -> String? {
        guard let value else { return nil }
        let collapsed = value
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’.,:;!-–— "))
        guard !collapsed.isEmpty, collapsed.count <= 60,
              !["null", "none", "unknown", "n/a"].contains(collapsed.lowercased()) else {
            return nil
        }
        return collapsed
    }

    /// Transcripts are written as "Speaker 1: …", so those labels are always "grounded".
    private static func isGenericParticipant(_ value: String) -> Bool {
        let lowered = value.lowercased()
        let generic: Set<String> = [
            "me", "you", "us", "we", "everyone", "team", "the team", "group", "company",
            "customer", "customers", "client", "clients", "partner", "partners", "host", "guest", "guests"
        ]
        if generic.contains(lowered) { return true }
        return lowered.range(of: #"^(speaker|s)\s*\d+$"#, options: .regularExpression) != nil
    }

    private func generateValidated(prompt: String) async throws -> WireInsights {
        var lastError: Error?
        for attempt in 0..<2 {
            let request = attempt == 0
                ? prompt
                : prompt + "\nYour prior answer was invalid. Return only one valid JSON object with every required field."
            let response = try await inference.generate(prompt: request)
            do {
                return try Self.decode(response)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? LocalMeetingModelError.invalidModelOutput("unknown schema error")
    }

    private static func decode(_ response: String) throws -> WireInsights {
        guard let first = response.firstIndex(of: "{"),
              let last = response.lastIndex(of: "}"),
              first <= last,
              let data = String(response[first...last]).data(using: .utf8) else {
            throw LocalMeetingModelError.invalidModelOutput("no JSON object")
        }
        do {
            return try JSONDecoder().decode(WireInsights.self, from: data)
        } catch {
            throw LocalMeetingModelError.invalidModelOutput(error.localizedDescription)
        }
    }

    private static func explicitlyGrounded(_ value: String?, in transcript: String) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              transcript.localizedCaseInsensitiveContains(value) else {
            return nil
        }
        return value
    }

    static func chunks(_ text: String, limit: Int) -> [String] {
        guard text.count > limit else { return [text] }
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let proposedEnd = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
            var end = proposedEnd
            if proposedEnd < text.endIndex,
               let boundary = text[start..<proposedEnd].lastIndex(where: { $0 == "\n" || $0 == "." }) {
                end = text.index(after: boundary)
            }
            result.append(String(text[start..<end]))
            start = end
        }
        return result
    }
}
