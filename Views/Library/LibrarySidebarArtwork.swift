import ImageIO
import SwiftUI

/// Cover art for the Library sidebar rows, looked up by album or person.
struct LibrarySidebarArtworkIndex {
    private var albumsByID: [Int64: Data] = [:]
    private var albumsByName: [String: Data] = [:]
    private var people: [String: Data] = [:]

    init() {}

    init(albums: [AlbumEntity]) {
        // Titles aren't unique, so a name only stands for an album when just one has it.
        let sameName = Dictionary(grouping: albums, by: \.name)
        for album in albums {
            guard let data = album.artworkData else { continue }
            if let albumId = album.albumId { albumsByID[albumId] = data }
            if sameName[album.name]?.count == 1 { albumsByName[album.name] = data }
        }
    }

    init(artists: [ArtistEntity]) {
        for artist in artists {
            guard let data = artist.artworkData else { continue }
            people[ArtistParser.normalizeArtistName(artist.name)] = data
        }
    }

    func data(for item: LibrarySidebarItem) -> Data? {
        // The "All" row stands for no single album or person.
        guard !item.filterName.isEmpty else { return nil }

        if item.filterType.isAlbumBased {
            if let albumId = item.albumId { return albumsByID[albumId] }
            return albumsByName[item.filterName]
        }
        return people[ArtistParser.normalizeArtistName(item.filterName)]
    }
}

/// A row's cover thumbnail, or its type icon when there is no cover.
struct LibrarySidebarArtworkView: View {
    static let size: CGFloat = 32

    let data: Data?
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
            if data != nil, let image {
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
        .task(id: data) {
            image = await Self.thumbnail(for: data)
        }
    }

    private static func thumbnail(for data: Data?) async -> NSImage? {
        guard let data else { return nil }

        let key = "\(data.count)-\(data.hashValue)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let cgImage = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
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
