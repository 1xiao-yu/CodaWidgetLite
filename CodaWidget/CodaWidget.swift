import SwiftUI
import WidgetKit
import AppIntents
import UIKit

// MARK: - Shared App Group & Keys

enum CodaSharedConfig {
    /// Primary App Group used by CodaTweak v2.6
    static let primaryAppGroup = "group.wow.caicai.coda"

    /// Shared UserDefaults keys
    static let keyTitle = "title"
    static let keyArtist = "artist"
    static let keyAlbum = "album"
    static let keyIsPlaying = "isPlaying"
    static let keyUpdatedAt = "updatedAt"
    static let keyBackgroundMode = "widgetBackgroundMode" // "system" | "dark" | "light" | "tint"

    /// Shared cover filename inside the App Group container
    static let coverFilename = "cover.jpg"

    /// Darwin notification posted when tapping Play/Pause on the widget
    static let toggleNotificationName = "coda.widget.toggle"

    /// URL scheme to open Coda (with optional ?play=1 to resume when suspended)
    static let openAppURL = URL(string: "coda-widget://open")!

    /// Signing tools may rename the App Group when the bundle ID changes,
    /// so enumerate every candidate: groups from embedded.mobileprovision
    /// (appex and host app), group.<host bundle ID>, the original group,
    /// and any Info.plist override. Reads scan all candidates.
    static func candidateAppGroups() -> [String] {
        var groups: [String] = []
        func add(_ g: String?) {
            if let g, !g.isEmpty, !groups.contains(g) { groups.append(g) }
        }
        // embedded.mobileprovision in the appex and in the host app
        var provisionURLs: [URL] = []
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            provisionURLs.append(url)
        }
        let hostProvision = Bundle.main.bundleURL
            .deletingLastPathComponent()   // PlugIns
            .deletingLastPathComponent()   // Coda.app
            .appendingPathComponent("embedded.mobileprovision")
        provisionURLs.append(hostProvision)
        for url in provisionURLs {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .isoLatin1),
                  let start = text.range(of: "<?xml"),
                  let end = text.range(of: "</plist>"),
                  start.lowerBound < end.upperBound else { continue }
            let plistText = String(text[start.lowerBound..<end.upperBound])
            guard let plistData = plistText.data(using: .utf8),
                  let plist = try? PropertyListSerialization.propertyList(
                      from: plistData, options: [], format: nil) as? [String: Any],
                  let entitlements = plist["Entitlements"] as? [String: Any],
                  let entitled = entitlements["com.apple.security.application-groups"]
                      as? [String] else { continue }
            entitled.forEach { add($0) }
        }
        // group.<host bundle ID> (appex ID is host ID + ".widget")
        if var bundleID = Bundle.main.bundleIdentifier {
            if bundleID.hasSuffix(".widget") {
                bundleID = String(bundleID.dropLast(".widget".count))
            }
            add("group." + bundleID)
        }
        add(primaryAppGroup)
        add(Bundle.main.object(forInfoDictionaryKey: "CodaAppGroupIdentifier") as? String)
        return groups
    }

    static func resolvedAppGroupID() -> String {
        let fm = FileManager.default
        for group in candidateAppGroups()
        where fm.containerURL(forSecurityApplicationGroupIdentifier: group) != nil {
            return group
        }
        return primaryAppGroup
    }

    static func allDefaults() -> [UserDefaults] {
        candidateAppGroups().compactMap { UserDefaults(suiteName: $0) }
    }

    static func sharedDefaults() -> UserDefaults? {
        UserDefaults(suiteName: resolvedAppGroupID())
    }

    static func sharedContainerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: resolvedAppGroupID())
    }

    static func allContainerURLs() -> [URL] {
        candidateAppGroups().compactMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    }
}

enum WidgetBackgroundMode: String {
    case system
    case dark
    case light
    case tint
}

// MARK: - App Intent (Play / Pause)

struct TogglePlayIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "播放/暂停"
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        // Optimistically flip local playing state for instant button feedback
        if let defaults = CodaSharedConfig.sharedDefaults() {
            let current = defaults.bool(forKey: CodaSharedConfig.keyIsPlaying)
            defaults.set(!current, forKey: CodaSharedConfig.keyIsPlaying)
            defaults.set(Date().timeIntervalSince1970, forKey: CodaSharedConfig.keyUpdatedAt)
        }

        // Notify Coda host app via Darwin notification
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(CodaSharedConfig.toggleNotificationName as CFString),
            nil,
            nil,
            true
        )

        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

// MARK: - Timeline Entry & Provider

struct CodaEntry: TimelineEntry {
    let date: Date
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    let artwork: UIImage?
    let backgroundMode: WidgetBackgroundMode
    let dominantColor: UIColor?
}

