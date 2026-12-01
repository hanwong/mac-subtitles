import AppKit
import SwiftUI
import Translation

/// The panel under the menu bar icon: start/stop, settings and what is being heard.
///
/// It only exists while it is open, so nothing that has to keep running may live here; the translation
/// sessions are hosted by `SubtitleView` instead.
struct ControlView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(model.isRunning ? "자막 중지" : "자막 시작") { model.toggle() }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isStarting)
            Text(model.status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.isRunning {
                LabeledContent("오디오 입력", value: audioInputDescription)
                if !model.recognitionError.isEmpty {
                    LabeledContent("오류") {
                        Text(model.recognitionError)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                if !model.downloadError.isEmpty {
                    LabeledContent("번역") {
                        Text(model.downloadError)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                LabeledContent("인식된 음성") {
                    Text(model.heardText.isEmpty ? "(아직 없음)" : model.heardText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.head)
                }
            }

            Divider()
            Picker("오디오 언어", selection: $model.audioLanguageID) {
                ForEach(model.audioOptions) { Text($0.name).tag($0.id) }
            }
            .disabled(model.isRunning || model.isStarting)

            Picker("자막 언어", selection: $model.targetLanguageID) {
                ForEach(model.targetOptions) { Text($0.name).tag($0.id) }
            }

            Picker("자막 속도", selection: $model.pace) {
                ForEach(SubtitlePace.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.isRunning || model.isStarting)

            LabeledContent("글자 크기") {
                Slider(value: $model.fontSize, in: 16...72, step: 2)
                Text("\(Int(model.fontSize))").monospacedDigit().frame(width: 28, alignment: .trailing)
            }

            Divider()
            Button("종료") { NSApp.terminate(nil) }
        }
        .padding(16)
        .frame(width: 360)
    }
}

extension ControlView {
    /// Tells apart "no audio is reaching the app" from "audio arrives but nothing is recognized".
    fileprivate var audioInputDescription: String {
        guard let level = model.audioLevel else { return "수신 안 됨" }
        return level < 0.001 ? "무음" : "소리 감지됨 (\(Int((level * 100).rounded()))%)"
    }
}

/// Content of the click-through overlay pinned to the bottom of the screen: up to two stacked boxes, each
/// with the words as spoken and, under them, the translation. The newest box is at the bottom.
///
/// The overlay is on screen from launch to quit, which is why it also hosts the translation sessions.
///
/// The boxes form a fixed-width, left-aligned column. The original line grows while someone speaks, and
/// centred or content-hugging boxes would slide sideways with every word, moving text already read.
struct SubtitleView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            // The app has no window, so say where it went; otherwise launching it looks like nothing happened.
            if model.showsLaunchHint, model.captions.isEmpty {
                Label("Live Subtitles 실행 중 — 화면 맨 위 메뉴 막대의 자막 아이콘을 눌러 시작하세요", systemImage: "captions.bubble")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.black.opacity(0.75), in: Capsule())
                    .transition(.opacity)
            }
            ForEach(model.captions) { caption in
                CaptionBox(caption: caption, fontSize: model.fontSize)
                    // A new box comes up from below; the one it pushes out leaves through the top.
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .top).combined(with: .opacity)))
            }
        }
        // About 26 characters of the big line, plus the box padding.
        .frame(maxWidth: CGFloat(model.fontSize) * 26 + 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        // Box moves and the arrival of a translation are animated. Growth of the original line is not:
        // its second line is reserved up front instead (see `CaptionBox`).
        .animation(
            .easeInOut(duration: 0.25), value: model.captions.map { [$0.id, $0.translation == nil ? 0 : 1] })
        .animation(.easeInOut(duration: 0.4), value: model.showsLaunchHint)
        // One translation session per spoken language, kept alive by the overlay. The overlay ignores the
        // mouse, so these sessions must never ask for a download: `DownloadView` does that in its own window.
        .background {
            ForEach(model.translationSources, id: \.self) { source in
                Color.clear.translationTask(model.translationConfiguration(from: source)) { session in
                    await model.runTranslation(with: session, from: source)
                }
            }
        }
    }
}

private struct CaptionBox: View {
    let caption: Caption
    let fontSize: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if caption.isTranslated {
                line(caption.original, lines: 2...3)
                    .font(.system(size: fontSize * 0.6, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                // One line is reserved from the start, so the box doesn't grow when a short translation
                // arrives. It is set once, so shrinking long text a little cannot make it flicker.
                line(caption.translation ?? " ", lines: 1...3)
                    .minimumScaleFactor(0.7)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                // At full size there is no translation to fall back on, so a long utterance gets more lines.
                line(caption.original, lines: 2...4)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
    }

    /// The lower bound of `lines` is reserved even while the text is shorter. The original grows while it
    /// is spoken, and a box that got taller when it wrapped would make everything above it jump upward.
    /// The original gets no scaling and no head truncation: either would re-flow words that were already
    /// read. With the default tail truncation, text that overflows simply stops growing.
    private func line(_ text: String, lines: ClosedRange<Int>) -> some View {
        Text(text)
            .lineLimit(lines)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Content of the window that appears when a spoken language's translation pack is not on this Mac yet.
/// The system presents its download prompt on this window.
struct DownloadView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("번역 언어 팩 다운로드가 필요합니다", systemImage: "arrow.down.circle")
                .font(.headline)
            Text("\(languageNames) 음성을 자막 언어로 번역하려면 번역 언어 팩을 내려받아야 합니다. 곧 나타나는 안내에서 다운로드를 허용해 주세요. 다운로드가 끝나면 이 창은 자동으로 닫힙니다.")
                .fixedSize(horizontal: false, vertical: true)
            Text("이 창을 닫으면 해당 언어는 번역 없이 원문만 표시합니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 400, alignment: .leading)
        // One language at a time, so two system prompts never compete for the same window. `id` gives the
        // next language a fresh view, and with it a fresh session, once the first one is settled.
        .background {
            if let source = model.pendingDownloads.first {
                Color.clear
                    .translationTask(model.translationConfiguration(from: source)) { session in
                        var accepted = true
                        do {
                            // Asks for permission to download the pair and downloads it.
                            try await session.prepareTranslation()
                        } catch {
                            accepted = false
                        }
                        await model.finishedDownload(of: source, accepted: accepted)
                    }
                    .id(source)
            }
        }
    }

    private var languageNames: String {
        model.pendingDownloads
            .map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }
            .joined(separator: ", ")
    }
}
