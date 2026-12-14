import AppKit
import SwiftUI

@MainActor
struct TextEditSheet: View {
    @ObservedObject var model: ReviewModel
    @FocusState private var editorFocused: Bool

    private var sheetSize: CGSize {
        let available = NSApp.mainWindow?.contentLayoutRect.size ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 960, height: 700)
        let unsupported = !model.textEditLoading && model.textEditPreparation?.supported != true
        return CGSize(width: min(760, max(620, available.width - 80)), height: unsupported ? 400 : min(620, max(500, available.height - 70)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "pencil.line").font(.system(size: 22)).foregroundStyle(ReviewStyle.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("文章を直接修正").font(.headline)
                    Text("原稿に保存します。PDFへの反映は「PDFを更新」でまとめて行えます。")
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                }
                Spacer()
            }
            .padding(20).background(ReviewStyle.toolbar)
            Divider()
            if model.textEditLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("原稿の編集位置を確認しています…").font(ReviewStyle.body)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let prepared = model.textEditPreparation, prepared.supported, let original = prepared.original {
                editor(original: original, preparation: prepared)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Label("選択した文章は直接修正できません", systemImage: "info.circle")
                        .font(ReviewStyle.heading)
                    if !model.textEditSelectedText.isEmpty {
                        ScrollView {
                            Text(model.textEditSelectedText).font(ReviewStyle.body).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        }
                        .frame(height: 64)
                        .background(ReviewStyle.textSurface, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("選択した文章")
                    }
                    Text(model.textEditPreparation?.reason ?? "対象の文章を確認できませんでした。画面を閉じて文章を選び直してください。")
                        .font(ReviewStyle.body).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("数式や対応する原稿が特定できない箇所は、「範囲でコメント」で修正を依頼できます。")
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                }
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if let error = model.textEditError {
                ScrollView {
                    Text(error).font(ReviewStyle.caption).foregroundStyle(ReviewStyle.danger).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 44).padding(.horizontal, 20).padding(.bottom, 8)
                .accessibilityIdentifier("textEdit.error")
            }
            if model.textEditDiscardConfirmation { discardConfirmation }
            Divider()
            HStack(spacing: 10) {
                if model.textEditSaving {
                    ProgressView().controlSize(.small)
                    Text("原稿を保存しています…").font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                }
                Spacer()
                Button(model.textEditPreparation?.supported == true ? "キャンセル" : "閉じる") { model.requestCloseTextEdit() }
                    .keyboardShortcut(.cancelAction).disabled(model.textEditSaving)
                    .accessibilityIdentifier("textEdit.close")
                if model.textEditPreparation?.supported == true {
                    Button("原稿に保存") { model.saveTextEdit() }
                        .buttonStyle(ReviewPrimaryButtonStyle())
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!model.canApplyTextEdit || model.textEditDiscardConfirmation)
                        .accessibilityIdentifier("textEdit.save")
                }
            }
            .padding(16).background(ReviewStyle.toolbar)
        }
        .frame(width: sheetSize.width, height: sheetSize.height)
        .background(ReviewStyle.panel)
        .reviewTheme()
        .interactiveDismissDisabled(true)
        .onChange(of: model.textEditPreparation?.id) { _ in editorFocused = model.textEditPreparation?.supported == true }
    }

    private func editor(original: String, preparation: TextEditPreparation) -> some View {
        GeometryReader { viewport in
          ScrollView {
           VStack(alignment: .leading, spacing: 9) {
            if let file = preparation.file {
                Text(file + (preparation.line.map { ":\($0)" } ?? ""))
                    .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText).lineLimit(1).truncationMode(.middle)
            }
            Text("現在の原稿").font(ReviewStyle.heading)
            ScrollView {
                Text(original).font(ReviewStyle.body).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(10)
            }
            .frame(height: 90)
            .background(ReviewStyle.textSurface, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("textEdit.original")
            Text("変更後").font(ReviewStyle.heading)
            TextEditor(text: $model.textEditReplacement)
                .font(ReviewStyle.body).scrollContentBackground(.hidden)
                .padding(7).frame(height: max(130, viewport.size.height - 240))
                .background(ReviewStyle.textSurface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ReviewStyle.separator))
                .focused($editorFocused).disabled(model.textEditSaving)
                .accessibilityLabel("変更後の文章")
                .accessibilityIdentifier("textEdit.replacement")
            Text("数式やLaTeX命令は編集できません。文章を空にする削除には対応していません。")
                .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
        }
        .padding(20)
          }
        }
        .onAppear { editorFocused = true }
    }

    private var discardConfirmation: some View {
        HStack(spacing: 10) {
            Text("未保存の変更を破棄しますか？").font(ReviewStyle.caption)
            Spacer(minLength: 8)
            Button("編集を続ける") { model.textEditDiscardConfirmation = false }
                .accessibilityIdentifier("textEdit.continue")
            Button("変更を破棄して閉じる", role: .destructive) { model.discardTextEdit() }
                .accessibilityIdentifier("textEdit.discard")
        }
        .controlSize(.small).padding(12)
        .background(ReviewStyle.warning.opacity(0.08))
    }
}
