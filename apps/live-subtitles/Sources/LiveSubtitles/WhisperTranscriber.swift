import Foundation
import WhisperKit

/// How eagerly speech is cut into pieces: shorter pieces appear sooner but give Whisper less context.
enum SubtitlePace: String, CaseIterable, Identifiable {
    case fast, balanced, accurate

    var id: String { rawValue }

    var name: String {
        switch self {
        case .fast: return "빠르게"
        case .balanced: return "보통"
        case .accurate: return "정확하게"
        }
    }

    fileprivate struct Timing {
        /// Seconds of quiet that end an utterance.
        let pause: Double
        /// The shorter pause accepted once an utterance has run for `longUtterance` seconds.
        let shortPause: Double
        /// Also the shortest utterance that may be closed at a sentence boundary without a pause.
        let longUtterance: Double
        /// Speech that never pauses is cut after this many seconds.
        let maxUtterance: Double
        /// Seconds of new audio between two interim passes over the growing utterance.
        let step: Double
    }

    fileprivate var timing: Timing {
        switch self {
        // The words are already on screen mid-utterance, so the short pause only buys an earlier translation;
        // it is kept long enough not to fall inside a word.
        case .fast: return Timing(pause: 0.3, shortPause: 0.2, longUtterance: 2, maxUtterance: 6, step: 0.6)
        case .balanced: return Timing(pause: 0.4, shortPause: 0.3, longUtterance: 3, maxUtterance: 8, step: 0.8)
        case .accurate: return Timing(pause: 0.6, shortPause: 0.4, longUtterance: 5, maxUtterance: 10, step: 1.2)
        }
    }
}

/// Continuous speech-to-text with Whisper, streamed.
///
/// One utterance is one caption box. While someone is speaking, the growing utterance is transcribed again
/// about once a second, and only the words on which two consecutive passes agree are shown. Shown text is
/// append-only: it grows forward and is never rewritten, because rewriting text that is being read makes
/// captions unreadable. An utterance finishes at a pause, or, for speech that does not pause, at a Whisper
/// segment boundary; only then is its complete text handed over for translation.
/// `append` may be called from any thread; callbacks arrive on the main thread.
final class WhisperTranscriber: @unchecked Sendable {
    struct Update {
        /// One utterance = one caption box.
        let id: Int
        /// Everything shown for this utterance so far. Only ever grows by appending.
        let text: String
        /// Whisper language code ("en", "ja", ...): detected, or the one that was requested.
        let language: String
        /// Non-nil once the utterance is finished: the complete text to translate.
        let finalText: String?
    }

    var onUpdate: ((Update) -> Void)?
    var onError: ((String) -> Void)?

    private static let sampleRate = AudioCapture.sampleRate
    /// Loudness is judged in 0.1 s frames.
    private static let frameLength = sampleRate / 10
    private static let speechThreshold: Float = 0.005
    private static let minSpeechFrames = 3
    private static let leadInFrames = 2
    /// No interim pass before 1.2 s of audio: shorter clips give Whisper too little to agree on.
    private static let minInterimSamples = sampleRate * 6 / 5
    /// Shorter decode inputs are padded with silence up to 1.5 s (see `hypothesis(for:isFinishing:)`).
    private static let minDecodeSamples = sampleRate * 3 / 2

    /// A word (or, in languages written without spaces, a character) of a transcription.
    private struct Unit {
        /// Lowercased letters and digits only, so that "so" and "So," count as the same word.
        let key: String
        /// The exact text, including the whitespace before it and the punctuation around it.
        var text: String
    }

    /// What one decode made of the utterance so far.
    private struct Hypothesis {
        var units: [Unit]
        /// Cumulative unit count after each Whisper segment.
        var segmentEnds: [Int]
        /// Start of each Whisper segment, in seconds from the start of the chunk.
        var segmentStarts: [Float]
        var language: String
        /// False when Whisper itself would have distrusted a segment.
        var reliable: Bool
    }

    private enum Step {
        case wait
        /// Transcribe a copy of the utterance so far; the audio stays in the buffer.
        case interim([Float])
        /// Transcribe the utterance for the last time. `capped`: cut at the length limit rather than at a
        /// pause; its samples are still in the buffer.
        case finish([Float], capped: Bool)
    }

