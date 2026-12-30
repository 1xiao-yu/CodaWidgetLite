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

// Send a MediaRemote command straight from the widget extension so it
// reaches Coda even when the app process is suspended after pausing.
// MRCommand: Play=0 Pause=1 Toggle=2 Stop=3 Next=4 Previous=5
private func sendMediaRemoteCommand(_ command: Int32) {
    typealias SendFn = @convention(c) (Int32, CFDictionary?) -> Bool
    guard let handle = dlopen(
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
        RTLD_NOW),
        let sym = dlsym(handle, "MRMediaRemoteSendCommand") else { return }
    let send = unsafeBitCast(sym, to: SendFn.self)
    _ = send(command, nil)
}

private func recordWidgetAction(_ action: String) {
    for defaults in CodaSharedConfig.allDefaults() {
        defaults.set(action, forKey: "lastWidgetAction")
        defaults.set(Date().timeIntervalSince1970, forKey: "lastWidgetActionAt")
    }
}

struct TogglePlayIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "播放/暂停"
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        // Optimistically flip local playing state for instant button feedback
        let allDefaults = CodaSharedConfig.allDefaults()
        let current = allDefaults.first {
            !($0.string(forKey: CodaSharedConfig.keyTitle) ?? "").isEmpty
        }?.bool(forKey: CodaSharedConfig.keyIsPlaying) ?? false
        for defaults in allDefaults {
            defaults.set(!current, forKey: CodaSharedConfig.keyIsPlaying)
            defaults.set(Date().timeIntervalSince1970, forKey: CodaSharedConfig.keyUpdatedAt)
        }

        recordWidgetAction("toggle")
        sendMediaRemoteCommand(current ? 1 : 0)
        // Notify Coda host app via Darwin notification
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(CodaSharedConfig.toggleNotificationName as CFString),
            nil,
            nil,
            true
        )

        WidgetCenter.shared.reloadTimelines(ofKind: "CodaPlayerWidget")
        return .result()
    }
}

// MARK: - Timeline Entry & Provider

// Optimistically show the predicted next/previous track from the queue
// window the tweak published, so switching feels instant. The real sync
// confirms (or corrects) it a moment later.
private func predictTrack(direction: String) {
    let allDefaults = CodaSharedConfig.allDefaults()
    for defaults in allDefaults {
        guard let json = defaults.string(forKey: "queueWindow"),
              let data = json.data(using: .utf8),
              let window = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = window[direction] as? [[String: Any]],
              let first = list.first,
              let title = first["title"] as? String, !title.isEmpty
        else { continue }
        // Only predict when the queue window is fresh and matches the
        // song currently shown; otherwise prediction can stick.
        let current = defaults.string(forKey: CodaSharedConfig.keyTitle) ?? ""
        let windowCurrent = window["current"] as? String ?? ""
        let publishedAt = window["publishedAt"] as? Double ?? 0
        guard windowCurrent == current,
              Date().timeIntervalSince1970 - publishedAt < 120 else { return }
        let artist = first["artist"] as? String ?? ""
        // Write to separate prediction keys, never overwrite the real
        // synced values (overwriting blocked the correcting sync).
        for d in allDefaults {
            d.set(title, forKey: "predictedTitle")
            d.set(artist, forKey: "predictedArtist")
            d.set(Date().timeIntervalSince1970, forKey: "predictedAt")
        }
        WidgetCenter.shared.reloadTimelines(ofKind: "CodaPlayerWidget")
        return
    }
}

struct NextTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "下一首"
    static var openAppWhenRun: Bool = false
    func perform() async throws -> some IntentResult {
        recordWidgetAction("next")
        predictTrack(direction: "next")
        sendMediaRemoteCommand(4)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("coda.widget.next" as CFString), nil, nil, true)
        // Track change takes a moment; reload a few times so the widget
        // picks up the new song without needing a pause.
        for _ in 0..<2 {
            try? await Task.sleep(nanoseconds: 600_000_000)
            WidgetCenter.shared.reloadTimelines(ofKind: "CodaPlayerWidget")
        }
        return .result()
    }
}

