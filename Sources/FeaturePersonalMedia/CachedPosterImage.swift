import Foundation
import SwiftUI
import CoreUI

#if canImport(UIKit)
import UIKit
#endif

@MainActor
public struct CachedPosterImage<Placeholder: View>: View {
    private let url: URL?
    private let variant: ArtworkImageVariant
    private let contentMode: ContentMode
    private let fadeDuration: Double
    private let onDecodedColor: (@MainActor (Color) -> Void)?
    private let placeholder: () -> Placeholder

    public init(
        url: URL?,
        variant: ArtworkImageVariant = .posterCard,
        contentMode: ContentMode = .fill,
        fadeDuration: Double = 0.22,
        onDecodedColor: (@MainActor (Color) -> Void)? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.variant = variant
        self.contentMode = contentMode
        self.fadeDuration = fadeDuration
        self.onDecodedColor = onDecodedColor
        self.placeholder = placeholder
    }

    public var body: some View {
        #if canImport(UIKit)
        let key = CacheTaskKey(url: url, variant: variant)
        PosterImageContent(
            key: key,
            contentMode: contentMode,
            fadeDuration: fadeDuration,
            onDecodedColor: onDecodedColor,
            placeholder: placeholder
        )
        .id(key)
        #else
        if let url {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                } else {
                    placeholder()
                }
            }
            .clipped()
        } else {
            placeholder()
        }
        #endif
    }
}

#if canImport(UIKit)
private struct CacheTaskKey: Hashable, Sendable {
    let url: URL?
    let variant: ArtworkImageVariant
}

@MainActor
private struct PosterImageContent<Placeholder: View>: View {
    let key: CacheTaskKey
    let contentMode: ContentMode
    let fadeDuration: Double
    let onDecodedColor: (@MainActor (Color) -> Void)?
    let placeholder: () -> Placeholder

    @State private var decodedImage: UIImage?
    @State private var loadedKey: CacheTaskKey?
    @State private var wasLoadedFromMemory = false

    var body: some View {
        let memoryImage = key.url.flatMap {
            ArtworkImageCache.shared.cachedImage(for: $0, variant: key.variant)
        }
        let activeImage = (loadedKey == key ? decodedImage : nil) ?? memoryImage

        ZStack {
            if let image = activeImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(wasLoadedFromMemory || decodedImage == nil ? .identity : .opacity)
            } else {
                placeholder()
                    .transition(.opacity)
            }
        }
        .clipped()
        .task(id: key) { @MainActor in
            await load(for: key)
        }
    }

    private func load(for targetKey: CacheTaskKey) async {
        guard !Task.isCancelled, let url = targetKey.url else { return }

        if let cached = (loadedKey == targetKey ? decodedImage : nil)
            ?? ArtworkImageCache.shared.cachedImage(for: url, variant: targetKey.variant) {
            guard !Task.isCancelled, key == targetKey else { return }
            if loadedKey != targetKey || decodedImage == nil {
                wasLoadedFromMemory = true
                loadedKey = targetKey
                decodedImage = cached
            }
            reportColor(from: cached, for: url, variant: targetKey.variant)
            return
        }

        guard let image = await ArtworkImageCache.shared.image(for: url, variant: targetKey.variant),
              !Task.isCancelled,
              key == targetKey
        else { return }

        wasLoadedFromMemory = false
        withAnimation(.easeOut(duration: fadeDuration)) {
            loadedKey = targetKey
            decodedImage = image
        }
        reportColor(from: image, for: url, variant: targetKey.variant)
    }

    private func reportColor(
        from image: UIImage,
        for url: URL,
        variant: ArtworkImageVariant
    ) {
        guard let onDecodedColor else { return }
        if let color = HeroDominantColorCache.color(for: url, variant: variant)
            ?? HeroDominantColorCache.extractAndStore(from: image, for: url, variant: variant) {
            onDecodedColor(color)
        }
    }
}
#endif

@MainActor
public enum HeroDominantColorCache {
    #if canImport(UIKit)
    private struct Entry {
        let key: CacheTaskKey
        let color: Color
    }

    private static let capacity = 128
    private static var entries: [Entry] = []
    #endif

    public static func color(for url: URL, variant: ArtworkImageVariant) -> Color? {
        #if canImport(UIKit)
        let key = CacheTaskKey(url: url, variant: variant)
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.color
        #else
        return nil
        #endif
    }

    #if canImport(UIKit)
    public static func extractAndStore(
        from image: UIImage,
        for url: URL,
        variant: ArtworkImageVariant
    ) -> Color? {
        if let existing = color(for: url, variant: variant) {
            return existing
        }
        guard let first = ArtworkColorExtractor.palette(from: image, maxColors: 3).first else {
            return nil
        }
        let source = UIColor(first)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        if !source.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil) {
            guard source.getWhite(&brightness, alpha: nil) else { return nil }
            hue = 0
            saturation = 0
        }
        let adjusted = Color(
            uiColor: UIColor(
                hue: hue,
                saturation: min(max(saturation, 0.18), 0.68),
                brightness: min(max(brightness, 0.24), 0.52),
                alpha: 1
            )
        )
        while entries.count >= capacity {
            entries.removeFirst()
        }
        entries.append(Entry(key: CacheTaskKey(url: url, variant: variant), color: adjusted))
        return adjusted
    }
    #endif
}