    private let whisper: WhisperKit
    /// For finishing passes.
    private let options: DecodingOptions
    /// For interim passes: no retry at a higher temperature, an unsure pass simply shows nothing.
    private let interimOptions: DecodingOptions
    private let pauseFrames: Int
    private let shortPauseFrames: Int
    private let longUtterance: Int
    private let maxUtterance: Int
    private let stepSamples: Int
    private let lock = NSLock()
    private var samples: [Float] = []  // guarded by `lock`
    private var task: Task<Void, Never>?

    // Everything below is touched only from the `run()` task, which is why the class can be
    // `@unchecked Sendable` with a lock around `samples` alone.
    private var utteranceID = 0
    /// Keys of the words of the current utterance that are on screen.
    private var committed: [String] = []
    /// The text on screen for the current utterance. Only ever appended to, or reset when the utterance ends.
    private var shown = ""
    /// The last reliable interim hypothesis; words are shown once the next one repeats them.
    private var previous: Hypothesis?
    /// Auto-detect: the language of the current utterance, fixed at its first shown word.
    private var lockedLanguage: String?
    /// Auto-detect: the language of the last utterance long enough to be detected reliably.
    private var confidentLanguage: String?
    /// Buffer length when the last interim pass was taken.
    private var lastSnapshotCount = 0
    private var earliestInterim = Date.distantPast
    /// Consecutive interim passes that produced nothing usable. Not reset per utterance, so sustained
    /// music or noise decays to one pass per four steps; any pass that hears speech resets it.
    private var emptyStreak = 0

    /// - Parameter language: Whisper language code, or nil to detect it for every utterance.
    init(whisper: WhisperKit, language: String?, pace: SubtitlePace) {
        self.whisper = whisper
        // One retry at a higher temperature instead of the default five keeps hard passages from stalling.
        options = DecodingOptions(
            language: language, temperatureFallbackCount: 1, detectLanguage: language == nil, skipSpecialTokens: true)
        interimOptions = DecodingOptions(
            language: language, temperatureFallbackCount: 0, detectLanguage: language == nil, skipSpecialTokens: true)
        let timing = pace.timing
        let framesPerSecond = Double(Self.sampleRate / Self.frameLength)
        pauseFrames = Int((timing.pause * framesPerSecond).rounded())
        shortPauseFrames = Int((timing.shortPause * framesPerSecond).rounded())
        longUtterance = Int(timing.longUtterance * Double(Self.sampleRate))
        maxUtterance = Int(timing.maxUtterance * Double(Self.sampleRate))
        stepSamples = Int(timing.step * Double(Self.sampleRate))
    }