struct PreviousTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "上一首"
    static var openAppWhenRun: Bool = false
    func perform() async throws -> some IntentResult {
        recordWidgetAction("prev")
        predictTrack(direction: "prev")
        sendMediaRemoteCommand(5)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("coda.widget.prev" as CFString), nil, nil, true)
        // Track change takes a moment; reload a few times so the widget
        // picks up the new song without needing a pause.
        for _ in 0..<2 {
            try? await Task.sleep(nanoseconds: 600_000_000)
            WidgetCenter.shared.reloadTimelines(ofKind: "CodaPlayerWidget")
        }
        return .result()
    }
}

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
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 5, to: Date()) ?? Date().addingTimeInterval(300)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private func loadCurrentEntry() -> CodaEntry {
        // Scan every candidate group; use the first that has data.
        let allDefaults = CodaSharedConfig.allDefaults()
        var title = ""
        var artist = ""
        var album = ""
        var isPlaying = false
        var realUpdatedAt = 0.0
        // Use the suite with the newest sync, not the first with data:
        // a stale suite must never shadow the current song.
        for defaults in allDefaults {
            let t = (defaults.string(forKey: CodaSharedConfig.keyTitle) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let updatedAt = defaults.double(forKey: CodaSharedConfig.keyUpdatedAt)
            if !t.isEmpty && updatedAt >= realUpdatedAt {
                title = t
                artist = (defaults.string(forKey: CodaSharedConfig.keyArtist) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                album = (defaults.string(forKey: CodaSharedConfig.keyAlbum) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                isPlaying = defaults.bool(forKey: CodaSharedConfig.keyIsPlaying)
                realUpdatedAt = updatedAt
            }
        }
        // Fresh prediction (max 4s, newer than real sync) wins for text.
        for defaults in allDefaults {
            let predictedAt = defaults.double(forKey: "predictedAt")
            if predictedAt > realUpdatedAt,
               Date().timeIntervalSince1970 - predictedAt < 4,
               let pt = defaults.string(forKey: "predictedTitle"), !pt.isEmpty {
                title = pt
                artist = defaults.string(forKey: "predictedArtist") ?? artist
                isPlaying = true
                break
            }
        }

        var rawMode = WidgetBackgroundMode.tint.rawValue
        var bestUpdatedAt = -1.0
        for defaults in allDefaults {
            if let value = defaults.string(forKey: CodaSharedConfig.keyBackgroundMode) {
                let updatedAt = defaults.double(forKey: CodaSharedConfig.keyUpdatedAt)
                if updatedAt >= bestUpdatedAt {
                    bestUpdatedAt = updatedAt
                    rawMode = value
                }
            }
        }
        let mode = WidgetBackgroundMode(rawValue: rawMode) ?? .tint

        var artwork: UIImage?
        for containerURL in CodaSharedConfig.allContainerURLs() {
            let coverURL = containerURL.appendingPathComponent(CodaSharedConfig.coverFilename)
            if let data = try? Data(contentsOf: coverURL), data.count < 600_000,
               let image = UIImage(data: data) {
                // Downscale: oversized covers can kill the widget process
                // and freeze it on the previous song.
                let maxSide: CGFloat = 240
                let scale = min(1, maxSide / max(image.size.width, image.size.height))
                if scale < 1 {
                    let size = CGSize(width: image.size.width * scale,
                                      height: image.size.height * scale)
                    artwork = UIGraphicsImageRenderer(size: size).image { _ in
                        image.draw(in: CGRect(origin: .zero, size: size))
                    }
                } else {
                    artwork = image
                }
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

// Blue beamed note matching the Coda app icon (embedded PNG, transparent).
private struct AppNoteBadge: View {
    let size: CGFloat
    var color: Color = .white
    private static let noteImage: UIImage? =
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAFEAAABoCAYAAACJ+hxTAAAEm0lEQVR4nO2dXYhUZRjHfzNuWGyUSyGLlWwkyFiZlUVWlLaaC6amYhF9QCEbREhFFNVVV0ZE6GVFdFMk3ShE5ceFGJRfeCP4kSl+4FJKYm0RFMR28TTsMM05e3b3ed73nTPP72Y/Zs7zf/lxZs77vrP7nAqDIzhj0gvMBe4DFgJ9wC7gNeBCxSX+j17gTuBh4FFg5hjPn9FlPaLEmQ7cwaiwGydQ48NOkngNcoYtQYTNUqr7SFkl9iBn2BJgBVCzDCuDxB5gHtAPrARuCT2AdpM4DblK9iMvybkxB1MnZYlXIZIeQoTdHnU0OaQi8UrgVuQMWw7cHXc44yOGxG5E2CJE2IIIY1AlpMSXgfcD5gUjhMRu4CIwNUBWFKoBMrZTYoFgL/FaZNFeaqwlzjeunwTWEnuN6yeBtcQpxvWTIMSFpfS4RAVcogIuUQGXqIBLVMAlKuASFXCJ+ZwFvgLO5z0plZ3tFDgFbAV2AgeBC02PbwYeb3Vgp0o8iwjbgQj7ucAxG+lgiUOMCjsA/DTBOr9nPVA2iecRYdsQYUMhQttZ4i+MCtsHnIs1kHaReAkR9jWwH3lPS4YUJQ4DW5AzbC9wOupoCpCCxM+Rudj3yDSj7YgpcQPwZsR8NWKuWEohEOJJ/CNSrgmxJP4ZKdcE34BQwCUq4BIVcIkKuEQFXKICLlEBl6iAS1TAJSrgEhVwiQq4RAVcogIuUQGXqIBLVMAlKuASFXCJCrhEBVyiAi5RAZeogEsszmVZD7jE4mR2r3OJxXkr6wGXWIwXyWl4lMIfeabKLGAx8DbSZzETlyj0IZ2iliF9ybrHc3CnSqwBa4FngJsmW6yTJE5HLg7rtQt3gsQrgE/I+JcyDcou8R5gj3VImfviDBBAINhL7DOun0UN+CZUmLXEF4zrt6ICHAkZaCnxSeBqw/pZvBI60ELi9cBHwKcGtceiArwXOnSyV+ce4DZkeRSlx3UTd8UIHa/EGrI0WkuaHYgfixFaROIiZKbfbzwWDRZHyBzOk7gOeW9rJyZyF4vJsqeVxJnAcdqzmW6Mm8tsbb46LwDO0J4CAX6IkPllo8Qa8t/v7cy2wHl/AUN1iV0EnuUbsTlw3hMwOtneEDjciqMBs/5GGn5QBS4HXg0YDrYXgNWGtRu5uf5NFVgVKLQRy/YFW4CThvVBNnhP1H+oAs8bB7aiuSOcNpad5p8Dvmj8RRfwoGFgFseM6/+KTLy1++zcS4uN3lgf3h8IkHEauYFEbgPJgmxCTriWO+WxJH4XKOcicv+DZydw7HHkpTsVeAn4J+uJFQZHYiyVusgZlCHzgDXIHSNnI58EDgM/Iq+Ovf99PZFxfEsqDI6cA67THOkYfEuc92EzqoTfgQ6+fW9NFfggYN4ZpIdrqagi04BQXTAfCJQTlPrVeSBA1tMk1oFTi7rEw8C7hjlvEOfTvyA0zhNfR24Pp81TwDsGdZOhebI9AHysVPsocAPwmVK9ZGm1YlkHLJ1Ezd3IBsAcIrZtDknWsm8H8tcEy5Ee1nkcQjZ170dWIgsp4TQmjwqDhVd93cg9l6cg+4G/EefTteT4FxkKmWCXBRolAAAAAElFTkSuQmCC").flatMap { UIImage(data: $0) }
    var body: some View {
        if let img = Self.noteImage {
            Image(uiImage: img)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(color)
        } else {
            Image(systemName: "music.note")
                .font(.system(size: size * 0.85, weight: .semibold))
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

// Centered controls: previous / play-pause / next, matching circle style.
private struct ControlsRow: View {
    let isPlaying: Bool
    let palette: WidgetPalette
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 10 : 14) {
            Button(intent: PreviousTrackIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: compact ? 10 : 12, weight: .semibold))
                    .foregroundStyle(palette.pillForeground)
                    .frame(width: compact ? 26 : 30, height: compact ? 26 : 30)
                    .background(palette.pillBackground, in: Circle())
            }
            .buttonStyle(.plain)

            PlayPillButton(isPlaying: isPlaying, palette: palette, compact: compact)

            Button(intent: NextTrackIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: compact ? 10 : 12, weight: .semibold))
                    .foregroundStyle(palette.pillForeground)
                    .frame(width: compact ? 26 : 30, height: compact ? 26 : 30)
                    .background(palette.pillBackground, in: Circle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .center)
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
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(palette.pillForeground)
            .padding(.horizontal, compact ? 20 : 26)
            .padding(.vertical, compact ? 5 : 6)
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
        let parts = [entry.artist].filter { !$0.isEmpty }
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
                    size: 70,
                    cornerRadius: 6,
                    placeholderBG: palette.placeholderCardBG
                )
                Spacer()
                AppNoteBadge(size: 22, color: palette.noteIconColor)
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

            Spacer(minLength: 6)

            ControlsRow(isPlaying: entry.isPlaying, palette: palette, compact: true)

            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    // Unified Apple Music Medium Widget
    private func mediumLayout(palette: WidgetPalette) -> some View {
        HStack(alignment: .center, spacing: 14) {
            ArtworkView(
                image: entry.artwork,
                size: 110,
                cornerRadius: 8,
                placeholderBG: palette.placeholderCardBG
            )

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Spacer()
                    AppNoteBadge(size: 22, color: palette.noteIconColor)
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

                ControlsRow(isPlaying: entry.isPlaying, palette: palette, compact: false)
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
                    size: 176,
                    cornerRadius: 12,
                    placeholderBG: palette.placeholderCardBG
                )
                Spacer()
                AppNoteBadge(size: 26, color: palette.noteIconColor)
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

            Spacer(minLength: 12)

            ControlsRow(isPlaying: entry.isPlaying, palette: palette, compact: false)

            Spacer(minLength: 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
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
