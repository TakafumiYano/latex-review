import AppKit
import Foundation

/// No backend, TeX, PDF fixture, network or UI automation is used here. A decoded
/// prepare response is injected only after the production method has established
/// its selection context. Requests then fail through the real disconnected path.
@main
struct TextEditModelRegression {
    @MainActor
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw ReviewFailure(message: message) }
    }

    @MainActor
    static func fixture() -> (ReviewModel, ReviewAnchor) {
        let model = ReviewModel()
        let anchor = ReviewAnchor(kind: "text", page: 1, quote: "変更前の文章です。", buildId: "test-build")
        model.state = ReviewState(project: ReviewProject(root: "/unused/text-edit-regression", mainFile: "main.tex",
            engine: "tectonic", pdfBuildId: "test-build", pdfStale: false, files: ["main.tex"], textEditReady: true, textEditRevision: "revision-1"),
            comments: [], environment: ReviewEnvironment(demoRoot: "/unused/demo", codex: false, tectonic: true, latexmk: false))
        return (model, anchor)
    }

    @MainActor
    static func prepared(pending: Bool = false) async throws -> (ReviewModel, ReviewAnchor) {
        let (model, anchor) = fixture()
        if pending {
            model.state?.project?.pdfStale = true
            model.state?.project?.pdfReviewReady = true
            model.state?.textEditPending = [TextEditPending(id: "pending-1", file: "main.tex", line: 12,
                original: anchor.quote, replacement: "保存済みの文章です。", anchor: anchor)]
        }
        model.selectPDFMode(.text)
        var disconnected = false
        do {
            if pending { try await model.preparePendingTextEdit(id: "pending-1") }
            else { try await model.prepareTextEdit(anchor: anchor) }
        }
        catch { disconnected = true }
        try require(disconnected && model.showingTextEdit && !model.textEditLoading,
                    "Disconnected prepare must leave a closable editor without a loading lock")
        let currentText = pending ? "保存済みの文章です。" : anchor.quote
        let response = try JSONSerialization.data(withJSONObject: ["supported": true, "id": "fixture-edit", "file": "main.tex", "line": 12, "original": currentText])
        model.textEditPreparation = try JSONDecoder().decode(TextEditPreparation.self, from: response)
        model.textEditReplacement = currentText
        model.textEditError = nil
        return (model, anchor)
    }

    @MainActor
    static func exercise() async throws -> [String] {
        var passed: [String] = []
        let (comment, selection) = fixture()
        try require(comment.selectionMode == .region && !comment.canPrepareTextEdit, "Default mode must be region comments")
        var commentAnchor = selection; commentAnchor.kind = "region"
        comment.draftAnchor = commentAnchor
        comment.draftImageData = "data:image/png;base64,fixture"
        comment.selectPDFMode(.text)
        try require(comment.selectionMode == .region && comment.draftAnchor == commentAnchor && comment.draftImageData != nil,
                    "Switching modes must preserve even an empty comment selection")
        passed.append("region is default and existing selection blocks mode switch")
        comment.draftText = "消してはいけないコメントです。"
        try require(!comment.canPrepareTextEdit, "Typed comment must disable the entry")
        do { try await comment.prepareTextEdit(anchor: selection); throw ReviewFailure(message: "Typed comment was accepted") }
        catch { try require(!comment.showingTextEdit && comment.draftText == "消してはいけないコメントです。" && comment.draftAnchor == commentAnchor,
                            "Rejected prepare must preserve the typed comment and selection") }
        comment.draftText = " "
        try require(!comment.canPrepareTextEdit, "Even whitespace input belongs to the comment draft")
        comment.draftText = ""; comment.editingCommentID = "saved-comment"
        try require(!comment.canPrepareTextEdit, "Existing comment editing must not enter direct editing")
        comment.editingCommentID = nil
        comment.reanchoringComment = ReviewComment(id: "saved-comment", text: "残す", anchor: selection, status: "open")
        try require(!comment.canPrepareTextEdit, "Reanchoring must not enter direct editing")
        passed.append("typed comment, existing comment and reanchor are preserved")

        let (legacy, _) = fixture()
        legacy.state?.project?.textEditReady = nil
        legacy.selectPDFMode(.text)
        try require(legacy.selectionMode == .text && !legacy.busy && !legacy.canPrepareTextEdit && legacy.textEditingNeedsPDFUpdate,
                    "Entering text mode with an old PDF must request a manual update without starting a build")
        for _ in 0..<5 { await Task.yield() }
        try require(!legacy.showingTextEdit && legacy.draftAnchor == nil, "PDF preparation must not open an unsupported editor or comment draft")
        passed.append("old PDF requests an explicit update without auto-build")

        let (pendingModel, pendingAnchor) = fixture()
        pendingModel.state?.project?.pdfStale = true
        pendingModel.state?.project?.pdfReviewReady = true
        pendingModel.state?.textEditPending = [TextEditPending(id: "pending-1", file: "main.tex", line: 12,
            original: pendingAnchor.quote, replacement: "保存済みの文章です。", anchor: pendingAnchor)]
        try require(!pendingModel.pendingTextEditsAreHistorical, "Tracked edits matching the saved source are current pending changes")
        pendingModel.selectPDFMode(.text)
        try require(pendingModel.canPrepareTextEdit && !pendingModel.textEditingNeedsPDFUpdate && !pendingModel.busy,
                    "Tracked pending edits must keep text editing available without compiling")
        pendingModel.selectPDFMode(.region)
        var pendingRegion = pendingAnchor; pendingRegion.kind = "region"
        pendingModel.beginDraft(anchor: pendingRegion)
        try require(pendingModel.canReviewPDF && pendingModel.draftAnchor == pendingRegion,
                    "Tracked pending edits must allow comments on the unchanged displayed PDF")
        try require(!pendingModel.canSelectPDFRegion, "A reviewable project still needs its current PDF loaded before receiving UI callbacks")
        pendingModel.closeDraft()
        pendingModel.documentComment()
        try require(pendingModel.draftAnchor?.kind == "document", "Document-wide comments must remain available")
        pendingModel.closeDraft(); pendingModel.dismissError()
        try require(pendingModel.gitBranchBlockedReason?.contains("PDF未反映") == true, "Pending edits must protect Git branch changes")
        do { _ = try await pendingModel.transact("/api/revise"); throw ReviewFailure(message: "Disconnected fixture unexpectedly sent a request") }
        catch { try require(error.localizedDescription.contains("文書処理サービス"),
                            "Tracked pending edits must reach the normal request path without requiring a PDF build") }
        do { try await pendingModel.prepareProjectExport(); throw ReviewFailure(message: "Pending edits were exported") }
        catch { try require(error.localizedDescription.contains("PDF未反映") && !pendingModel.busy, "Export must require an explicit update without auto-build") }
        passed.append("pending edits allow comments and Codex requests while Git and export remain protected")

        let savedSource = SourceCandidate(file: "main.tex", line: 12, excerpt: "original", confidence: "high", method: "synctex")
        let savedComment = ReviewComment(id: "pending-comment", text: "保留中のコメント", anchor: pendingRegion, source: savedSource, status: "open")
        try require(!pendingModel.isStale(savedComment) && pendingModel.sourceForComment(savedComment) == nil,
                    "Tracked source saves keep comment geometry valid without showing obsolete source links")
        for index in 0..<4 {
            pendingModel.selectPDFMode(.text)
            try require(pendingModel.canPrepareTextEdit && !pendingModel.busy, "A completed comment must permit text mode without a build")
            pendingModel.selectPDFMode(.region)
            pendingModel.beginDraft(anchor: pendingRegion, imageData: "data:image/png;base64,fixture")
            pendingModel.draftText = "入力を残す \(index)"
            pendingModel.selectPDFMode(.text)
            try require(pendingModel.selectionMode == .region && pendingModel.draftText == "入力を残す \(index)"
                        && pendingModel.draftAnchor == pendingRegion && pendingModel.draftImageData != nil,
                        "Alternating modes must preserve the comment text, anchor and image until it is explicitly closed")
            var otherRegion = pendingRegion; otherRegion.page = 2
            pendingModel.beginDraft(anchor: otherRegion)
            try require(pendingModel.draftAnchor == pendingRegion && pendingModel.draftText == "入力を残す \(index)",
                        "A second region selection must not overwrite the entered comment")
            pendingModel.closeDraft(); pendingModel.dismissError()
        }
        passed.append("repeated text and region mode switching preserves every active comment draft without compiling")

        pendingModel.state?.project?.pdfReviewReady = false
        pendingModel.state?.project?.textEditReady = false
        try require(pendingModel.pendingTextEditsAreHistorical && !pendingModel.canReeditPendingText
                    && pendingModel.pendingTextEdits.first?.replacement == "保存済みの文章です。",
                    "Invalidated correspondence must retain pending edits as history, never present them as the current editable source")
        try require(!pendingModel.canReviewPDF && pendingModel.isStale(savedComment), "Untracked external changes must invalidate comment geometry")
        pendingModel.beginDraft(anchor: pendingRegion)
        try require(pendingModel.draftAnchor == nil, "Externally invalidated PDF must reject region drafts")
        pendingModel.state?.project?.pdfReviewReady = nil
        try require(!pendingModel.canReviewPDF, "Legacy stale states without readiness metadata must remain blocked")
        pendingModel.state?.project?.pdfStale = false
        try require(pendingModel.canReviewPDF, "Legacy fresh states must remain reviewable")
        pendingModel.state?.project?.pdfBuildId = "rebuilt-pdf"
        try require(pendingModel.isStale(savedComment), "A manual rebuild must invalidate the old region even when review readiness is true")
        pendingModel.beginDraft(anchor: pendingRegion)
        try require(pendingModel.draftAnchor == nil, "A delayed old-build region must not create a draft after rebuilding")
        passed.append("external edits and changed PDF builds require new region anchors, with safe legacy fallback")

        let (dispatchModel, dispatchAnchor) = fixture()
        var quoteComment = ReviewComment(id: "quote", text: "引用から直す", anchor: dispatchAnchor, source: savedSource, status: "open", canRevise: true)
        var imageAnchor = dispatchAnchor; imageAnchor.kind = "region"; imageAnchor.quote = ""
        var imageComment = ReviewComment(id: "image", text: "図を直す", anchor: imageAnchor, status: "review", hasImage: true, canRevise: true)
        let documentComment = ReviewComment(id: "document", text: "全体を直す", anchor: ReviewAnchor(kind: "document", buildId: "test-build"), status: "open", canRevise: true)
        let unusableComment = ReviewComment(id: "missing", text: "対象を直す", anchor: imageAnchor, status: "open", hasImage: false,
            canRevise: false, reviseBlockedReason: "引用や範囲画像がありません。対象を選び直してください。")
        let resolvedComment = ReviewComment(id: "resolved", text: "完了", anchor: dispatchAnchor, status: "resolved", canRevise: true)
        let runningComment = ReviewComment(id: "running", text: "実行中", anchor: dispatchAnchor, status: "running", canRevise: true)
        let legacyComment = ReviewComment(id: "legacy", text: "従来のコメント", anchor: dispatchAnchor, status: "open")
        try require(dispatchModel.canReviseComment(legacyComment), "Legacy fresh comments must preserve their dispatch behavior")
        dispatchModel.state?.comments = [quoteComment, imageComment, documentComment, unusableComment, resolvedComment, runningComment]
        dispatchModel.selectedCommentIDs = Set(dispatchModel.state?.comments.map(\.id) ?? [])
        dispatchModel.state?.project?.pdfBuildId = "new-build"
        quoteComment.stale = true; imageComment.stale = true
        dispatchModel.state?.comments = [quoteComment, imageComment, documentComment, unusableComment, resolvedComment, runningComment]
        dispatchModel.reconcileSelectedComments()
        try require(dispatchModel.selectedCommentIDs == ["quote", "image", "document"] && dispatchModel.canDispatchComments,
                    "A new PDF must retain selected comments supported by stored quotes, images or document scope")
        try require(dispatchModel.isStale(quoteComment) && dispatchModel.isStale(imageComment)
                    && dispatchModel.sourceForComment(quoteComment) == nil && !dispatchModel.canReviseComment(legacyComment),
                    "Old geometry and source links must stay hidden while older backend eligibility retains its safe fallback")
        try require(!dispatchModel.canReviseComment(unusableComment) && !dispatchModel.canReviseComment(resolvedComment)
                    && !dispatchModel.canReviseComment(runningComment), "Missing evidence, resolved and running comments must remain unavailable")
        dispatchModel.state?.project?.pdfStale = true
        dispatchModel.state?.project?.pdfReviewReady = true
        dispatchModel.state?.textEditPending = [TextEditPending(id: "dispatch-pending", file: "main.tex", line: 3,
            original: dispatchAnchor.quote, replacement: "直接保存済み", anchor: dispatchAnchor)]
        dispatchModel.reconcileSelectedComments()
        try require(dispatchModel.selectedDispatchCommentIDs == ["quote", "image", "document"] && dispatchModel.canDispatchComments,
                    "Saved source edits awaiting PDF update must not disable existing review evidence")
        dispatchModel.draftAnchor = imageAnchor; dispatchModel.draftText = "送信前に残すコメント"
        try require(!dispatchModel.canDispatchComments, "An active comment draft must prevent dispatching other comments")
        do { _ = try await dispatchModel.transact("/api/revise"); throw ReviewFailure(message: "Draft guard unexpectedly passed") }
        catch { try require(error.localizedDescription.contains("入力中のコメント") && dispatchModel.draftText == "送信前に残すコメント",
                            "Dispatch refusal must preserve the comment draft") }
        dispatchModel.closeDraft()
        try require(dispatchModel.canDispatchComments, "Closing the draft must restore dispatch without rebuilding")
        dispatchModel.showingTextEdit = true
        try require(!dispatchModel.canDispatchComments, "Direct editing must also protect unsaved input from dispatch")
        dispatchModel.showingTextEdit = false
        dispatchModel.state?.comments = dispatchModel.state?.comments.map { comment in
            var blocked = comment; blocked.canRevise = false; blocked.reviseBlockedReason = "外部で原稿が変更されました。"; return blocked
        } ?? []
        dispatchModel.reconcileSelectedComments()
        try require(dispatchModel.selectedCommentIDs.isEmpty && !dispatchModel.canDispatchComments,
                    "Explicit backend safety refusals must still clear unavailable selections")
        passed.append("old-build quote, image and document comments stay selected and dispatchable with pending edits; drafts and explicit refusals remain protected")

        let (previewModel, previewAnchor) = fixture()
        var previewRegion = previewAnchor; previewRegion.kind = "region"
        previewModel.beginDraft(anchor: previewRegion)
        guard let previewContext = previewModel.draftSourceRequestContext() else { throw ReviewFailure(message: "Source preview context missing") }
        try require(previewModel.receiveDraftSource(savedSource, context: previewContext) && previewModel.draftSource?.line == 12,
                    "A fresh matching preview must populate the source link")
        previewModel.draftText = "保持する本文"
        previewModel.state?.project?.textEditRevision = "revision-2"
        try require(!previewModel.receiveDraftSource(nil, context: previewContext) && previewModel.draftText == "保持する本文",
                    "A delayed preview from before a source save must be ignored without clearing input")
        previewModel.closeDraft()
        previewModel.state?.project?.pdfStale = true
        previewModel.state?.project?.pdfReviewReady = true
        previewModel.state?.textEditPending = [TextEditPending(id: "pending-preview", file: "main.tex", line: 12,
            original: previewAnchor.quote, replacement: "保存後", anchor: previewAnchor)]
        previewModel.beginDraft(anchor: previewRegion)
        guard let pendingContext = previewModel.draftSourceRequestContext() else { throw ReviewFailure(message: "Pending preview context missing") }
        let absentSource = try JSONDecoder().decode(SourceCandidate?.self, from: Data("null".utf8))
        try require(previewModel.receiveDraftSource(absentSource, context: pendingContext) && previewModel.draftSource == nil
                    && previewModel.draftSourceNotice != nil && previewModel.errorMessage == nil,
                    "A valid null response during tracked edits must show deferred mapping guidance, not an error")
        try require(previewModel.receiveDraftSource(savedSource, context: pendingContext) && previewModel.draftSource == nil,
                    "Even an obsolete non-null candidate must not expose a source link while direct edits are pending")
        previewModel.state?.project?.pdfReviewReady = false
        try require(!previewModel.receiveDraftSource(savedSource, context: pendingContext), "Invalidated PDF readiness must reject in-flight preview responses")
        previewModel.state?.project?.pdfReviewReady = true
        previewModel.closeDraft(); previewModel.beginDraft(anchor: previewRegion)
        try require(!previewModel.receiveDraftSource(savedSource, context: pendingContext),
                    "Closing and reselecting the identical region must invalidate the previous request generation")
        guard let latestContext = previewModel.draftSourceRequestContext() else { throw ReviewFailure(message: "Replacement preview context missing") }
        let previousConnection = DraftSourceRequestContext(generation: latestContext.generation, connection: UUID(),
            root: latestContext.root, mainFile: latestContext.mainFile, engine: latestContext.engine,
            buildID: latestContext.buildID, revision: latestContext.revision, reviewReady: latestContext.reviewReady, anchor: latestContext.anchor)
        try require(!previewModel.receiveDraftSource(savedSource, context: previousConnection), "A previous backend connection must not update the draft")
        previewModel.state?.project?.root = "/unused/another-project"
        try require(!previewModel.receiveDraftSource(savedSource, context: latestContext), "A previous project response must not update the draft")
        previewModel.closeDraft()
        passed.append("source previews accept null, suppress obsolete links, and reject revision, generation, readiness, connection and project races")

        let (reediting, _) = try await prepared(pending: true)
        try require(reediting.textEditReplacement == "保存済みの文章です。" && !reediting.hasUnsavedTextEdit,
                    "Reediting must start from the saved replacement")
        reediting.textEditReplacement = "さらに直した文章です。"
        try require(reediting.canApplyTextEdit, "Current pending revision must be editable")
        reediting.state?.project?.textEditRevision = "revision-2"
        try require(!reediting.canApplyTextEdit && reediting.textEditReplacement == "さらに直した文章です。",
                    "A changed source revision must block saving without losing draft text")
        reediting.discardTextEdit()
        reediting.state?.project?.textEditReady = false
        try require(!reediting.canPrepareTextEdit && reediting.textEditingNeedsPDFUpdate,
                    "Untracked external source changes must block further direct edits")
        passed.append("pending reedit uses saved prose and source revision protects the draft")

        let (unloaded, unloadedAnchor) = fixture()
        unloaded.selectPDFMode(.text)
        try require(!unloaded.canSelectPDFText, "An unloaded PDF must never accept a user selection")
        unloaded.handlePDFSelection(anchor: unloadedAnchor)
        try require(!unloaded.showingTextEdit && unloaded.draftAnchor == nil, "Queued selection from the old PDF must be ignored")
        passed.append("unloaded current PDF rejects selection callbacks")

        let (editing, _) = try await prepared()
        try require(editing.draftAnchor == nil && editing.draftImageData == nil, "Text editing must never create a comment draft")
        try require(!editing.canApplyTextEdit, "Unchanged text must not be saved")
        editing.textEditReplacement = " \n　\t"
        try require(!editing.canApplyTextEdit, "Whitespace-only replacement must not be saved")
        editing.textEditReplacement = "変更後の文章です。"
        try require(editing.canApplyTextEdit, "Ordinary replacement must be enabled")
        passed.append("unchanged and blank replacement rejected")

        editing.requestCloseTextEdit()
        try require(editing.showingTextEdit && editing.textEditDiscardConfirmation && editing.textEditReplacement == "変更後の文章です。",
                    "Cancel/Escape must ask before discarding changes")
        editing.textEditDiscardConfirmation = false
        try require(editing.preventTerminationForTextEdit(), "Application termination must be refused for dirty prose")
        try require(editing.showingTextEdit && editing.textEditDiscardConfirmation && editing.textEditReplacement == "変更後の文章です。",
                    "Termination guard must preserve the editor for continued editing")
        editing.textEditDiscardConfirmation = false
        passed.append("cancel and application termination preserve dirty input")

        editing.build(); editing.openGitPanel(); editing.openProjectURL(URL(fileURLWithPath: "/unused/other.tex"))
        editing.showSource(file: "main.tex"); editing.closeDraft()
        try require(editing.state?.project?.root == "/unused/text-edit-regression" && !editing.showingGit && !editing.showingSource
                    && editing.draftAnchor == nil && editing.textEditReplacement == "変更後の文章です。",
                    "Other operations must not replace the editing project or draft")
        passed.append("build, project, Git, source and draft-close guarded while editing")

        var applyFailed = false
        do { try await editing.applyTextEdit() }
        catch { applyFailed = true }
        try require(applyFailed && editing.showingTextEdit && editing.textEditReplacement == "変更後の文章です。"
                    && editing.textEditError != nil && !editing.textEditSaving && !editing.busy && editing.canApplyTextEdit,
                    "A disconnected save must preserve retryable input and release the busy lock")
        passed.append("failed save preserves replacement and permits retry")

        editing.discardTextEdit()
        try require(!editing.showingTextEdit && editing.textEditReplacement.isEmpty && editing.draftAnchor == nil
                    && editing.draftImageData == nil && editing.draftText.isEmpty,
                    "Explicit discard must not leave a phantom comment selection")
        try require(!editing.preventTerminationForTextEdit(), "Explicit discard must release termination protection")
        passed.append("explicit discard leaves no comment draft and releases termination protection")

        let (unchanged, _) = try await prepared()
        unchanged.requestCloseTextEdit()
        try require(!unchanged.showingTextEdit && !unchanged.textEditDiscardConfirmation && unchanged.draftAnchor == nil,
                    "An unchanged editor can close without creating a comment draft")
        passed.append("unchanged editor closes without discard prompt")
        passed += try await exerciseCommentReview()
        return passed
    }

    @MainActor
    static func exerciseCommentReview() async throws -> [String] {
        let (model, anchor) = fixture()
        let a = ReviewComment(id: "review-a", text: "確認するコメントA", anchor: anchor, status: "review", result: "文章を修正しました。", canRevise: true)
        let b = ReviewComment(id: "review-b", text: "確認するコメントB", anchor: anchor, status: "review", result: "図を修正しました。", hasImage: true, canRevise: true)
        let c = ReviewComment(id: "open", text: "未処理の指示", anchor: anchor, status: "open", canRevise: true)
        let d = ReviewComment(id: "resolved", text: "以前の確認", anchor: anchor, status: "resolved", canRevise: false)
        model.state?.comments = [a, b, c, d]
        model.selectedCommentIDs = [a.id, c.id]
        model.startPendingReview()
        try require(model.reviewingCommentID == a.id && model.reviewCount == 2 && model.reviewPositionText == "1 / 2"
                    && model.pendingReviewCount == 2 && model.canConfirmReviewedComment,
                    "Pending review must snapshot only completed Codex comments")
        try require(!model.canMoveReviewPrevious && model.canMoveReviewNext, "Review navigation must respect the queue bounds")
        model.moveCommentReview(1)
        try require(model.reviewedComment?.id == b.id && model.reviewPositionText == "2 / 2"
                    && model.canMoveReviewPrevious && !model.canMoveReviewNext, "Next must follow the saved review queue")
        model.moveCommentReview(-1)
        try require(model.selectedCommentIDs == [a.id, c.id], "Opening and navigating a review must preserve Codex selections")
        model.documentComment(); model.beginDraft(anchor: anchor); model.edit(c); model.reanchor(c); model.selectPDFMode(.text)
        try require(model.draftAnchor == nil && model.reanchoringComment == nil && !model.canDispatchComments
                    && !model.canSelectPDFRegion && !model.canPrepareTextEdit && !model.canUndoTextEdit,
                    "Reviewing must prevent competing draft, edit and dispatch actions")
        var failed = false
        do { try await model.confirmReviewedAndAdvance() } catch { failed = true }
        try require(failed && model.reviewingCommentID == a.id && model.reviewedComment?.status == "review"
                    && model.commentReviewError != nil && !model.commentReviewSaving && !model.busy
                    && model.selectedCommentIDs == [a.id, c.id],
                    "A failed confirmation must preserve the current item, queue, status and Codex selections")
        model.advanceConfirmedComment(a.id)
        try require(model.reviewingCommentID == a.id, "Advancement must not occur without a persisted resolved state")

        // The HTTP success path is exercised by CommentReviewSmoke. Here the
        // response state is injected to exercise the same queue transition.
        model.state?.comments[0].status = "resolved"
        model.reconcileSelectedComments(); model.reconcileCommentReview()
        model.advanceConfirmedComment(a.id)
        try require(model.reviewingCommentID == b.id && model.reviewCount == 2
                    && model.selectedCommentIDs == [c.id],
                    "A confirmed item must remain browseable while only that item leaves Codex selection")
        model.moveCommentReview(-1)
        try require(model.reviewedComment?.id == a.id && !model.canConfirmReviewedComment,
                    "Previous must allow reading an already resolved item without reconfirming it")
        model.moveCommentReview(1)
        model.state?.comments[1].status = "resolved"
        model.reconcileCommentReview(); model.advanceConfirmedComment(b.id)
        try require(!model.isReviewingComment && model.reviewCount == 0 && model.selectedCommentIDs == [c.id],
                    "Confirming the last pending item must finish without changing unrelated selections")

        model.startCommentReview(c)
        try require(model.reviewCount == 4 && model.reviewedComment?.id == c.id && !model.canConfirmReviewedComment,
                    "An individual unprocessed comment can be read but must not be confirmed as a Codex result")
        do { try await model.confirmReviewedAndAdvance(); throw ReviewFailure(message: "An unprocessed instruction was confirmed") }
        catch { try require(model.reviewedComment?.id == c.id && model.reviewedComment?.status == "open" && !model.commentReviewSaving,
                            "Rejected open-comment confirmation must leave the instruction unprocessed") }
        model.moveCommentReview(1)
        try require(model.reviewedComment?.id == d.id && !model.canConfirmReviewedComment, "Resolved comments must also remain readable")
        model.closeCommentReview()
        try require(!model.isReviewingComment && model.selectedCommentIDs == [c.id], "Closing review must preserve Codex selections")

        model.startCommentReview(c)
        model.state?.comments.removeAll { $0.id == c.id }
        model.state?.comments.append(ReviewComment(id: "new-review", text: "後から到着", anchor: anchor, status: "review"))
        model.reconcileCommentReview()
        try require(model.reviewedComment?.id == d.id && model.reviewCount == 3 && !model.commentReviewIDs.contains("new-review"),
                    "Deletion must advance coherently without adding newly arriving items to the original queue")
        model.state?.comments.removeAll { model.commentReviewIDs.contains($0.id) }
        model.reconcileCommentReview()
        try require(!model.isReviewingComment, "Deleting the remaining queue must close review")
        model.startPendingReview()
        model.state?.project?.pdfBuildId = "another-build"
        model.reconcileCommentReview()
        try require(!model.isReviewingComment, "A changed PDF must close review rather than keep showing the old context")
        model.startPendingReview()
        model.state?.project?.mainFile = "other.tex"
        model.reconcileCommentReview()
        try require(!model.isReviewingComment, "Changing the main document must close review")

        model.draftAnchor = anchor; model.draftText = "未保存のコメント"
        model.startPendingReview()
        try require(!model.isReviewingComment && model.draftText == "未保存のコメント" && model.draftAnchor == anchor,
                    "Starting review must not discard a comment draft")
        model.closeDraft(); model.showingTextEdit = true; model.textEditReplacement = "未保存の文章"
        model.startPendingReview()
        try require(!model.isReviewingComment && model.textEditReplacement == "未保存の文章", "Starting review must preserve an open text editor")
        model.showingTextEdit = false; model.busy = true
        model.startPendingReview()
        try require(!model.isReviewingComment, "Busy operations must block starting review")
        model.busy = false
        model.state?.project?.pdfStale = true
        model.state?.textEditPending = [TextEditPending(id: "pending-review", file: "main.tex", line: 1,
            original: anchor.quote, replacement: "保存した本文", anchor: anchor)]
        model.startPendingReview()
        try require(model.isReviewingComment && !model.busy && model.draftAnchor == nil,
                    "Saved pending source changes must not prevent read-only review or trigger compilation")
        model.closeCommentReview()
        return ["review queue navigation preserves selections and prevents conflicting editing",
                "failed confirmation preserves the current item; success advances only persisted review results",
                "individual open and resolved comments are readable without resolving unprocessed instructions",
                "review queue handles deletion and closes on PDF or document context changes",
                "review entry preserves unsaved drafts and permits inspection while source changes await PDF update"]
    }

    @MainActor
    static func main() async {
        var report: [String: Any] = ["scope": "Production model only; no backend or user manuscript. Window visibility after a physical close is outside this test."]
        var success = false
        do {
            let passed = try await exercise()
            report["checks"] = passed; report["passed"] = passed.count; report["status"] = "passed"; success = true
        } catch { report["status"] = "failed"; report["error"] = error.localizedDescription }
        if let path = ProcessInfo.processInfo.environment["LATEX_REVIEW_TEST_REPORT"],
           let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        DiagnosticsStore.shared.markCleanExit()
        print(success ? "PASSED: \(report["passed"] ?? 0) model regression checks" : "FAILED: \(report["error"] ?? "unknown")")
        Darwin.exit(success ? 0 : 1)
    }
}
