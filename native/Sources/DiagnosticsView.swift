import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Independent of the backend so a failed service cannot prevent export.
@MainActor
enum DiagnosticsWindow {
    private static var window: NSWindow?
    private static var model: DiagnosticsViewModel?

    static func show() {
        DiagnosticsStore.shared.record("ui.action", fields: ["operation": "diagnostics.open"])
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            model?.refresh()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = DiagnosticsViewModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "診断情報を書き出す"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(ReviewStyle.window)
        window.identifier = NSUserInterfaceItemIdentifier("diagnostics.window")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 560)
        let hosting = NSHostingView(rootView: DiagnosticsView(model: model))
        // Log length must never become the window's intrinsic minimum size.
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(NSSize(width: 920, height: 720))
        window.center()
        if let visible = NSScreen.main?.visibleFrame.insetBy(dx: 20, dy: 20) {
            var frame = window.frame
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
            window.setFrame(frame, display: false)
        }
        self.window = window
        self.model = model
        model.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.refresh()
    }
}

@MainActor
final class DiagnosticsViewModel: ObservableObject {
    @Published private(set) var preview: DiagnosticsPreview?
    @Published private(set) var previewText = ""
    @Published private(set) var working = false
    @Published private(set) var error: String?
    @Published private(set) var savedURL: URL?
    @Published var reviewed = false
    weak var window: NSWindow?

    func refresh() {
        guard !working else { return }
        working = true; reviewed = false; error = nil; savedURL = nil
        Task { @MainActor in
            defer { working = false }
            do {
                let prepared = try await Task.detached(priority: .utility) {
                    let preview = try DiagnosticsStore.shared.buildPreview()
                    return (preview, preview.text)
                }.value
                preview = prepared.0
                previewText = prepared.1
            } catch {
                preview = nil
                previewText = ""
                self.error = "診断情報を準備できませんでした。保存先の空き容量とアクセス権を確認して、再度お試しください。"
            }
        }
    }

    func save() {
        guard !working, reviewed, let preview, let window else { return }
        let panel = NSSavePanel()
        panel.title = "診断ZIPを保存"
        panel.prompt = "保存"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = preview.suggestedFilename
        panel.message = "確認した診断情報を保存します。開発者には自動送信されません。"
        working = true
        panel.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                defer { self.working = false }
                guard response == .OK, let destination = panel.url else { return }
                do {
                    try await Task.detached(priority: .utility) {
                        try DiagnosticsStore.shared.export(preview, to: destination)
                    }.value
                    self.savedURL = destination
                    self.error = nil
                } catch {
                    self.error = "診断ZIPを保存できませんでした。保存先の空き容量とアクセス権を確認して、再度お試しください。"
                }
            }
        }
    }
}

@MainActor
struct DiagnosticsView: View {
    @ObservedObject var model: DiagnosticsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("開発者に渡す診断情報").font(.title2.weight(.semibold))
            Text("操作の順序・処理結果・環境情報と、対応するクラッシュレポートをまとめます。原稿・PDF・コメント本文・認証情報は収録しません。画面録画や自動送信は行いません。")
                .font(.callout).foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(ReviewStyle.warning)
                    .accessibilityIdentifier("diagnostics.error")
            }
            if let preview = model.preview {
                Text(preview.summary).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("diagnostics.summary")
                DiagnosticsTextView(text: model.previewText)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ReviewStyle.separator))
                    .accessibilityIdentifier("diagnostics.preview")
                Toggle("書き出す内容を確認しました", isOn: $model.reviewed)
                    .disabled(model.working)
                    .accessibilityIdentifier("diagnostics.reviewed")
            } else {
                Spacer()
                if model.working { ProgressView("診断情報を準備しています…").frame(maxWidth: .infinity) }
                Spacer()
            }
            if let saved = model.savedURL {
                HStack {
                    Label("診断ZIPを保存しました。必要な相手に共有してください。", systemImage: "checkmark.circle")
                        .foregroundStyle(ReviewStyle.success)
                    Spacer()
                    Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }.font(.callout)
                .accessibilityIdentifier("diagnostics.saved")
            }
            Divider()
            HStack {
                Text("端末内に直近7日・合計20MBまで保存").font(.caption).foregroundStyle(ReviewStyle.mutedText)
                Spacer()
                Button("内容を更新") { model.refresh() }.disabled(model.working)
                if model.working { ProgressView().controlSize(.small) }
                Button("診断ZIPを保存…") { model.save() }
                    .buttonStyle(ReviewPrimaryButtonStyle())
                    .disabled(model.working || model.preview == nil || !model.reviewed)
                    .accessibilityIdentifier("diagnostics.save")
            }
        }.padding(22)
            .background(ReviewStyle.window)
            .reviewTheme()
    }
}

/// NSTextView keeps long, read-only logs scrollable without a giant SwiftUI Text.
private struct DiagnosticsTextView: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = false
        scroll.appearance = NSAppearance(named: .darkAqua)
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(ReviewStyle.card)
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.isAutomaticLinkDetectionEnabled = false
        view.backgroundColor = NSColor(ReviewStyle.card)
        view.textColor = NSColor(ReviewStyle.text)
        view.insertionPointColor = NSColor(ReviewStyle.accent)
        view.selectedTextAttributes = [.backgroundColor: NSColor(ReviewStyle.selectionFill), .foregroundColor: NSColor(ReviewStyle.text)]
        view.setAccessibilityLabel("書き出す診断情報の内容")
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 640, height: proposal.height ?? 360)
    }
}
