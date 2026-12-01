import SwiftUI
import Translation

/// The settings window. It also hosts the translation session, so it must stay open while running.
struct ControlView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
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

            Section {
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
                    LabeledContent("인식된 음성") {
                        Text(model.heardText.isEmpty ? "(아직 없음)" : model.heardText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.head)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        // One translation session per spoken language, kept alive by this window.
        .background {
            ForEach(model.translationSources, id: \.self) { source in
                Color.clear.translationTask(model.translationConfiguration(from: source)) { session in
                    await model.runTranslation(with: session, from: source)
                }
            }
        }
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
/// The boxes form a fixed-width, left-aligned column. The original line grows while someone speaks, and
/// centred or content-hugging boxes would slide sideways with every word, moving text already read.
struct SubtitleView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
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
