import AppKit
import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import Aelita

private func png(width: Int, height: Int) throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
    ))
    let pixels = try #require(bitmap.bitmapData)
    for index in 0..<(width * height * 4) {
        pixels[index] = index % 4 == 3 ? 255 : UInt8((index / 4 % width) * 255 / width)
    }
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

private func pixelSize(_ data: Data) throws -> [Int] {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return [image.width, image.height]
}

private let styles: [CategoryArtworkStyle] = [.genre, .year, .decade, .folder, .plain]

@Suite("Artwork and lyrics")
struct ArtworkAndLyricsTests {
    @Test("every style draws a tile in light and dark", arguments: styles)
    func categoryTiles(_ style: CategoryArtworkStyle) throws {
        for isDark in [true, false] {
            for seed in ["a", "b", "c", "d", "e", "f"] {
                let data = try #require(ImageUtils.generateCategoryArtwork(
                    seed: seed, style: style, isDark: isDark, label: "1999"
                ))
                #expect(try pixelSize(data) == [240, 240])
            }
        }
    }

    @Test("a tile is rendered once and then served from the cache")
    func tileCache() async throws {
        let seed = UUID().uuidString
        #expect(ImageUtils.generatedCategoryArtwork(seed: seed, style: .genre, isDark: false) == nil)
        #expect(ImageUtils.cachedCategoryArtwork(
            seed: seed, style: .genre, isDark: false, isCancelled: { true }
        ) == nil)

        let data = try #require(await ImageUtils.proceduralArtwork(seed: seed, style: .genre, isDark: false))

        #expect(ImageUtils.generatedCategoryArtwork(seed: seed, style: .genre, isDark: false) == data)
    }

    @Test("large images are scaled down in proportion and small ones are not enlarged")
    func compression() throws {
        let large = try png(width: 1200, height: 600)
        let small = try png(width: 100, height: 50)

        #expect(try pixelSize(try #require(ImageUtils.compressImage(from: large))) == [960, 480])
        #expect(try pixelSize(try #require(ImageUtils.compressImage(from: small))) == [100, 50])
        #expect(try pixelSize(try #require(ImageUtils.compressStationArtwork(from: large))) == [480, 240])
        #expect(ImageUtils.compressImage(from: Data("junk".utf8), source: "x") == nil)
        #expect(ImageUtils.resizeImage(from: Data("junk".utf8), to: NSSize(width: 1, height: 1)) == nil)
    }

    @Test("background colors come from the image and are cached")
    func gradients() async throws {
        let data = try png(width: 64, height: 64)
        let id = UUID()
        #expect(ImageUtils.gradientColorsIfCached(id: id, imageData: data, isDark: true) == nil)

        let colors = await ImageUtils.backgroundGradientColors(id: id, imageData: data, isDark: true)

        #expect(!colors.isEmpty)
        #expect(ImageUtils.gradientColorsIfCached(id: id, imageData: data, isDark: true)?.count == colors.count)
        #expect(ImageUtils.cachedDominantColors(id: id, imageData: data).count == colors.count)
        #expect(ImageUtils.backgroundGradientColors(from: [.red], isDark: false).count == 1)
    }

    // MARK: Lyrics

    private func lyrics(beside files: [String: Data], preferred: LyricsSource? = nil) async throws -> (lines: [String], source: LyricsSource) {
        let library = try TestLibrary()
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaLyrics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, data) in files {
            try data.write(to: directory.appendingPathComponent(name))
        }
        let track = Track(url: directory.appendingPathComponent("song.mp3"))
        let loaded = try await LyricsLoader.loadLyrics(for: track, using: library.queue, preferred: preferred)
        return (loaded.lyrics.map(\.text), loaded.source)
    }

    @Test("an LRC file beside the track is preferred")
    func lrc() async throws {
        let result = try await lyrics(beside: [
            "song.lrc": Data("[00:01.00]one\n[00:02.00]two".utf8),
            "song.srt": Data("1\n00:00:01,000 --> 00:00:02,000\nother\n".utf8)
        ])
        #expect(result.lines == ["one", "two"])
        #expect(result.source == .lrc)
    }

    @Test("a chosen source overrides the order, and falls back when it's missing")
    func chosenSource() async throws {
        let files = [
            "song.lrc": Data("[00:01.00]one".utf8),
            "song.srt": Data("1\n00:00:01,000 --> 00:00:02,000\nother\n".utf8)
        ]
        let chosen = try await lyrics(beside: files, preferred: .srt)
        #expect(chosen.source == .srt)

        let missing = try await lyrics(beside: files, preferred: .ttml)
        #expect(missing.source == .lrc)
    }

    @Test("an SRT file is used when there is no LRC")
    func srt() async throws {
        let result = try await lyrics(beside: [
            "song.srt": Data("1\n00:00:01,000 --> 00:00:02,000\nline\n".utf8)
        ])
        #expect(result.lines == ["line"])
        #expect(result.source == .srt)
    }

    @Test("Japanese lyrics saved as Shift JIS are read correctly")
    func shiftJIS() async throws {
        let data = try #require("[00:01.00]こんにちは".data(using: .shiftJIS))
        let result = try await lyrics(beside: ["song.lrc": data])
        #expect(result.lines == ["こんにちは"])
    }

    @Test("UTF-16 with a byte order mark is still read")
    func utf16() async throws {
        let data = try #require("[00:01.00]こんにちは".data(using: .utf16))
        let result = try await lyrics(beside: ["song.lrc": data])
        #expect(result.lines == ["こんにちは"])
    }

    @Test("no file and no stored lyrics gives nothing")
    func none() async throws {
        let result = try await lyrics(beside: [:])
        #expect(result.lines.isEmpty)
        #expect(result.source == LyricsSource.none)
    }
}
