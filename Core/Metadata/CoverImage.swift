//
// CoverImage
//
// A cover ready to be written to a file, and the FLAC picture block that FLAC and Opus
// files carry it in.
//

import Foundation

struct CoverImage {
    /// JPEG bytes: the one format that every player and device shows.
    let data: Data
    let width: Int
    let height: Int

    /// Longest side of a cover embedded in every track, where each pixel is stored once per file.
    static let tagDimension: CGFloat = 1200
    /// Longest side of a cover file, stored once per album.
    static let folderDimension: CGFloat = 3000
    static let quality: CGFloat = 0.9

    static let vorbisKey = "METADATA_BLOCK_PICTURE"

    /// The body of a FLAC PICTURE block of type "front cover".
    var pictureBlock: [UInt8] {
        func number(_ value: Int) -> [UInt8] {
            [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        }
        let mime = Array("image/jpeg".utf8)
        var block = number(3) + number(mime.count) + mime
        block += number(0) // no description
        block += number(width) + number(height) + number(24) + number(0)
        block += number(data.count) + [UInt8](data)
        return block
    }

    var vorbisComment: ID3v2Frame {
        let value = Data(pictureBlock).base64EncodedString()
        return ID3v2Frame(id: Self.vorbisKey, flags: 0, data: Array("\(Self.vorbisKey)=\(value)".utf8))
    }

    /// Whether a picture of this type (0 "other", 3 "front cover") is replaced by a new cover.
    static func isReplaced(pictureType: Int) -> Bool {
        pictureType == 0 || pictureType == 3
    }

    static func isReplaced(pictureBlock: [UInt8]) -> Bool {
        guard pictureBlock.count >= 4 else { return true }
        return isReplaced(pictureType: pictureBlock.prefix(4).reduce(0) { ($0 << 8) | Int($1) })
    }

    static func isPicture(_ comment: ID3v2Frame) -> Bool {
        comment.id == vorbisKey || comment.id == "COVERART"
    }

    /// Removes the comments holding a front cover, keeping back covers and the like.
    static func removeFrontCovers(from comments: inout [ID3v2Frame]) {
        comments.removeAll { comment in
            if comment.id == "COVERART" || comment.id == "COVERARTMIME" { return true }
            guard comment.id == vorbisKey,
                  let separator = comment.data.firstIndex(of: UInt8(ascii: "=")),
                  let block = Data(base64Encoded: Data(comment.data[(separator + 1)...])) else { return false }
            return isReplaced(pictureBlock: [UInt8](block))
        }
    }
}
