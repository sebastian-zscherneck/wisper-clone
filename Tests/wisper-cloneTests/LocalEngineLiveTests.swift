import Foundation
import Testing
@testable import wisper_clone

/// Runs the real on-device models. Off by default because it needs the downloaded
/// Parakeet model and Apple Intelligence:
///
///     WISPER_LIVE_AUDIO=/path/to/speech.m4a Scripts/run-tests.sh
private let liveAudioPath = ProcessInfo.processInfo.environment["WISPER_LIVE_AUDIO"]

/// The boosting check speaks its own German test sentences with the system voice "Anna":
///
///     WISPER_LIVE_BOOST_CHECK=1 Scripts/run-tests.sh
private let liveBoostCheck = ProcessInfo.processInfo.environment["WISPER_LIVE_BOOST_CHECK"] != nil

/// Serialized: the models share the Neural Engine, so parallel runs distort the timings.
@Suite(.serialized)
struct LocalEngineLiveTests {
    @Test(.enabled(if: liveAudioPath != nil))
    func liveLocalEngine_transcribesAndCleansUp() async throws {
        let audioURL = URL(fileURLWithPath: try #require(liveAudioPath))
        let clock = ContinuousClock()

        let transcriber = LocalTranscriptionClient()
        let loadStart = clock.now
        try await transcriber.prepare()
        print("LIVE model load: \(clock.now - loadStart)")

        let transcribeStart = clock.now
        let raw = try await transcriber.transcribe(fileURL: audioURL, apiKey: "", model: "", prompt: nil, language: nil)
        print("LIVE transcript (\(clock.now - transcribeStart)): \(raw)")
        #expect(!raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let builder = CleanupPromptBuilder()
        for level in [CleanupLevel.light, .medium, .high] {
            let systemPrompt = builder.buildLocalSystemPrompt(level: level)
            let cleanupStart = clock.now
            let polished = try await AppleIntelligenceChatClient().complete(
                systemPrompt: systemPrompt,
                userMessage: builder.buildLocalCleanupUserMessage(transcript: raw),
                model: "",
                apiKey: ""
            )
            print("LIVE cleanup \(level.rawValue) (\(clock.now - cleanupStart)): \(polished)")
            #expect(!polished.isEmpty)
        }
    }

    /// Compares the selectable speech models with and without dictionary boosting, and times
    /// the rule-based cleanup. `WISPER_LIVE_VOCAB` is a comma-separated dictionary.
    @Test(.enabled(if: liveAudioPath != nil))
    func liveLocalEngine_comparesSpeechModelsAndBoosting() async throws {
        let audioURL = URL(fileURLWithPath: try #require(liveAudioPath))
        let vocabulary = (ProcessInfo.processInfo.environment["WISPER_LIVE_VOCAB"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let clock = ContinuousClock()
        let transcriber = LocalTranscriptionClient()

        for model in LocalSpeechModel.allCases {
            for terms in [[], vocabulary] where terms.isEmpty || !vocabulary.isEmpty {
                await transcriber.configure(model: model, vocabulary: terms)
                let loadStart = clock.now
                try await transcriber.prepare()
                let loadDuration = clock.now - loadStart

                let transcribeStart = clock.now
                let raw = try await transcriber.transcribe(fileURL: audioURL, apiKey: "", model: "", prompt: nil, language: nil)
                let label = "\(model.rawValue) boost=\(!terms.isEmpty)"
                print("LIVE \(label) load=\(loadDuration) transcribe=\(clock.now - transcribeStart): \(raw)")
                #expect(!raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                let cleanupStart = clock.now
                let tidied = FillerRemover.clean(raw)
                print("LIVE \(label) rules cleanup=\(clock.now - cleanupStart)")
                #expect(!tidied.isEmpty)
            }
        }
    }

    /// Dictionary boosting once turned "gestrichen werden" into "gestrichen Bitwarden" and
    /// "die Secrets" into "ClientSecret". Ordinary words must survive, and a real mishearing
    /// of a term ("bitwarten") must still be corrected.
    @Test(.enabled(if: liveBoostCheck))
    func liveLocalEngine_boostingLeavesOrdinaryWordsAlone() async throws {
        let dictionary = ["Claude", "Bitwarden", "ClientSecret", "Launch", "Flow Bar", "Wispr Flow", "Handoff"]
        let transcriber = LocalTranscriptionClient()
        await transcriber.configure(model: .parakeetUltra, vocabulary: dictionary)
        try await transcriber.prepare()

        let ordinary = try speak("""
            Ich glaube, das muss besser ausgearbeitet werden. Der letzte Teil kann einfach gestrichen werden. \
            Wir würden die Location gerne nehmen. Guck auch, ob das für die Secrets passt.
            """)
        defer { try? FileManager.default.removeItem(at: ordinary) }
        let ordinaryText = try await transcriber.transcribe(fileURL: ordinary, apiKey: "", model: "", prompt: nil, language: nil)
        print("LIVE boost check, ordinary words: \(ordinaryText)")
        for term in dictionary {
            #expect(!ordinaryText.contains(term), "\(term) replaced an ordinary word")
        }

        // Without boosting the speech model writes "bitwarten" here.
        let named = try speak("Ich nutze Bitwarden für die Secrets.")
        defer { try? FileManager.default.removeItem(at: named) }
        let namedText = try await transcriber.transcribe(fileURL: named, apiKey: "", model: "", prompt: nil, language: nil)
        print("LIVE boost check, dictionary term: \(namedText)")
        #expect(namedText.contains("Bitwarden"))
    }

    /// Synthesizes German speech into a temporary audio file.
    private func speak(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisper-live-\(UUID().uuidString).aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Anna", "-o", url.path, text]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0, "the system voice Anna is not installed")
        return url
    }
}
