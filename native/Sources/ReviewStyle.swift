import AppKit
import PDFKit
import SwiftUI

/// Semantic system colors follow the user's appearance and accent settings.
enum ReviewStyle {
    static let panel = Color(nsColor: .windowBackgroundColor)
    static let textSurface = Color(nsColor: .textBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 11)
    static let heading = Font.system(size: 13, weight: .semibold)
}

struct ReviewSearchField: NSViewRepresentable {
    @Binding var text: String
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField(frame: .zero)
        field.placeholderString = "コメントを検索"
        field.controlSize = .small
        field.font = .systemFont(ofSize: 12)
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel("コメントを検索")
        field.setAccessibilityIdentifier("review.comments.search")
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ReviewSearchField
        init(_ parent: ReviewSearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { parent.text = field.stringValue }
        }
    }
}

@MainActor
struct ReviewPageNavigator: View {
    @ObservedObject var navigation: PDFReviewNavigation

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("ページ").font(ReviewStyle.heading)
                Spacer()
                Text("\(navigation.pageCount)").font(ReviewStyle.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 14).frame(height: 42)
            Divider()
            NativePDFThumbnails(pdfView: navigation.pdfView)
                .accessibilityLabel("PDFのページ一覧")
                .accessibilityIdentifier("review.pages")
        }
        .background(ReviewStyle.panel)
    }
}

/// PDFKit owns thumbnail rendering, selection and scrolling to the live PDF.
private struct NativePDFThumbnails: NSViewRepresentable {
    let pdfView: PDFView?
    func makeNSView(context: Context) -> PDFThumbnailView {
        let thumbnails = PDFThumbnailView(frame: .zero)
        thumbnails.thumbnailSize = NSSize(width: 100, height: 140)
        thumbnails.backgroundColor = .windowBackgroundColor
        thumbnails.pdfView = pdfView
        return thumbnails
    }
    func updateNSView(_ thumbnails: PDFThumbnailView, context: Context) {
        if thumbnails.pdfView !== pdfView { thumbnails.pdfView = pdfView }
    }
}