struct CodaProvider: TimelineProvider {
    func placeholder(in context: Context) -> CodaEntry {
        CodaEntry(
            date: Date(),
            title: "Favorite Songs",
            artist: "Coda",
            album: "",
            isPlaying: false,
            artwork: nil,
            backgroundMode: .tint,
            dominantColor: nil
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (CodaEntry) -> Void) {
        completion(loadCurrentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodaEntry>) -> Void) {
        let entry = loadCurrentEntry()
        // Periodic safety refresh (host app also triggers reloadAllTimelines on track/state changes)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private func loadCurrentEntry() -> CodaEntry {
        // Scan every candidate group; use the first that has data.
        let allDefaults = CodaSharedConfig.allDefaults()
        var title = ""
        var artist = ""
        var album = ""
        var isPlaying = false
        for defaults in allDefaults {
            let t = (defaults.string(forKey: CodaSharedConfig.keyTitle) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                title = t
                artist = (defaults.string(forKey: CodaSharedConfig.keyArtist) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                album = (defaults.string(forKey: CodaSharedConfig.keyAlbum) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                isPlaying = defaults.bool(forKey: CodaSharedConfig.keyIsPlaying)
                break
            }
        }

        var rawMode = WidgetBackgroundMode.tint.rawValue
        for defaults in allDefaults {
            if let value = defaults.string(forKey: CodaSharedConfig.keyBackgroundMode) {
                rawMode = value
                break
            }
        }
        let mode = WidgetBackgroundMode(rawValue: rawMode) ?? .tint

        var artwork: UIImage?
        for containerURL in CodaSharedConfig.allContainerURLs() {
            let coverURL = containerURL.appendingPathComponent(CodaSharedConfig.coverFilename)
            if let data = try? Data(contentsOf: coverURL) {
                artwork = UIImage(data: data)
                break
            }
        }

        let dominant = artwork?.codaAverageColor()

        return CodaEntry(
            date: Date(),
            title: title.isEmpty ? "暂无播放" : title,
            artist: title.isEmpty ? CodaSharedConfig.resolvedAppGroupID() : artist,
            album: album,
            isPlaying: isPlaying,
            artwork: artwork,
            backgroundMode: mode,
            dominantColor: dominant
        )
    }
}

// MARK: - Visual Styling Helpers

private struct WidgetPalette {
    let background: AnyShapeStyle
    let isDark: Bool

    var primaryText: Color {
        isDark ? .white : Color(white: 0.08)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.65) : Color.black.opacity(0.55)
    }

    var noteIconColor: Color {
        isDark ? .white.opacity(0.92) : Color(white: 0.12)
    }

    var pillBackground: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.08)
    }

    var pillForeground: Color {
        isDark ? .white : Color(white: 0.1)
    }

    var placeholderCardBG: Color {
        isDark ? Color(white: 0.94) : Color(white: 0.92)
    }
}

private func resolvePalette(
    mode: WidgetBackgroundMode,
    colorScheme: ColorScheme,
    dominantColor: UIColor?
) -> WidgetPalette {
    switch mode {
    case .dark:
        return WidgetPalette(
            background: AnyShapeStyle(Color(red: 0.12, green: 0.12, blue: 0.13)),
            isDark: true
        )
    case .light:
        return WidgetPalette(
            background: AnyShapeStyle(Color(red: 0.96, green: 0.96, blue: 0.97)),
            isDark: false
        )
    case .system:
        let isDark = colorScheme == .dark
        let bg = isDark
            ? Color(red: 0.12, green: 0.12, blue: 0.13)
            : Color(red: 0.96, green: 0.96, blue: 0.97)
        return WidgetPalette(background: AnyShapeStyle(bg), isDark: isDark)
    case .tint:
        guard let dom = dominantColor else {
            // Fallback to system appearance when no artwork is available
            let isDark = colorScheme == .dark
            let bg = isDark
                ? Color(red: 0.12, green: 0.12, blue: 0.13)
                : Color(red: 0.96, green: 0.96, blue: 0.97)
            return WidgetPalette(background: AnyShapeStyle(bg), isDark: isDark)
        }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        dom.getRed(&r, green: &g, blue: &b, alpha: &a)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let isDark = luminance < 0.56

        let topColor = Color(dom).opacity(isDark ? 0.92 : 0.85)
        let bottomColor = isDark
            ? Color(red: max(r * 0.42, 0.06), green: max(g * 0.42, 0.06), blue: max(b * 0.42, 0.08))
            : Color(red: min(r * 0.68 + 0.30, 0.97), green: min(g * 0.68 + 0.30, 0.97), blue: min(b * 0.68 + 0.30, 0.98))

        let gradient = LinearGradient(
            colors: [topColor, bottomColor],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        return WidgetPalette(background: AnyShapeStyle(gradient), isDark: isDark)
    }
}

private extension UIImage {
    func codaAverageColor() -> UIColor? {
        guard let input = CIImage(image: self) else { return nil }
        let extent = input.extent
        let vector = CIVector(x: extent.origin.x, y: extent.origin.y, z: extent.size.width, w: extent.size.height)
        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: input,
            kCIInputExtentKey: vector
        ]), let output = filter.outputImage else { return nil }

        var bitmap = [UInt8](repeating: 0, count: 4)
        let context = CIContext(options: [.workingColorSpace: kCFNull!])
        context.render(
            output,
            toBitmap: &bitmap,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )
        return UIColor(
            red: CGFloat(bitmap[0]) / 255.0,
            green: CGFloat(bitmap[1]) / 255.0,
            blue: CGFloat(bitmap[2]) / 255.0,
            alpha: 1.0
        )
    }
}

