import AppKit
import PDFKit
import SwiftUI

/// SolidCraft's cool menu surfaces with Burnt Copper reserved for primary actions.
/// Menu colors are adapted from the supplied reference; all values are sRGB.
enum ReviewStyle {
    static func nsColor(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    static let nsWindow = nsColor(0x232730)
    static let nsTitlebar = nsColor(0x1D1F26)
    static let nsToolbar = nsColor(0x272B34)
    static let nsSidebar = nsColor(0x272B34)
    static let nsCard = nsColor(0x2D323C)
    static let nsAccent = nsColor(0xFF946A)
    static let nsViewport = nsColor(0x333944)
    static let nsText = nsColor(0xE5E9F0)
    static let nsMutedText = nsColor(0xA6AFBD)

    static let window = Color(nsColor: nsWindow)
    static let toolbar = Color(nsColor: nsToolbar)
    static let sidebar = Color(nsColor: nsSidebar)
    static let sidebarSelection = Color(nsColor: nsColor(0x2A466E))
    static let menuAccent = Color(nsColor: nsColor(0x9EC5EF))
    static let card = Color(nsColor: nsCard)
    static let cardHover = Color(nsColor: nsColor(0x353C48))
    static let separator = Color(nsColor: nsColor(0x424956))
    static let selectionFill = Color(nsColor: nsColor(0x303A49))
    static let accent = Color(nsColor: nsAccent)
    static let accentHover = Color(nsColor: nsColor(0xFFAD8A))
    static let onPrimary = Color(nsColor: nsColor(0x211714))
    static let text = Color(nsColor: nsText)
    static let mutedText = Color(nsColor: nsMutedText)
    static let disabledText = Color(nsColor: nsColor(0x77808E))
    static let viewport = Color(nsColor: nsViewport)
    static let danger = Color(nsColor: nsColor(0xFF7781))
    static let warning = Color(nsColor: nsColor(0xE9C46A))
    static let success = Color(nsColor: nsColor(0x81C9AA))
    static let panel = window
    static let textSurface = card
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 11)
    static let heading = Font.system(size: 13, weight: .semibold)

    @MainActor
    static func applyWindowAppearance(_ window: NSWindow) {
        if window.appearance?.name != .darkAqua { window.appearance = NSAppearance(named: .darkAqua) }
        // The SwiftUI content paints `window`; the transparent titlebar exposes
        // the darker toolbar surface without adding views or changing its size.
        if !window.backgroundColor.isEqual(nsTitlebar) { window.backgroundColor = nsTitlebar }
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
    }
}

extension View {
    func reviewTheme() -> some View {
        foregroundStyle(ReviewStyle.text)
            .tint(ReviewStyle.accent)
            .accentColor(ReviewStyle.accent)
            .background(ReviewStyle.window)
            .preferredColorScheme(.dark)
            .environment(\.colorScheme, .dark)
            .background(ReviewWindowAppearance().frame(width: 0, height: 0).allowsHitTesting(false))
    }
}

private struct ReviewWindowAppearance: NSViewRepresentable {
    func makeNSView(context: Context) -> ThemeView { ThemeView() }
    func updateNSView(_ view: ThemeView, context: Context) { view.applyTheme() }

    final class ThemeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyTheme()
        }
        func applyTheme() {
            if let window { ReviewStyle.applyWindowAppearance(window) }
        }
    }
}

/// Keeps Button keyboard/activation semantics while using the palette for all
/// enabled, hovered, pressed and disabled states, including inactive windows.
struct ReviewPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ReviewPrimaryButtonBody(configuration: configuration)
    }
}

private struct ReviewPrimaryButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isFocused) private var isFocused
    @State private var hovered = false

    private var metrics: (horizontal: CGFloat, vertical: CGFloat, height: CGFloat) {
        switch controlSize {
        case .mini: return (6, 1, 18)
        case .small: return (8, 2, 20)
        case .large: return (14, 6, 32)
        default: return (12, 5, 28)
        }
    }

    var body: some View {
        configuration.label
            .foregroundStyle(isEnabled ? ReviewStyle.onPrimary : ReviewStyle.disabledText)
            .padding(.horizontal, metrics.horizontal)
            .padding(.vertical, metrics.vertical)
            .frame(minHeight: metrics.height)
            .background(isEnabled ? (hovered ? ReviewStyle.accentHover : ReviewStyle.accent) : ReviewStyle.cardHover,
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(ReviewStyle.accent, lineWidth: 2)
                    .padding(-3)
                    .opacity(isEnabled && isFocused ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .opacity(isEnabled && configuration.isPressed ? 0.82 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 5))
            .onHover { hovered = $0 }
    }
}

struct ReviewSearchField: NSViewRepresentable {
    @Binding var text: String
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField(frame: .zero)
        field.placeholderString = "コメントを検索"
        field.appearance = NSAppearance(named: .darkAqua)
        field.textColor = ReviewStyle.nsText
        field.backgroundColor = ReviewStyle.nsCard
        field.drawsBackground = true
        field.placeholderAttributedString = NSAttributedString(string: "コメントを検索", attributes: [.foregroundColor: ReviewStyle.nsMutedText])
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
        if let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = ReviewStyle.nsAccent
            editor.selectedTextAttributes = [.backgroundColor: ReviewStyle.nsAccent, .foregroundColor: ReviewStyle.nsColor(0x211714)]
        }
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ReviewSearchField
        init(_ parent: ReviewSearchField) { self.parent = parent }
        func controlTextDidBeginEditing(_ notification: Notification) {
            if let field = notification.object as? NSSearchField, let editor = field.currentEditor() as? NSTextView {
                editor.insertionPointColor = ReviewStyle.nsAccent
                editor.selectedTextAttributes = [.backgroundColor: ReviewStyle.nsAccent, .foregroundColor: ReviewStyle.nsColor(0x211714)]
            }
        }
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
                Text("\(navigation.pageCount)").font(ReviewStyle.caption.monospacedDigit()).foregroundStyle(ReviewStyle.mutedText)
            }.padding(.horizontal, 14).frame(height: 42)
            Rectangle().fill(ReviewStyle.separator).frame(height: 1)
            NativePDFThumbnails(pdfView: navigation.pdfView)
                .accessibilityLabel("PDFのページ一覧")
                .accessibilityIdentifier("review.pages")
        }
        .foregroundStyle(ReviewStyle.text)
        .background(ReviewStyle.sidebar)
    }
}

/// PDFKit owns thumbnail rendering, selection and scrolling to the live PDF.
private struct NativePDFThumbnails: NSViewRepresentable {
    let pdfView: PDFView?
    func makeNSView(context: Context) -> PDFThumbnailView {
        let thumbnails = PDFThumbnailView(frame: .zero)
        thumbnails.thumbnailSize = NSSize(width: 100, height: 140)
        thumbnails.appearance = NSAppearance(named: .darkAqua)
        thumbnails.backgroundColor = ReviewStyle.nsSidebar
        thumbnails.pdfView = pdfView
        return thumbnails
    }
    func updateNSView(_ thumbnails: PDFThumbnailView, context: Context) {
        if thumbnails.pdfView !== pdfView { thumbnails.pdfView = pdfView }
    }
}
