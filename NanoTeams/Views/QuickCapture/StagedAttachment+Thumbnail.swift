import AppKit
import Foundation

private enum StagedAttachmentThumbnailCache {
    /// Process-wide LRU cache for `StagedAttachment.thumbnail(size:)`. `NSCache` is thread-safe.
    nonisolated(unsafe) static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()
}

nonisolated extension StagedAttachment {

    // MARK: - Thumbnail

    /// Returns a thumbnail image for this attachment.
    /// Images get a scaled-down preview; other files get their system icon.
    ///
    /// Image-derived thumbnails are cached process-wide by `(url, size)` to avoid
    /// re-decoding from disk on every SwiftUI body re-evaluation.
    /// Workspace-icon fallbacks are NOT cached: a transient `NSImage(contentsOf:)`
    /// failure (file briefly missing, sandbox handoff in flight) would otherwise
    /// pin the generic icon under that key for the rest of the process lifetime.
    ///
    /// Keyed on the absolute `url`, not `stagedRelativePath`: for an in-project
    /// attachment that path is relative to the WORK FOLDER, so two projects that both
    /// keep `assets/icon.png` shared one entry and the second one attached rendered the
    /// first one's picture. A relative path identifies a file only within the folder it
    /// is relative to, and this cache outlives the folder.
    func thumbnail(size: CGFloat = 60) -> NSImage {
        let key = "\(url.path)|\(Int(size))" as NSString
        if let cached = StagedAttachmentThumbnailCache.cache.object(forKey: key) {
            return cached
        }
        if isImage, let image = NSImage(contentsOf: url) {
            let aspect = image.size.width / image.size.height
            let targetSize: NSSize
            if aspect > 1 {
                targetSize = NSSize(width: size, height: size / aspect)
            } else {
                targetSize = NSSize(width: size * aspect, height: size)
            }
            let thumb = NSImage(size: targetSize)
            thumb.lockFocus()
            image.draw(in: NSRect(origin: .zero, size: targetSize),
                       from: NSRect(origin: .zero, size: image.size),
                       operation: .copy, fraction: 1.0)
            thumb.unlockFocus()
            StagedAttachmentThumbnailCache.cache.setObject(thumb, forKey: key)
            return thumb
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
