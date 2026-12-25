//
// AtomicFileRewriter
//
// The temp-file-and-swap step shared by the tag writers (ID3v2, FLAC, M4A, Opus) for the
// writes that can't be done in place: the new contents go into a temp file next to the
// original, which then replaces it atomically. The original is left alone if anything fails.
//

import Foundation

enum AtomicFileRewriter {
    private static let chunkSize = 1 << 20

    /// Lets `produce` write the new contents of the file into a temp file next to `url`, then
    /// atomically swaps it in. The original is left alone if `produce` throws.
    static func rewrite(url: URL, produce: (FileHandle) throws -> Void) throws {
        let fileManager = FileManager.default
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).aelita-\(UUID().uuidString).tmp")

        guard fileManager.createFile(atPath: tempURL.path, contents: nil) else {
            throw TagWriteError.io(String(localized: "Could not create a temporary file next to \(url.lastPathComponent)"))
        }

        do {
            let out = try FileHandle(forWritingTo: tempURL)
            defer { try? out.close() }

            try produce(out)
            try out.synchronize()
        } catch let error as TagWriteError {
            try? fileManager.removeItem(at: tempURL)
            throw error
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw TagWriteError.io(error.localizedDescription)
        }

        // Keep the original's permissions and creation date.
        if let attributes = try? fileManager.attributesOfItem(atPath: url.path) {
            var preserved: [FileAttributeKey: Any] = [:]
            if let permissions = attributes[.posixPermissions] { preserved[.posixPermissions] = permissions }
            if let created = attributes[.creationDate] { preserved[.creationDate] = created }
            try? fileManager.setAttributes(preserved, ofItemAtPath: tempURL.path)
        }

        do {
            _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw TagWriteError.io(error.localizedDescription)
        }
    }

    /// Writes `head` followed by everything in `handle` from `oldHeadLength` on, i.e. the
    /// file with its first `oldHeadLength` bytes replaced by `head`.
    static func replaceHead(url: URL, handle: FileHandle, head: [UInt8], oldHeadLength: Int) throws {
        try rewrite(url: url) { out in
            try out.write(contentsOf: Data(head))
            try copy(from: handle, startingAt: oldHeadLength, to: out)
        }
    }

    /// Copies the first `count` bytes of `handle` to `out`. Throws `corruptTag` if the file is
    /// shorter than that.
    static func copyPrefix(of handle: FileHandle, count: Int, to out: FileHandle) throws {
        try handle.seek(toOffset: 0)
        var remaining = count
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: min(remaining, chunkSize)), !chunk.isEmpty else {
                throw TagWriteError.corruptTag
            }
            try out.write(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    /// Copies everything in `handle` from `offset` to its end to `out`.
    static func copy(from handle: FileHandle, startingAt offset: Int, to out: FileHandle) throws {
        try handle.seek(toOffset: UInt64(offset))
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            try out.write(contentsOf: chunk)
        }
    }
}
