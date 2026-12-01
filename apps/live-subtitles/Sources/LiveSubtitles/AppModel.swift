import Foundation
import SwiftUI
import Translation
import WhisperKit

/// One piece of speech on screen: the words as spoken, and their translation once it arrives.
struct Caption: Identifiable, Equatable {
    let id: Int
    /// Grows while the utterance is being spoken; text is only ever appended.
    var original: String
    /// Nil while the translation is still on its way.
    var translation: String?
    /// False when the speech is already in the subtitle language, or can't be translated.
    var isTranslated = true
}

private struct TranslationRequest {
    let captionID: Int
    let text: String
}

struct LanguageOption: Identifiable, Hashable {
    let id: String
    let name: String
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    static let automatic = "auto"

    // MARK: Settings

    /// Whisper language code of the audio, or `automatic` to detect it utterance by utterance.
    @Published var audioLanguageID: String { didSet { save(audioLanguageID, "audioLanguage") } }
    @Published var targetLanguageID: String {
        didSet {
            save(targetLanguageID, "targetLanguage")
            if targetLanguageID != oldValue { resetTranslation() }
        }
    }
    @Published var pace: SubtitlePace { didSet { save(pace.rawValue, "pace") } }
    @Published var fontSize: Double { didSet { save(fontSize, "fontSize") } }

    // MARK: State

    @Published private(set) var isRunning = false
    /// A note on the overlay, right after launch, pointing at the menu bar icon.
    @Published private(set) var showsLaunchHint = false
    @Published private(set) var isStarting = false
    @Published private(set) var status = "대기 중"
    /// The boxes on screen, oldest first; at most `maxCaptions`.
    @Published private(set) var captions: [Caption] = []
    /// The latest recognized speech, shown in the menu bar panel so a silent overlay can be diagnosed.
    @Published private(set) var heardText = ""
    /// Loudest captured sample over the last half second; nil until audio buffers start arriving.
    @Published private(set) var audioLevel: Float?
    @Published private(set) var recognitionError = ""
    /// Spoken languages (Whisper codes) that need a translation session; the overlay keeps one open for each.
    /// Only languages whose pack is installed get here, because the overlay cannot show a download prompt.
    @Published private(set) var translationSources: [String] = []
    /// Spoken languages whose translation pack has to be downloaded first; the download window asks for each.
    @Published private(set) var pendingDownloads: [String] = []
    /// Why a spoken language is shown without translation after its pack download failed. Kept apart from
    /// `recognitionError`, which every recognized word clears: this has to stay readable until captions stop.
    @Published private(set) var downloadError = ""

    let audioOptions: [LanguageOption]
    let targetOptions: [LanguageOption]

    private let capture = AudioCapture()
    private var whisper: WhisperKit?
    private var transcriber: WhisperTranscriber?
    private var clearTask: Task<Void, Never>?

    /// Open translation sessions by spoken language. The id tells a restarted session's stream from the one it replaced.
    private var streams: [String: (id: Int, continuation: AsyncStream<TranslationRequest>.Continuation)] = [:]
    private var nextStreamID = 0
    /// Speech waiting for its language's translation session to come up.
    private var backlog: [String: [TranslationRequest]] = [:]
    private var nextCaptionID = 0
    /// The utterance still being spoken and the box that shows it.
    private var liveCaption: (utterance: Int, captionID: Int)?
    private var checking: Set<String> = []
    private var untranslatable: Set<String> = []
    /// The part of `untranslatable` that is only missing its pack (download declined or failed). Unlike an
    /// unsupported pair this can change, so these languages are asked about again when captions restart.
    private var declined: Set<String> = []
    /// Bumped when the subtitle language changes or captions stop, so that answers still on their way
    /// about the previous language pair or the previous run are dropped.
    private var translationEpoch = 0

    private static let audioLanguageIDs = [
        "en", "ko", "ja", "zh", "es", "fr", "de", "it", "pt", "ru",
        "ar", "hi", "id", "th", "vi", "tr", "pl", "nl", "uk",
    ]
    private static let targetLanguageIDs = [
        "ko", "en", "ja", "zh-Hans", "zh-Hant", "es", "fr", "de", "it", "pt", "ru",
        "ar", "hi", "id", "th", "vi", "tr", "pl", "nl", "uk",
    ]
    private static let maxBacklog = 3
    static let maxCaptions = 2

