import ImageIO
import SwiftUI

/// Cover art for the Library sidebar rows, looked up by album or person.
struct LibrarySidebarArtworkIndex {
    private var albumsByID: [Int64: LibrarySidebarCover] = [:]
    private var albumsByName: [String: LibrarySidebarCover] = [:]
    private var people: [String: LibrarySidebarCover] = [:]

    init() {}

    init(albums: [AlbumEntity]) {
        // Titles aren't unique, so a name only stands for an album when just one has it.
        let sameName = Dictionary(grouping: albums, by: \.name)
        for album in albums {
            guard let cover = album.artworkReference.map(LibrarySidebarCover.stored)
                ?? album.artworkData.map(LibrarySidebarCover.loaded) else { continue }
            if let albumId = album.albumId { albumsByID[albumId] = cover }
            if sameName[album.name]?.count == 1 { albumsByName[album.name] = cover }
        }
    }

    init(artists: [ArtistEntity]) {
        for artist in artists {
            guard let cover = artist.artworkReference.map(LibrarySidebarCover.stored)
                ?? artist.artworkData.map(LibrarySidebarCover.loaded) else { continue }
            people[ArtistParser.normalizeArtistName(artist.name)] = cover
        }
    }

    func cover(for item: LibrarySidebarItem) -> LibrarySidebarCover? {
        // The "All" row stands for no single album or person.
        guard !item.filterName.isEmpty else { return nil }

        if item.filterType.isAlbumBased {
            if let albumId = item.albumId { return albumsByID[albumId] }
            return albumsByName[item.filterName]
        }
        return people[ArtistParser.normalizeArtistName(item.filterName)]
    }
}

/// Bytes already in memory, or a cover to read when its row appears.
enum LibrarySidebarCover {
    case loaded(Data)
    case stored(ArtworkReference)

    var key: String {
        switch self {
        case .loaded(let data): return "\(data.count)-\(data.hashValue)"
        case .stored(let reference): return reference.identity
        }
    }
}

/// A row's cover thumbnail, or its type icon when there is no cover.
struct LibrarySidebarArtworkView: View {
    static let size: CGFloat = 32

    let cover: LibrarySidebarCover?
    let icon: String?
    let isSelected: Bool

    @State private var image: NSImage?

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 1000
        return cache
    }()

    var body: some View {
        Group {
            if cover != nil, let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.size, height: Self.size)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundColor(isSelected ? .white : .secondary)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .task(id: cover?.key) {
            image = await Self.thumbnail(for: cover)
        }
    }

    private static func thumbnail(for cover: LibrarySidebarCover?) async -> NSImage? {
        guard let cover else { return nil }

        let key = cover.key as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let cgImage = await Task.detached(priority: .utility) { () -> CGImage? in
            let data: Data?
            switch cover {
            case .loaded(let bytes): data = bytes
            case .stored(let reference): data = reference.loadData()
            }
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                // Twice the point size for Retina, doubled again so cropped wide covers stay sharp.
                kCGImageSourceThumbnailMaxPixelSize: 128
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value

        guard let cgImage else { return nil }
        let thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(thumbnail, forKey: key)
        return thumbnail
    }
}
