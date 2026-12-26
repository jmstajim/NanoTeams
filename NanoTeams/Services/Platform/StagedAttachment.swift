import Foundation
import UniformTypeIdentifiers

// MARK: - Staged Attachment

/// A staged file attachment (used by Quick Capture and Supervisor answer input).
///
/// The AppKit thumbnail renderer lives in `Views/QuickCapture/StagedAttachment+Thumbnail.swift`
/// so `Services/` can pass attachments around without importing `Views/`.
nonisolated struct StagedAttachment: Identifiable, Hashable {
    let stagedRelativePath: String
    let url: URL
    let fileName: String
    let fileType: UTType?
    let fileSize: Int64
    /// When `true`, the file lives inside the project folder and was NOT copied to staging.
    /// `removeStagedAttachment` must skip deletion for these — they point to the user's real file.
    let isProjectReference: Bool

    var id: String { stagedRelativePath }

    var isImage: Bool {
        fileType?.conforms(to: .image) ?? false
    }

    var displaySize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    enum InitError: LocalizedError {
        case fileNotAccessible(URL, underlying: Error)

        var errorDescription: String? {
            switch self {
            case .fileNotAccessible(let url, let underlying):
                "Cannot read file \(url.lastPathComponent): \(underlying.localizedDescription)"
            }
        }
    }

    init(url: URL, stagedRelativePath: String, isProjectReference: Bool = false) throws {
        self.isProjectReference = isProjectReference
        self.stagedRelativePath = stagedRelativePath
        self.url = url
        self.fileName = url.lastPathComponent
        self.fileType = UTType(filenameExtension: url.pathExtension)
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            self.fileSize = (attrs[.size] as? Int64) ?? 0
        } catch {
            throw InitError.fileNotAccessible(url, underlying: error)
        }
    }

    // MARK: - Hashable (by id only)

    static func == (lhs: StagedAttachment, rhs: StagedAttachment) -> Bool {
        lhs.stagedRelativePath == rhs.stagedRelativePath
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(stagedRelativePath)
    }
}