// MARK: - Shared UI Components

// Coda app icon shown at the widget's top-right corner (embedded PNG).
private struct AppIconBadge: View {
    let size: CGFloat
    private static let iconImage: UIImage? =
        Data(base64Encoded: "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").flatMap { UIImage(data: $0) }

    var body: some View {
        if let icon = Self.iconImage {
            Image(uiImage: icon)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            Image(systemName: "music.note")
                .font(.system(size: size * 0.8, weight: .semibold))
        }
    }
}

private struct ArtworkView: View {
    let image: UIImage?
    let size: CGFloat
    let cornerRadius: CGFloat
    let placeholderBG: Color

    var body: some View {
        Group {
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    placeholderBG
                    Image(systemName: "star.fill")
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(Color(red: 0.99, green: 0.22, blue: 0.30))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct PlayPillButton: View {
    let isPlaying: Bool
    let palette: WidgetPalette
    let compact: Bool

    var body: some View {
        Button(intent: TogglePlayIntent()) {
            HStack(spacing: compact ? 5 : 6) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: compact ? 11 : 13, weight: .semibold))
                Text(isPlaying ? "暂停" : "播放")
                    .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
            }
            .foregroundStyle(palette.pillForeground)
            .padding(.horizontal, compact ? 14 : 18)
            .padding(.vertical, compact ? 6.5 : 8)
            .background(palette.pillBackground, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Main Widget View (Small / Medium / Large)

struct CodaWidgetView: View {
    let entry: CodaEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    private var subtitleText: String {
        let parts = [entry.artist, entry.album].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let palette = resolvePalette(
            mode: entry.backgroundMode,
            colorScheme: colorScheme,
            dominantColor: entry.dominantColor
        )

        Group {
            switch family {
            case .systemMedium:
                mediumLayout(palette: palette)
            case .systemLarge:
                largeLayout(palette: palette)
            default:
                smallLayout(palette: palette)
            }
        }
        .widgetURL(CodaSharedConfig.openAppURL)
        .containerBackground(for: .widget) {
            Rectangle().fill(palette.background)
        }
    }

    // Apple Music Small Widget (matches reference screenshot)
    private func smallLayout(palette: WidgetPalette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                ArtworkView(
                    image: entry.artwork,
                    size: 58,
                    cornerRadius: 10,
                    placeholderBG: palette.placeholderCardBG
                )
                Spacer()
                AppIconBadge(size: 20)
                    .padding(.top, 2)
            }

            Spacer(minLength: 6)

            Text(entry.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)

            if !subtitleText.isEmpty {
                Text(subtitleText)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                    .padding(.top, 1)
            }

            Spacer(minLength: 8)

            PlayPillButton(isPlaying: entry.isPlaying, palette: palette, compact: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(14)
    }

    // Unified Apple Music Medium Widget
    private func mediumLayout(palette: WidgetPalette) -> some View {
        HStack(alignment: .center, spacing: 14) {
            ArtworkView(
                image: entry.artwork,
                size: 114,
                cornerRadius: 14,
                placeholderBG: palette.placeholderCardBG
            )

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Spacer()
                    AppIconBadge(size: 20)
                }

                Spacer(minLength: 4)

                Text(entry.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)

                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                        .padding(.top, 2)
                }

                Spacer(minLength: 10)

                PlayPillButton(isPlaying: entry.isPlaying, palette: palette, compact: false)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    // Unified Apple Music Large Widget
    private func largeLayout(palette: WidgetPalette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                ArtworkView(
                    image: entry.artwork,
                    size: 164,
                    cornerRadius: 18,
                    placeholderBG: palette.placeholderCardBG
                )
                Spacer()
                AppIconBadge(size: 24)
                    .padding(.top, 4)
            }

            Spacer(minLength: 16)

            Text(entry.title)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(2)

            if !subtitleText.isEmpty {
                Text(subtitleText)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                    .padding(.top, 4)
            }

            Spacer(minLength: 18)

            PlayPillButton(isPlaying: entry.isPlaying, palette: palette, compact: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(20)
    }
}

// MARK: - Widget & Bundle Declaration

struct CodaPlayerWidget: Widget {
    let kind: String = "CodaPlayerWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CodaProvider()) { entry in
            CodaWidgetView(entry: entry)
        }
        .configurationDisplayName("Coda 播放器")
        .description("显示当前或上次播放的歌曲，支持直接播放/暂停。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

@main
struct CodaWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodaPlayerWidget()
    }
}