    func start() {
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func append(_ newSamples: [Float]) {
        lock.lock()
        samples.append(contentsOf: newSamples)
        lock.unlock()
    }

    private func run() async {
        while !Task.isCancelled {
            switch nextStep() {
            case .wait:
                try? await Task.sleep(for: .milliseconds(50))
            case .interim(let chunk):
                await interimPass(chunk)
            case .finish(let chunk, let capped):
                await finishPass(chunk, capped: capped)
            }
        }
    }

    // MARK: Cutting the audio

    /// What to do with the audio buffered so far.
    private func nextStep() -> Step {
        lock.lock()
        defer { lock.unlock() }

        var frames = stride(from: 0, to: samples.count - Self.frameLength + 1, by: Self.frameLength).map { start in
            var sum: Float = 0
            for index in start..<start + Self.frameLength { sum += samples[index] * samples[index] }
            return (sum / Float(Self.frameLength)).squareRoot() > Self.speechThreshold
        }
        guard let firstSpeech = frames.firstIndex(of: true) else {
            // Only silence so far: keep just enough that the start of the next word isn't clipped.
            let keep = Self.leadInFrames * Self.frameLength
            if samples.count > keep { samples.removeFirst(samples.count - keep) }
            lastSnapshotCount = 0
            // Whatever was carried over from a box closed at a boundary belongs to speech that has ended.
            if shown.isEmpty { previous = nil }
            return .wait
        }
        let leadingSilence = max(0, firstSpeech - Self.leadInFrames)
        samples.removeFirst(leadingSilence * Self.frameLength)
        frames.removeFirst(leadingSilence)
        lastSnapshotCount = max(0, lastSnapshotCount - leadingSilence * Self.frameLength)

        let trailingSilence = frames.reversed().prefix { !$0 }.count
        let neededPause = samples.count > longUtterance ? shortPauseFrames : pauseFrames
        if trailingSilence >= neededPause {
            let chunk = samples
            samples.removeAll(keepingCapacity: true)
            lastSnapshotCount = 0
            // A click or a pop, not speech. Audio in which a pass already heard words is never that:
            // it may be the short rest of a sentence after a box was closed at a boundary.
            if shown.isEmpty, previous == nil, frames.filter({ $0 }).count < Self.minSpeechFrames {
                resetUtterance()
                return .wait
            }
            return .finish(chunk, capped: false)
        }
        if samples.count >= maxUtterance {
            return .finish(samples, capped: true)
        }
        // Fewer passes while they keep coming back empty (music, noise), and none when a pause may be
        // about to complete: the finishing pass would have to wait behind it.
        if samples.count >= Self.minInterimSamples,
           samples.count - lastSnapshotCount >= stepSamples << min(emptyStreak, 2),
           Date() >= earliestInterim,
           trailingSilence < 2 {
            lastSnapshotCount = samples.count
            return .interim(samples)
        }
        return .wait
    }

    private func dropSamples(_ count: Int) {
        lock.lock()
        samples.removeFirst(min(count, samples.count))
        lock.unlock()
    }

    private func resetUtterance() {
        utteranceID += 1
        committed = []
        shown = ""
        previous = nil
        lockedLanguage = nil
        lastSnapshotCount = 0
    }

    // MARK: Passes

    /// Transcribes the utterance so far and shows the words on which this pass and the one before agree.
    private func interimPass(_ chunk: [Float]) async {
        let started = Date()
        var decoded: Hypothesis?
        do {
            decoded = try await hypothesis(for: chunk, isFinishing: false)
        } catch {
            if Task.isCancelled { return }
            report(error)
        }
        // The next pass waits half as long as this one took: at most ~2/3 duty cycle on any Mac.
        earliestInterim = Date().addingTimeInterval(max(0.25, 0.5 * Date().timeIntervalSince(started)))
        guard !Task.isCancelled, let hyp = decoded, hyp.reliable, !hyp.units.isEmpty else {
            emptyStreak += 1
            return
        }
        emptyStreak = 0

        let keys = hyp.units.map(\.key)
        var agreed = 0
        if let last = previous, last.language == hyp.language {
            agreed = zip(last.units, hyp.units).prefix(while: { $0.0.key == $0.1.key }).count
        }
        let a = Self.anchor(committed, in: keys)
        // A sentence end is required at first; an utterance that has run long takes any segment boundary.
        let anyBoundary = chunk.count >= (longUtterance + maxUtterance) / 2
        if chunk.count >= longUtterance,
           closeAtBoundary(hyp, from: a, agreed: agreed, chunk: chunk, anyBoundary: anyBoundary) {
            return
        }
        // The newest pass's last word is held back: Whisper tends to end a clip that stops mid-sentence
        // with a full stop, and shown text cannot be corrected afterwards.
        let stable = min(agreed, hyp.units.count - 1)
        if stable > a {
            shown += hyp.units[a..<stable].map(\.text).joined()
            committed = Array(keys[..<stable])
            // Detected once; switching language mid-utterance would break the agreement between passes.
            if lockedLanguage == nil { lockedLanguage = hyp.language }
            emit(finalText: nil, language: hyp.language)
        }
        previous = hyp
    }

    /// Transcribes the whole utterance one last time, appends the words not yet shown and closes the box.
    /// Unlike interim passes this is not filtered by reliability, except for short clips that have shown
    /// nothing yet: whatever Whisper heard is shown.
    private func finishPass(_ chunk: [Float], capped: Bool) async {
        var decoded: Hypothesis?
        do {
            decoded = try await hypothesis(for: chunk, isFinishing: true)
        } catch {
            if Task.isCancelled { return }
            report(error)
        }
        guard !Task.isCancelled else { return }

        if let hyp = decoded, !hyp.units.isEmpty, hyp.reliable {
            // Speech is back, so the next utterance streams at the normal step again.
            emptyStreak = 0
        } else if shown.isEmpty, chunk.count < 2 * Self.sampleRate {
            // A cough or a sound effect makes Whisper invent a phrase; don't open a box for it.
            decoded = nil
        }
        if let hyp = decoded, !hyp.units.isEmpty {
            let a = Self.anchor(committed, in: hyp.units.map(\.key))
            // A cut at the length limit usually lands mid-sentence; end the box at the last segment
            // boundary instead and leave the rest of the audio for the next box.
            if capped, closeAtBoundary(hyp, from: a, agreed: hyp.units.count, chunk: chunk, anyBoundary: true) {
                return
            }
            shown += hyp.units[a...].map(\.text).joined()
            // The translation gets this pass's complete text rather than the incrementally shown one.
            emit(finalText: Self.text(of: hyp.units[...]), language: hyp.language)
            if options.language == nil, chunk.count >= 3 * Self.sampleRate { confidentLanguage = hyp.language }
        } else if !shown.isEmpty {
            // Decode failed or came back empty, but a box is open: close it with what it shows so it
            // still gets translated.
            emit(
                finalText: shown.trimmingCharacters(in: .whitespacesAndNewlines),
                language: lockedLanguage ?? options.language ?? "en")
        }
        // Always, so that audio Whisper cannot handle is not retried forever.
        if capped { dropSamples(chunk.count) }
        resetUtterance()
    }

    /// Ends the box at a Whisper segment boundary, for speech that does not pause. Returns false when
    /// there is no boundary that is safe to cut at.
    private func closeAtBoundary(_ hyp: Hypothesis, from a: Int, agreed: Int, chunk: [Float], anyBoundary: Bool)
        -> Bool
    {
        guard hyp.segmentEnds.count >= 2 else { return false }
        var found: (units: Int, sample: Int)?
        for j in 1..<hyp.segmentEnds.count {
            let b = hyp.segmentEnds[j - 1]
            let sample = Int(hyp.segmentStarts[j] * Float(Self.sampleRate))
            // At or beyond what is on screen (closing never removes shown text), confirmed by two passes,
            // and with the next sentence already begun.
            guard b > 0, b >= a, b <= agreed, b < hyp.units.count,
                  sample > Self.sampleRate, sample < chunk.count,
                  anyBoundary || Self.endsSentence(hyp.units[b - 1].text)
            else { continue }
            found = (units: b, sample: sample)  // keep the last match
        }
        guard let boundary = found else { return false }

        shown += hyp.units[a..<boundary.units].map(\.text).joined()
        emit(finalText: Self.text(of: hyp.units[..<boundary.units]), language: hyp.language)
        let cut = Self.quietestCut(near: boundary.sample, in: chunk)
        dropSamples(cut)
        if options.language == nil, cut >= 3 * Self.sampleRate { confidentLanguage = hyp.language }
        let rest = Array(hyp.units[boundary.units...])
        resetUtterance()
        // The language lock ends with the box: speech that never pauses would otherwise never be detected
        // again. The words already heard past the boundary can be confirmed by the very next pass,
        // provided it detects the same language.
        previous = Hypothesis(units: rest, segmentEnds: [], segmentStarts: [], language: hyp.language, reliable: true)
        return true
    }

    // MARK: Decoding

    /// One Whisper pass over `chunk`, split into words.
    private func hypothesis(for chunk: [Float], isFinishing: Bool) async throws -> Hypothesis {
        var passOptions = isFinishing ? options : interimOptions
        if options.language == nil {
            // Short clips are detected unreliably; reuse the language of the last long utterance for them.
            let sticky: String? = isFinishing && chunk.count < 2 * Self.sampleRate ? confidentLanguage : nil
            if let language = lockedLanguage ?? sticky {
                passOptions.language = language
                passOptions.detectLanguage = false
            }
        }
        // WhisperKit does not decode audio of one second or less at all; pad so short answers are not lost.
        var audio = chunk
        if audio.count < Self.minDecodeSamples {
            audio.append(contentsOf: [Float](repeating: 0, count: Self.minDecodeSamples - audio.count))
        }
        let result = try await whisper.transcribe(audioArray: audio, decodeOptions: passOptions).first
        let segments = result?.segments ?? []
        let language = passOptions.language ?? result?.language ?? "en"

        // Languages written without spaces are compared character by character (WhisperKit's own list).
        let perCharacter = ["ja", "zh", "th", "yue", "lo", "my"].contains(language)
        var units: [Unit] = []
        var segmentEnds: [Int] = []
        var segmentStarts: [Float] = []
        for segment in segments {
            let piece = Self.clean(segment.text)
            if !piece.isEmpty {
                var new = Self.units(of: piece, perCharacter: perCharacter)
                // `clean` trimmed the space that separated this segment from the one before.
                if !units.isEmpty, !perCharacter, !new.isEmpty { new[0].text = " " + new[0].text }
                units.append(contentsOf: new)
            }
            segmentEnds.append(units.count)
            segmentStarts.append(segment.start)
        }
        // The thresholds at which Whisper itself retries a segment.
        let reliable = segments.allSatisfy { $0.avgLogprob > -1.0 && $0.compressionRatio < 2.4 }
        return Hypothesis(
            units: units, segmentEnds: segmentEnds, segmentStarts: segmentStarts, language: language,
            reliable: reliable)
    }

    private func emit(finalText: String?, language: String) {
        let update = Update(
            id: utteranceID, text: shown.trimmingCharacters(in: .whitespacesAndNewlines), language: language,
            finalText: finalText)
        DispatchQueue.main.async { [weak self] in self?.onUpdate?(update) }
    }

    private func report(_ error: Error) {
        let message = error.localizedDescription
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }

    // MARK: Text

    /// Splits text into words (or single characters) such that joining every unit's text gives the input back.
    private static func units(of text: String, perCharacter: Bool) -> [Unit] {
        var units: [Unit] = []
        var piece = ""
        var key = ""
        for character in text {
            if character.isLetter || character.isNumber {
                if perCharacter, !key.isEmpty {
                    units.append(Unit(key: key, text: piece))
                    piece = ""
                    key = ""
                }
                piece.append(character)
                key += character.lowercased()
            } else if character.isWhitespace {
                // Whitespace leads the next unit, so appending a unit never needs a separator.
                if !key.isEmpty {
                    units.append(Unit(key: key, text: piece))
                    piece = ""
                    key = ""
                }
                piece.append(character)
            } else {
                piece.append(character)
            }
        }
        if !key.isEmpty {
            units.append(Unit(key: key, text: piece))
        } else if !piece.isEmpty, !units.isEmpty {
            units[units.count - 1].text += piece
        }
        return units
    }

    private static func text(of units: ArraySlice<Unit>) -> String {
        units.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where the words already on screen end in a new hypothesis, even if Whisper has since revised
    /// a word or two before that point. Never more than `keys.count`.
    private static func anchor(_ committed: [String], in keys: [String]) -> Int {
        if committed.isEmpty { return 0 }
        if keys.starts(with: committed) { return committed.count }
        if committed.count >= 2 {
            // Look for the last two shown words near where they were, nearest first.
            let tail = Array(committed[(committed.count - 2)...])
            for offset in [0, -1, 1, -2, 2, -3, 3] {
                let end = committed.count + offset
                if end >= 2, end <= keys.count, Array(keys[(end - 2)..<end]) == tail { return end }
            }
        }
        return min(committed.count, keys.count)
    }

    private static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " \"'”’)]」』"))
        guard let last = trimmed.last else { return false }
        return ".!?。！？".contains(last)
    }

    /// Whisper's timestamps are only good to about 0.2 s. Returns the middle of the quietest 0.1 s within
    /// 0.3 s of `sample`, so that the cut does not land inside a word.
    private static func quietestCut(near sample: Int, in chunk: [Float]) -> Int {
        let frame = frameLength
        let lower = max(0, sample - 3 * frame)
        let upper = min(chunk.count, sample + 3 * frame)
        var best = sample
        var bestEnergy = Float.greatestFiniteMagnitude
        var start = lower
        while start + frame <= upper {
            var energy: Float = 0
            for index in start..<start + frame { energy += chunk[index] * chunk[index] }
            if energy < bestEnergy {
                bestEnergy = energy
                best = start + frame / 2
            }
            start += frame / 2
        }
        return min(max(best, 1), chunk.count)
    }

    /// Strips leftover control tokens and drops non-speech annotations such as "[Music]" or "♪".
    private static func clean(_ text: String) -> String {
        let text = text
            .replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isAnnotation = text.range(of: "^[\\[(（【♪*].*[\\])）】♪*]$", options: .regularExpression) != nil
        let hasWords = text.contains { $0.isLetter || $0.isNumber }
        return isAnnotation || !hasWords ? "" : text
    }
}