    private init() {
        let defaults = UserDefaults.standard
        let display = Locale.current
        func option(_ id: String) -> LanguageOption {
            LanguageOption(id: id, name: display.localizedString(forIdentifier: id) ?? id)
        }
        audioOptions = [LanguageOption(id: Self.automatic, name: "자동 감지")] + Self.audioLanguageIDs.map(option)
        targetOptions = Self.targetLanguageIDs.map(option)

        let savedAudio = defaults.string(forKey: "audioLanguage") ?? Self.automatic
        audioLanguageID = audioOptions.contains { $0.id == savedAudio } ? savedAudio : Self.automatic
        targetLanguageID = defaults.string(forKey: "targetLanguage") ?? "ko"
        pace = defaults.string(forKey: "pace").flatMap { SubtitlePace(rawValue: $0) } ?? .balanced
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 32
    }

    func showLaunchHint() {
        showsLaunchHint = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            self?.showsLaunchHint = false
        }
    }

    private func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    // MARK: Languages

    private var targetLanguage: Locale.Language {
        Locale.Language(identifier: targetLanguageID)
    }

    /// A Whisper language code in the form the Translation framework expects.
    private func language(for source: String) -> Locale.Language {
        Locale.Language(identifier: source == "zh" ? "zh-Hans" : source)
    }

    private func isTargetLanguage(_ source: String) -> Bool {
        language(for: source).languageCode == targetLanguage.languageCode
    }

    /// Nil when that language is already the subtitle language (plain captions, no translation).
    func translationConfiguration(from source: String) -> TranslationSession.Configuration? {
        isTargetLanguage(source) ? nil : .init(source: language(for: source), target: targetLanguage)
    }

    /// Forgets everything known about translating into the previous subtitle language. A language that was
    /// installed for the old target may need a download for the new one, so every spoken language is
    /// evaluated again on its next utterance.
    private func resetTranslation() {
        translationEpoch += 1
        // Sessions for the old pair must not receive anything more; their views go away with `translationSources`.
        for stream in streams.values { stream.continuation.finish() }
        streams = [:]
        translationSources = []
        pendingDownloads = []
        untranslatable = []
        declined = []
        downloadError = ""
        backlog = [:]
        checking = []
    }

    // MARK: Start / stop

    func toggle() {
        if isRunning {
            Task { await stop() }
        } else if !isStarting {
            Task { await start() }
        }
    }

    private func start() async {
        showsLaunchHint = false
        isStarting = true
        defer { isStarting = false }

        let whisper: WhisperKit
        do {
            whisper = try await loadWhisper()
        } catch {
            status = "음성 인식 모델을 준비하지 못했습니다. 인터넷 연결을 확인하고 다시 시도해 주세요. (\(error.localizedDescription))"
            return
        }

        let transcriber = WhisperTranscriber(
            whisper: whisper, language: audioLanguageID == Self.automatic ? nil : audioLanguageID, pace: pace)
        transcriber.onUpdate = { [weak self] update in
            MainActor.assumeIsolated { self?.received(update) }
        }
        transcriber.onError = { [weak self] message in
            MainActor.assumeIsolated { self?.recognitionError = message }
        }
        capture.onAudio = { [transcriber] samples in transcriber.append(samples) }
        capture.onLevel = { [weak self] level in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.audioLevel = level
            }
        }
        capture.onStop = { [weak self] error in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                await self.stop()
                self.status = "오디오 캡처가 중단되었습니다: \(error.localizedDescription)"
            }
        }

        do {
            try await capture.start()
        } catch {
            status = "시스템 오디오를 캡처할 수 없습니다. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 허용한 뒤 앱을 다시 실행해 주세요. (\(error.localizedDescription))"
            return
        }
        transcriber.start()
        self.transcriber = transcriber
        isRunning = true
        status = "듣는 중"
    }

    /// Downloads the Whisper model on first use (several hundred MB) and loads it; later calls reuse it.
    private func loadWhisper() async throws -> WhisperKit {
        if let whisper { return whisper }

        let model = WhisperKit.recommendedModels().default
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LiveSubtitles", isDirectory: true)
        let folderKey = "whisperModelFolder.\(model)"

        var folder = UserDefaults.standard.string(forKey: folderKey)
        if folder.map(FileManager.default.fileExists(atPath:)) != true {
            status = "음성 인식 모델 다운로드 중…"
            let url = try await WhisperKit.download(variant: model, downloadBase: base) { progress in
                let percent = Int(progress.fractionCompleted * 100)
                Task { @MainActor [weak self] in self?.status = "음성 인식 모델 다운로드 중… \(percent)%" }
            }
            folder = url.path
            UserDefaults.standard.set(url.path, forKey: folderKey)
        }

        status = "음성 인식 모델 불러오는 중… (처음에는 몇 분 걸릴 수 있습니다)"
        do {
            let whisper = try await WhisperKit(WhisperKitConfig(
                model: model, downloadBase: base, modelFolder: folder, verbose: false, prewarm: false, load: true,
                download: false))
            self.whisper = whisper
            return whisper
        } catch {
            // Possibly an incomplete download; fetch it again next time.
            UserDefaults.standard.removeObject(forKey: folderKey)
            throw error
        }
    }

    private func stop() async {
        isRunning = false
        transcriber?.stop()
        transcriber = nil
        // Nobody is waiting for a download any more: its window closes, and an answer that is still on its
        // way must not report into the next run. A pack that was declined or failed may be installed by
        // then (the message points to System Settings), so those languages are evaluated again.
        translationEpoch += 1
        checking = []
        pendingDownloads = []
        untranslatable.subtract(declined)
        declined = []
        downloadError = ""
        await capture.stop()
        clearTask?.cancel()
        backlog = [:]
        liveCaption = nil
        heardText = ""
        audioLevel = nil
        recognitionError = ""
        captions = []
        status = "대기 중"
    }

    // MARK: Subtitles

    private func received(_ update: WhisperTranscriber.Update) {
        guard isRunning, !update.text.isEmpty else { return }
        let source = update.language
        heardText = update.text
        recognitionError = ""

        // The original words go on screen as they are recognized; the translation is filled in underneath
        // once the utterance is complete.
        let translates = !isTargetLanguage(source) && !untranslatable.contains(source)
        let captionID: Int
        if let live = liveCaption, live.utterance == update.id,
           let index = captions.firstIndex(where: { $0.id == live.captionID }) {
            // More words of the utterance already on screen: its box grows, nothing moves.
            if captions[index].original != update.text { captions[index].original = update.text }
            captionID = live.captionID
        } else {
            nextCaptionID += 1
            captionID = nextCaptionID
            captions = Array((captions + [Caption(id: captionID, original: update.text, isTranslated: translates)])
                .suffix(Self.maxCaptions))
        }
        if update.finalText == nil {
            liveCaption = (utterance: update.id, captionID: captionID)
        } else {
            liveCaption = nil
        }
        scheduleClear()
        // Only complete utterances are translated: fragments translated out of context read badly.
        guard let text = update.finalText, translates else { return }
        let request = TranslationRequest(captionID: captionID, text: text)

        if let stream = streams[source] {
            stream.continuation.yield(request)
            return
        }

        backlog[source] = Array(((backlog[source] ?? []) + [request]).suffix(Self.maxBacklog))
        guard !translationSources.contains(source), !pendingDownloads.contains(source), !checking.contains(source)
        else { return }
        // A language heard once in the middle of another is usually a misdetection; wait for a second utterance.
        if !translationSources.isEmpty, backlog[source]?.count == 1 { return }

        checking.insert(source)
        let epoch = translationEpoch
        Task {
            let availability = await LanguageAvailability().status(from: language(for: source), to: targetLanguage)
            // The subtitle language changed meanwhile: this answer is about the old pair.
            guard epoch == translationEpoch else { return }
            checking.remove(source)
            if availability == .unsupported {
                markUntranslatable(source)
            } else if availability == .installed {
                translationSources.append(source)
            } else {
                // Supported but not downloaded. The backlog is kept and translated once the pack is there.
                pendingDownloads.append(source)
            }
        }
    }

    /// Better the original words than nothing: captions of this language are shown without a translation line.
    private func markUntranslatable(_ source: String) {
        untranslatable.insert(source)
        for request in backlog.removeValue(forKey: source) ?? [] {
            guard let index = captions.firstIndex(where: { $0.id == request.captionID }) else { continue }
            captions[index].isTranslated = false
        }
    }

    // MARK: Language pack downloads

    /// Called by the download window once the system's download prompt for `source` is over.
    /// - Parameter accepted: false when the prompt ended with an error, such as the user cancelling it.
    func finishedDownload(of source: String, accepted: Bool) async {
        let epoch = translationEpoch
        // The system may keep downloading in the background after the prompt is gone, so an accepted
        // download gets a while to show up as installed before it is given up on.
        let attempts = accepted ? 60 : 1
        var installed = false
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            let availability = await LanguageAvailability().status(from: language(for: source), to: targetLanguage)
            // Declined by closing the window, captions stopped, or the subtitle language changed: nothing
            // left to decide.
            guard epoch == translationEpoch, pendingDownloads.contains(source) else { return }
            if availability == .installed {
                installed = true
                break
            }
            // Without its window nobody is waiting any more; fall through so the language is not left pending.
            if Task.isCancelled { break }
        }

        pendingDownloads.removeAll { $0 == source }
        if installed {
            // The overlay opens the session, which translates the backlog.
            translationSources.append(source)
        } else {
            let name = Locale.current.localizedString(forIdentifier: source) ?? source
            downloadError = "\(name) 번역 언어 팩을 내려받지 못해 원문만 표시합니다. "
                + "시스템 설정 > 일반 > 언어 및 지역 > 번역 언어에서 받은 뒤 자막을 다시 시작해 주세요."
            declined.insert(source)
            markUntranslatable(source)
        }
    }

    /// The user closed the download window: treat every pending language as declined.
    func declineDownloads() {
        let sources = pendingDownloads
        pendingDownloads = []
        declined.formUnion(sources)
        for source in sources { markUntranslatable(source) }
    }

    // MARK: Captions on screen

    /// Fills in a caption's translation, in the box that already shows its original words.
    /// Boxes only move when something new is said: the new box enters at the bottom and pushes the others up.
    private func show(_ translation: String, for captionID: Int) {
        guard let index = captions.firstIndex(where: { $0.id == captionID }) else { return }
        captions[index].translation = translation
        scheduleClear()
    }

    /// Clears the screen once the audio has been quiet for a while. Longer captions stay longer, so there
    /// is time to read them; called on every update, so a box does not expire while words keep coming.
    private func scheduleClear() {
        clearTask?.cancel()
        // The timer clears every box, so it is the longest visible text that needs the reading time:
        // the translation that just arrived may belong to the upper box.
        let letters = captions
            .map { ($0.translation ?? $0.original).filter { $0.isLetter || $0.isNumber }.count }
            .max() ?? 0
        let lifetime = min(max(4, 2.5 + Double(letters) * 0.07), 10)
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled, let self else { return }
            // The box of an utterance still being spoken stays: its next update would otherwise bring the
            // words already read back as a new box. The update that finishes it arms this timer again.
            let live = self.liveCaption?.captionID
            self.captions.removeAll { $0.id != live }
        }
    }

    // MARK: Translation

    /// Translates everything spoken in one language, for as long as the session SwiftUI provided is valid.
    ///
    /// The session is hosted by the click-through overlay, where a download prompt could not be answered, so
    /// nothing here may trigger one: only languages already installed are started (see `pendingDownloads`).
    func runTranslation(with session: TranslationSession, from source: String) async {
        let (stream, continuation) = AsyncStream<TranslationRequest>.makeStream()
        nextStreamID += 1
        let id = nextStreamID
        streams[source] = (id, continuation)
        defer { if streams[source]?.id == id { streams[source] = nil } }
        for request in backlog.removeValue(forKey: source) ?? [] { continuation.yield(request) }

        for await request in stream {
            // A box that already left must not hold up the one that is visible.
            guard captions.contains(where: { $0.id == request.captionID }) else { continue }
            do {
                let response = try await session.translate(request.text)
                guard isRunning else { continue }
                show(response.targetText, for: request.captionID)
            } catch {
                if Task.isCancelled { break }
                recognitionError = "번역 오류: \(error.localizedDescription)"
            }
        }
    }
}
