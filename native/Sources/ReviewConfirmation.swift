import Foundation

/// A review queue refers to one displayed document. Source-only edits can still
/// be inspected as history; a different PDF or project closes that queue.
struct CommentReviewContext: Equatable {
    let root: String
    let mainFile: String
    let engine: String
    let buildID: String?

    init?(_ project: ReviewProject?) {
        guard let project else { return nil }
        root = project.root; mainFile = project.mainFile
        engine = project.engine; buildID = project.pdfBuildId
    }

    func matches(_ project: ReviewProject?) -> Bool {
        self == CommentReviewContext(project)
    }
}
