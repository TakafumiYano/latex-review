import SwiftUI

/// A focused review stays beside the existing PDF; its scroll view and PDFKit
/// instance remain independent. Old selection geometry is never auto-revealed.
@MainActor
struct CommentReviewPane: View {
    @ObservedObject var model: ReviewModel
    @ObservedObject var navigation: PDFReviewNavigation

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.closeCommentReview() } label: {
                    Label("一覧へ戻る", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                .disabled(model.commentReviewSaving)
                .accessibilityIdentifier("review.comment.inspector.back")
                Spacer(minLength: 8)
                Text(model.reviewPositionText)
                    .font(ReviewStyle.caption.monospacedDigit()).foregroundStyle(ReviewStyle.mutedText)
                    .accessibilityIdentifier("review.comment.inspector.position")
            }
            .font(ReviewStyle.body)
            .padding(.horizontal, 14).frame(height: 42)
            .background(ReviewStyle.toolbar)
            Divider()
            HStack(spacing: 12) {
                Button { model.moveCommentReview(-1) } label: {
                    Label("前へ", systemImage: "chevron.left")
                }
                .disabled(!model.canMoveReviewPrevious)
                .accessibilityIdentifier("review.comment.inspector.previous")
                Spacer(minLength: 8)
                Button { model.moveCommentReview(1) } label: {
                    HStack(spacing: 5) { Text("次へ"); Image(systemName: "chevron.right") }
                }
                .disabled(!model.canMoveReviewNext)
                .accessibilityIdentifier("review.comment.inspector.next")
            }
            .buttonStyle(.borderless).font(ReviewStyle.body)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(ReviewStyle.toolbar)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let comment = model.reviewedComment {
                            reviewContent(comment).id("review-start")
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.reviewedComment?.id) { _ in
                    proxy.scrollTo("review-start", anchor: .top)
                    revealCurrentSelection()
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                if let error = model.commentReviewError {
                    Text(error)
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("review.comment.inspector.error")
                }
                if model.reviewedComment?.status == "resolved" {
                    Label("このコメントは確認済みです", systemImage: "checkmark.circle")
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.success)
                }
                if model.reviewedComment?.status == "review" {
                    Button { model.confirmCommentReview() } label: {
                        HStack(spacing: 8) {
                            if model.commentReviewSaving { ProgressView().controlSize(.small) }
                            Label("確認済みにして次へ", systemImage: "checkmark")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ReviewPrimaryButtonStyle())
                    .disabled(!model.canConfirmReviewedComment)
                    .accessibilityIdentifier("review.comment.inspector.confirm")
                } else if model.reviewedComment?.status != "resolved" {
                    Text("Codexの修正が完了すると、ここで確認済みにできます。")
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(ReviewStyle.toolbar)
        }
        .background(ReviewStyle.panel)
        .reviewTheme()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("review.comment.inspector")
        .onAppear { revealCurrentSelection() }
    }

    private func reviewContent(_ comment: ReviewComment) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Label(comment.status == "review" || !(comment.result?.isEmpty ?? true) ? "修正内容の確認" : "コメントの確認", systemImage: "eye")
                    .font(.system(size: 15, weight: .semibold))
                locationContent(comment)
            }
            Divider()
            textSection("コメント", text: comment.text, identifier: "instruction")
            if !comment.anchor.quote.isEmpty {
                textSection("元のPDFで選択した文章", text: comment.anchor.quote, identifier: "quote")
            } else if comment.anchor.kind != "document" {
                Text("文章の引用がない範囲コメントです。コメントの指示とPDFを照らして確認してください。")
                    .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if let result = comment.result, !result.isEmpty {
                textSection("Codexの対応", text: reviewPlainText(result), identifier: "result")
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Codexの対応").font(ReviewStyle.heading)
                    Text(comment.status == "running" ? "Codexが修正しています。完了後に対応内容が表示されます。" : "Codexの対応内容はまだありません。")
                        .font(ReviewStyle.body).foregroundStyle(ReviewStyle.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("review.comment.inspector.result")
            }
        }
    }

    private func textSection(_ title: String, text: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(ReviewStyle.heading)
            Text(text)
                .font(ReviewStyle.body).lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("review.comment.inspector.\(identifier)")
        }
    }

    @ViewBuilder
    private func locationContent(_ comment: ReviewComment) -> some View {
        if comment.anchor.kind == "document" {
            Text("元のコメント：文書全体")
                .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                .accessibilityIdentifier("review.comment.inspector.location")
        } else {
            VStack(alignment: .leading, spacing: 7) {
                Text(comment.anchor.page.map { "元のコメント：\($0)ページ" } ?? "元のコメント：ページ情報なし")
                    .font(ReviewStyle.caption.weight(.medium))
                if model.isStale(comment) {
                    Text("現在のPDFでは位置が変わっている場合があります。元のページ番号を参考に確認してください。")
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { showReferencePage(comment) } label: {
                        Label("元のページを見る", systemImage: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(.borderless).font(ReviewStyle.body)
                    .disabled(!canShowReferencePage(comment))
                    .help("現在のPDFで元のページ番号を参照します。以前の選択範囲には移動しません")
                    .accessibilityIdentifier("review.comment.inspector.referencePage")
                } else {
                    Button { revealCurrentSelection() } label: {
                        Label("PDFの対象を見る", systemImage: "scope")
                    }
                    .buttonStyle(.borderless).font(ReviewStyle.body)
                    .disabled(!canShowReferencePage(comment))
                    .accessibilityIdentifier("review.comment.inspector.currentLocation")
                }
                if let message = referencePageNotice(comment) {
                    Text(message).font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("review.comment.inspector.pageUnavailable")
                }
            }
            .accessibilityIdentifier("review.comment.inspector.location")
        }
    }

    private func canShowReferencePage(_ comment: ReviewComment) -> Bool {
        guard model.currentPDFIsLoaded, let page = comment.anchor.page,
              page > 0, page <= navigation.pageCount else { return false }
        return true
    }

    private func referencePageNotice(_ comment: ReviewComment) -> String? {
        guard let page = comment.anchor.page, page > 0 else { return "元のページ番号を確認できません。PDFをスクロールして確認してください。" }
        guard model.currentPDFIsLoaded, navigation.pageCount > 0 else { return "PDFを読み込み中です。" }
        guard page <= navigation.pageCount else { return "現在のPDFは\(navigation.pageCount)ページのため、元の\(page)ページはありません。" }
        return nil
    }

    private func showReferencePage(_ comment: ReviewComment) {
        guard canShowReferencePage(comment), let page = comment.anchor.page else { return }
        navigation.go(to: page)
    }

    private func revealCurrentSelection() {
        guard let comment = model.reviewedComment, !model.isStale(comment),
              comment.anchor.kind != "document", canShowReferencePage(comment) else { return }
        navigation.reveal(comment.anchor)
    }
}
