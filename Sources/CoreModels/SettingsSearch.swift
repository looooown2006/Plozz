import Foundation

public enum SettingsSearchLabel: Sendable {
    case localized(LocalizedStringResource)
    case verbatim(String)

    public func resolved(locale: Locale) -> String {
        switch self {
        case .localized(var resource):
            resource.locale = locale
            return String(localized: resource) // l10n:content - Search tokenization and breadcrumb joining resolve existing resources for the current locale.
        case .verbatim(let value):
            return value
        }
    }
}

public enum SettingsSearchQualityNetwork: String, CaseIterable, Sendable {
    case local, remote, cellular

    public var title: LocalizedStringResource {
        switch self {
        case .local: "Local network"
        case .remote: "Remote Wi-Fi / Ethernet"
        case .cellular: "Cellular"
        }
    }

    public var keyPath: WritableKeyPath<StreamingQualitySettings, StreamingQuality> {
        switch self {
        case .local: \.local
        case .remote: \.remote
        case .cellular: \.cellular
        }
    }
}

public enum SettingsSearchSubtitlePage: String, CaseIterable, Sendable {
    case appearance, outline, background, formatting, dual

    public var title: LocalizedStringResource {
        switch self {
        case .appearance: "Appearance"
        case .outline: "Shadow & Outline"
        case .background: "Background"
        case .formatting: "Subtitle file formatting"
        case .dual: "Dual Subtitles"
        }
    }
}

public enum SettingsSearchPage: String, CaseIterable, Sendable {
    case playback, subtitles, subtitleStyle, theme, cards, artwork, circadian
    case allScreens, navigation, searchScreen, home, hero, detail, liveTV, language
    case heroContent, heroRatings, heroTrailers, heroDiscovery, heroLibraries, heroCollections
    case homeRows, homeRowStyle, homeFiltering, homeLabels, continueWatching, libraries, cardLabels
    case externalPlayer, skipMarkers, liveSubtitleStyle, musicPlayer, topShelf
    case downloads, profiles, sync, metadata, diagnostics, trackers, liveTVSources
    case playerTabs, playbackAdvanced, streamingAdvanced, metadataDiagnostics, detailRatingSources
    case liveTVGuide, liveTVVisibility, profileAppearance, profileSettings, accountLibraries, seerr
    case releaseNotes, publicMetaDB
    case trakt, simkl, wetrakr, anilist, myanimelist, lastfm

    public var trackerAccount: (rowID: String, name: String)? {
        switch self {
        case .publicMetaDB: ("publicmetadb", "PublicMetaDB")
        case .trakt: ("trakt", "Trakt")
        case .simkl: ("simkl", "Simkl")
        case .wetrakr: ("wetrakr", "WeTrakr")
        case .anilist: ("anilist", "AniList")
        case .myanimelist: ("mal", "MyAnimeList")
        case .lastfm: ("lastfm", "Last.fm")
        default: nil
        }
    }

    public var path: [SettingsSearchLabel] {
        if self == .seerr { return [.verbatim("Seerr")] }
        if let trackerAccount { return SettingsSearchPage.trackers.path + [.verbatim(trackerAccount.name)] }
        return localizedPath.map(SettingsSearchLabel.localized)
    }

    private var localizedPath: [LocalizedStringResource] {
        switch self {
        case .playback: ["Playback"]
        case .playerTabs: ["Playback", "Player", "Player tabs"]
        case .subtitles: ["Subtitles"]
        case .subtitleStyle: ["Subtitles", "Customize subtitle style"]
        case .theme: ["Appearance", "Theme"]
        case .cards: ["Appearance", "Cards"]
        case .artwork: ["Appearance", "Artwork"]
        case .circadian: ["Appearance", "Circadian Mode"]
        case .allScreens: ["Screens & Navigation", "All screens"]
        case .navigation: ["Screens & Navigation", "App navigation"]
        case .searchScreen: ["Screens & Navigation", "Search"]
        case .home: ["Screens & Navigation", "Home"]
        case .hero: ["Screens & Navigation", "Home", "Hero"]
        case .heroContent: ["Screens & Navigation", "Home", "Hero", "Hero content sources"]
        case .heroRatings: ["Screens & Navigation", "Home", "Hero", "Ratings"]
        case .heroTrailers: ["Screens & Navigation", "Movie & show details", "Trailers & music"]
        case .heroDiscovery: ["Screens & Navigation", "Home", "Hero", "Discovery providers"]
        case .heroLibraries: ["Screens & Navigation", "Home", "Hero", "Random libraries"]
        case .heroCollections: ["Screens & Navigation", "Home", "Hero", "Collections"]
        case .homeRows: ["Screens & Navigation", "Home", "Rows"]
        case .homeRowStyle: ["Screens & Navigation", "Home", "Row style"]
        case .homeFiltering: ["Screens & Navigation", "Home", "Filtering"]
        case .homeLabels: ["Screens & Navigation", "Home", "Card labels"]
        case .continueWatching: ["Screens & Navigation", "Home", "Rows", "Continue Watching"]
        case .libraries: ["Screens & Navigation", "Libraries"]
        case .cardLabels: ["Appearance", "Cards", "Customize labels"]
        case .externalPlayer: ["Playback", "External player"]
        case .skipMarkers: ["Playback", "Intros, credits & more"]
        case .liveSubtitleStyle: ["Subtitles", "Live TV", "Customize subtitle style"]
        case .musicPlayer: ["Screens & Navigation", "Music player"]
        case .topShelf: ["Top Shelf"]
        case .downloads: ["Downloads"]
        case .profiles: ["Profiles"]
        case .sync: ["iCloud Sync"]
        case .metadata: ["Metadata Providers"]
        case .diagnostics: ["Help & Diagnostics"]
        case .trackers: ["Trackers"]
        case .liveTVSources: ["Live TV", "TV Sources"]
        case .playbackAdvanced: ["Playback", "Advanced"]
        case .streamingAdvanced: ["Playback", "Streaming quality", "Advanced"]
        case .metadataDiagnostics: ["Metadata Providers", "Diagnostics"]
        case .detailRatingSources: ["Screens & Navigation", "Movie & show details", "Rating sources & order"]
        case .liveTVGuide: ["Live TV", "Guide preferences"]
        case .liveTVVisibility: ["Live TV", "Channel visibility"]
        case .profileAppearance: ["Profiles", "Appearance"]
        case .profileSettings: ["Profiles", "Manage profile"]
        case .accountLibraries: ["Sources"]
        case .seerr, .publicMetaDB, .trakt, .simkl, .wetrakr, .anilist, .myanimelist, .lastfm: []
        case .detail: ["Screens & Navigation", "Movie & show details"]
        case .liveTV: ["Live TV"]
        case .language: ["Language"]
        case .releaseNotes: ["Release Notes"]
        }
    }

    public var symbol: String {
        switch self {
        case .playback, .playerTabs, .externalPlayer, .skipMarkers, .playbackAdvanced, .streamingAdvanced: "play.rectangle"
        case .subtitles, .subtitleStyle, .liveSubtitleStyle: "captions.bubble"
        case .theme, .cards, .artwork, .circadian, .cardLabels: "paintpalette"
        case .allScreens, .navigation, .home, .hero, .detail, .heroContent, .heroRatings,
             .heroTrailers, .heroDiscovery, .heroLibraries, .heroCollections, .homeRows, .homeRowStyle,
             .homeFiltering, .homeLabels, .continueWatching, .libraries, .musicPlayer, .topShelf, .detailRatingSources,
             .accountLibraries:
            "rectangle.3.group"
        case .liveTV, .liveTVSources, .liveTVGuide, .liveTVVisibility: "antenna.radiowaves.left.and.right"
        case .language: "globe"
        case .searchScreen: "magnifyingglass"
        case .downloads: "arrow.down.circle"
        case .profiles, .profileAppearance, .profileSettings: "person.2"
        case .sync: "icloud"
        case .metadata, .metadataDiagnostics: "sparkles.rectangle.stack"
        case .diagnostics: "ladybug"
        case .trackers, .publicMetaDB, .trakt, .simkl, .wetrakr, .anilist, .myanimelist, .lastfm: "link"
        case .seerr: "sparkles.tv"
        case .releaseNotes: "doc.text"
        }
    }

    public var requiresAdultProfile: Bool {
        switch self {
        case .downloads, .profiles, .sync, .metadata, .metadataDiagnostics, .topShelf, .seerr, .searchScreen: true
        default: false
        }
    }

    public var requiresParentalAuthorization: Bool {
        self == .accountLibraries || self == .profileSettings
    }

    public var platform: SettingsSearchEntry.Platform? {
        switch self {
        case .downloads, .streamingAdvanced, .detailRatingSources: .mobile
        case .topShelf, .lastfm: .television
        default: nil
        }
    }
}

public struct SettingsSearchEntry: Identifiable, Hashable, Sendable {
    public enum Platform: Hashable, Sendable { case television, phone, tablet, mobile }

    public let id: String
    public let page: SettingsSearchPage
    public let title: SettingsSearchLabel
    public let keywords: LocalizedStringResource
    public let platform: Platform?
    public let minimumOSVersion: Int
    public let requiresAdultProfile: Bool
    public let anchorID: String
    public let subtitlePage: SettingsSearchSubtitlePage
    public let skipKind: MediaSegment.Kind?
    public let contentCategory: SubtitleContentCategory?
    public let qualityNetwork: SettingsSearchQualityNetwork?
    public let preferredQueries: [LocalizedStringResource]

    public init(
        _ id: String, page: SettingsSearchPage, title: LocalizedStringResource,
        keywords: LocalizedStringResource, platform: Platform? = nil, minimumOSVersion: Int = 0,
        requiresAdultProfile: Bool = false, anchorID: String? = nil,
        subtitlePage: SettingsSearchSubtitlePage = .appearance, skipKind: MediaSegment.Kind? = nil,
        contentCategory: SubtitleContentCategory? = nil, qualityNetwork: SettingsSearchQualityNetwork? = nil,
        preferredQueries: [LocalizedStringResource] = []
    ) {
        self.init(
            id, page: page, title: .localized(title), keywords: keywords, platform: platform,
            minimumOSVersion: minimumOSVersion, requiresAdultProfile: requiresAdultProfile,
            anchorID: anchorID, subtitlePage: subtitlePage, skipKind: skipKind,
            contentCategory: contentCategory, qualityNetwork: qualityNetwork, preferredQueries: preferredQueries
        )
    }

    public init(
        _ id: String, page: SettingsSearchPage, title: SettingsSearchLabel,
        keywords: LocalizedStringResource, platform: Platform? = nil, minimumOSVersion: Int = 0,
        requiresAdultProfile: Bool = false, anchorID: String? = nil,
        subtitlePage: SettingsSearchSubtitlePage = .appearance, skipKind: MediaSegment.Kind? = nil,
        contentCategory: SubtitleContentCategory? = nil, qualityNetwork: SettingsSearchQualityNetwork? = nil,
        preferredQueries: [LocalizedStringResource] = []
    ) {
        self.id = id
        self.page = page
        self.title = title
        self.keywords = keywords
        self.platform = platform ?? page.platform
        self.minimumOSVersion = minimumOSVersion
        self.requiresAdultProfile = requiresAdultProfile || page.requiresAdultProfile
        self.anchorID = anchorID ?? id
        self.subtitlePage = subtitlePage
        self.skipKind = skipKind
        self.contentCategory = contentCategory
        self.qualityNetwork = qualityNetwork
        self.preferredQueries = preferredQueries
    }

    public func isAvailable(
        on platform: Platform, osVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        isKids: Bool = false, featureFlags: RuntimeFeatureFlags = .buildDefault,
        releaseChannel: AppReleaseChannel = .current
    ) -> Bool {
        osVersion >= minimumOSVersion && !(isKids && requiresAdultProfile)
            && (id != "offline-mode" || featureFlags.isEnabled(.offlineMode))
            && (page != .musicPlayer || platform == .television || releaseChannel.isBeta)
            && (self.platform == nil || self.platform == platform
                || (self.platform == .mobile && platform != .television))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public var path: [SettingsSearchLabel] {
        destinationPath(on: platform ?? .television)
    }

    public func destinationPath(on platform: Platform) -> [SettingsSearchLabel] {
        if platform != .television {
            if page == .theme { return [.localized("Appearance")] }
            if page == .musicPlayer { return [.localized("Appearance"), .localized("Music player")] }
        }
        var result: [SettingsSearchLabel] = destinationPage(on: platform).path
        if subtitlePage != .appearance {
            result.append(.localized(subtitlePage.title))
        }
        if let skipKind {
            result.append(.localized(skipKind.settingsTitle))
        }
        if let qualityNetwork {
            result.append(.localized(qualityNetwork.title))
        }
        return result
    }

    public func destinationPage(on platform: Platform) -> SettingsSearchPage {
        page
    }

    public var cardCaptionView: CardCaptionView? {
        guard anchorID.hasPrefix("card-label-view-") else { return nil }
        return CardCaptionView(rawValue: String(anchorID.dropFirst("card-label-view-".count)))
    }
}

/// A local, bounded index. Queries and results never leave the device or enter logs.
public struct SettingsSearchIndex {
    private struct Document {
        let entry: SettingsSearchEntry
        let title: String
        let words: [String]
        let aliases: String
        let preferredQueries: Set<String>
    }
    private let documents: [Document]
    private let locale: Locale

    public init(entries: [SettingsSearchEntry], locale: Locale) {
        self.locale = locale
        documents = entries.map { entry in
            func resolve(_ resource: LocalizedStringResource) -> String {
                SettingsSearchLabel.localized(resource).resolved(locale: locale)
            }
            let title = Self.normalize(entry.title.resolved(locale: locale), locale: locale)
            let aliases = Self.normalize(resolve(entry.keywords), locale: locale)
            let preferredQueries = entry.preferredQueries.map {
                Self.tokens(Self.normalize(resolve($0), locale: locale), locale: locale)
                    .filter { !Self.queryFillers.contains($0) }.joined(separator: " ")
            }
            var pathLabels: [SettingsSearchLabel] = entry.destinationPath(on: .phone)
            pathLabels.append(contentsOf: entry.destinationPath(on: .television))
            if let contentCategory = entry.contentCategory {
                pathLabels.append(.localized(contentCategory.displayName))
            }
            let path = pathLabels.map { $0.resolved(locale: locale) }.joined(separator: " ")
            var allSearchParts: [String] = [title, aliases, path]
            allSearchParts.append(contentsOf: preferredQueries)
            return Document(
                entry: entry, title: title,
                words: Self.tokens(
                    allSearchParts.joined(separator: " "), locale: locale
                ),
                aliases: aliases,
                preferredQueries: Set(preferredQueries)
            )
        }
    }

    public func results(for query: String) -> [SettingsSearchEntry] {
        let normalized = Self.normalize(String(query.prefix(256)), locale: locale)
        let words = Self.tokens(normalized, locale: locale).filter {
            !Self.queryFillers.contains($0)
        }
        guard !words.isEmpty else { return [] }
        let meaningfulQuery = words.joined(separator: " ")
        return documents.compactMap { document -> (SettingsSearchEntry, Int)? in
            let matches = words.map { word in
                document.words.map { Self.match(word, to: $0) }.max() ?? 0
            }
            guard matches.allSatisfy({ $0 > 0 }) else { return nil }
            var score = matches.reduce(0, +)
            if document.preferredQueries.contains(meaningfulQuery) { score += 1_100 }
            else if document.title == meaningfulQuery { score += 1_000 }
            else if document.title.hasPrefix(meaningfulQuery) { score += 800 }
            else if document.title.contains(meaningfulQuery) { score += 600 }
            else if document.aliases.contains(meaningfulQuery) { score += 400 }
            let titleWords = Self.tokens(document.title, locale: locale)
            score += words.map { word in titleWords.map { Self.match(word, to: $0) }.max() ?? 0 }
                .reduce(0, +)
            if document.entry.page == .liveSubtitleStyle { score -= 1 }
            return (document.entry, score)
        }
        .sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0.id < rhs.0.id : lhs.1 > rhs.1
        }
        .map(\.0)
    }

    private static let queryFillers: Set<String> = [
        "a", "an", "the", "i", "my", "me", "to", "for", "of", "is", "it",
        "how", "do", "does", "can", "could", "please", "want", "would", "like",
        "make", "setting", "settings"
    ]

    private static func normalize(_ text: String, locale: Locale) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func tokens(_ text: String, locale: Locale) -> [String] {
        normalize(text, locale: locale).split(separator: " ").map(String.init)
    }

    private static func match(_ query: String, to word: String) -> Int {
        if query == word { return 100 }
        if word.hasPrefix(query) { return 80 }
        guard query.count >= 4 else { return 0 }
        let limit = query.count >= 7 ? 2 : 1
        guard abs(query.count - word.count) <= limit else { return 0 }
        let source = Array(query), target = Array(word)
        var previous = Array(0...target.count)
        for (i, character) in source.enumerated() {
            var current = [i + 1]
            for (j, candidate) in target.enumerated() {
                current.append(min(
                    current[j] + 1, previous[j + 1] + 1,
                    previous[j] + (character == candidate ? 0 : 1)
                ))
            }
            if (current.min() ?? limit + 1) > limit { return 0 }
            previous = current
        }
        return (previous.last ?? limit + 1) <= limit ? 40 : 0
    }
}

public enum SettingsSearchCatalog {
    public static func circadianScheduleFallbacks(
        isEnabled: Bool, mode: NightShiftScheduleMode
    ) -> [String] {
        guard isEnabled else { return targets(on: .circadian) }
        var result: [String] = []
        if mode != .solar { result.append("circadian-region") }
        if mode != .manual { result.append(contentsOf: ["circadian-on", "circadian-off"]) }
        if mode == .alwaysOn { result.append("circadian-fade") }
        return result
    }

    public static let entries: [SettingsSearchEntry] = makeAllEntries()

    private static func makeAllEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = baseEntries
        for entry in baseEntries where entry.page == .subtitleStyle && entry.subtitlePage != .dual && entry.id != "file-ass-override" {
            result.append(SettingsSearchEntry(
                "live-\(entry.id)", page: .liveSubtitleStyle, title: entry.title, keywords: entry.keywords,
                platform: entry.platform, minimumOSVersion: entry.minimumOSVersion,
                anchorID: entry.anchorID, subtitlePage: entry.subtitlePage
            ))
        }
        return result
    }

    public static var carouselHeroTargets: [String] {
        entries.filter {
            [.hero, .heroContent, .heroRatings, .heroDiscovery,
             .heroLibraries, .heroCollections].contains($0.page)
                && !$0.id.hasPrefix("showcase-") && $0.id != "home-layout"
        }.map(\.id)
    }

    public static func targets(on page: SettingsSearchPage) -> [String] {
        entries.filter { $0.page == page }.map(\.id)
    }

    private static let baseEntries: [SettingsSearchEntry] = makeBaseEntries()

    private static func makeBaseEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = []
        result.reserveCapacity(256)
        result.append(contentsOf: playbackBaseEntries)
        result.append(contentsOf: subtitleAndThemeBaseEntries)
        result.append(contentsOf: screenAndLiveTVBaseEntries)
        result.append(contentsOf: homeEntries)
        result.append(contentsOf: additionalEntries)
        result.append(contentsOf: familyEntries)
        return result
    }

    private static let playbackBaseEntries: [SettingsSearchEntry] = [
        SettingsSearchEntry("disc-playback", page: .playback, title: "Disc playback",
              keywords: "blu-ray bdmv menu play video default"),
        SettingsSearchEntry("ask-before-resuming", page: .playback, title: "Ask to resume or start over",
              keywords: "continue watching restart beginning prompt confirmation resume playback"),
        SettingsSearchEntry("resume-rewind", page: .playback, title: "Rewind on resume",
              keywords: "resume rewind go back a few seconds recap where I left off"),
        SettingsSearchEntry("skip-backward", page: .playback, title: "Jump back",
              keywords: "rewind jump back seconds interval backward skip steps"),
        SettingsSearchEntry("skip-forward", page: .playback, title: "Jump forward",
              keywords: "fast forward jump ahead seconds interval forward skip steps"),
        SettingsSearchEntry("jump-without-showing-controls", page: .playback, title: "Jump without showing controls",
              keywords: "left right remote skip interval hide overlay transport", platform: .television),
        SettingsSearchEntry("auto-hide-controls", page: .playback, title: "Auto-hide controls",
              keywords: "hide player controls fade keep visible while playing paused",
              preferredQueries: ["hide player controls"]),
        SettingsSearchEntry("show-controls-on-tap", page: .playback, title: "Show and hide controls by tapping the remote",
              keywords: "show controls on tap touch surface touchpad transport overlay click", platform: .television),
        SettingsSearchEntry("version-selection", page: .playback, title: "Version selection",
              keywords: "choose select version edition video file quality ask automatically multiple versions"),
        SettingsSearchEntry("remember-series-version", page: .playback, title: "Remember series version choices",
              keywords: "remember edition file choice episodes"),
        SettingsSearchEntry("autoplay-next-episode", page: .playback, title: "Autoplay next episode",
              keywords: "automatically start play next episode binge stop after each episode continuous playback"),
        SettingsSearchEntry("autoplay-next-playlist", page: .playback, title: "Autoplay next playlist item",
              keywords: "automatically start play next video playlist continuous playback"),
        SettingsSearchEntry("player-tab-chapters", page: .playerTabs, title: "Chapters",
              keywords: "player tabs show hide chapters scenes navigation"),
        SettingsSearchEntry("player-tab-cast", page: .playerTabs, title: .localized(PlayerOptionalTab.cast.title),
              keywords: "player tabs show hide cast actors people"),
        SettingsSearchEntry("player-tab-episodes", page: .playerTabs, title: "Episodes",
              keywords: "player tabs show hide episodes season series navigation"),
        SettingsSearchEntry("player-tab-playlist", page: .playerTabs, title: "Playlist",
              keywords: "player tabs show hide playlist queue navigation"),
        SettingsSearchEntry("continue-watching-in-player", page: .playerTabs, title: .localized(PlayerOptionalTab.continueWatching.title),
              keywords: "player tabs show hide continue watching switch title resume another movie show"),
        SettingsSearchEntry("show-up-next-card", page: .playback, title: "Show Up Next card",
              keywords: "next video episode playlist popup end credits"),
        SettingsSearchEntry("audio-language", page: .playback, title: "Preferred audio language",
              keywords: "spoken language original dubbed dubbing voices movies anime"),
        SettingsSearchEntry("remember-audio", page: .playback, title: "Remember audio per series",
              keywords: "remember sound track language episodes commentary mix surround stereo"),
        SettingsSearchEntry("lossless-audio", page: .playback, title: "Prefer lossless audio",
              keywords: "sound surround compressed HDMI ARC receiver audio compatibility"),
        SettingsSearchEntry("identify-songs", page: .playback, title: "Identify songs",
              keywords: "shazam music song soundtrack what song is playing apple music"),
        SettingsSearchEntry("read-ahead", page: .playback, title: "Video buffer",
              keywords: "buffering streaming cache ahead slow network stuttering loading memory"),
        SettingsSearchEntry("video-upscaling", page: .playback, title: "Video upscaling",
              keywords: "picture resolution SDR automatic standard animation anime4k super resolution metalfx"),
        SettingsSearchEntry("live-buffer", page: .playback, title: "Live TV buffer",
              keywords: "live channel buffering cache ahead slow network memory"),
        SettingsSearchEntry("local-live-rewind", page: .playback, title: "Local live rewind",
              keywords: "iptv channel pause rewind timeshift dvr temporary storage"),
        SettingsSearchEntry("skip-intros", page: .playback, title: "Skip intros, credits & more",
              keywords: "opening ending credits recap automatically skip intro markers"),
        SettingsSearchEntry("seek-without-pausing", page: .playback, title: "Seek without pausing",
              keywords: "scrub swipe accidentally jump timeline pause seeking"),
        SettingsSearchEntry("background-audio", page: .playback, title: "Background Audio",
              keywords: "keep sound playing locked screen other apps background playback", platform: .mobile),
        SettingsSearchEntry("player-orientation", page: .playback, title: "Player orientation",
              keywords: "rotate rotation landscape lock portrait screen orientation", platform: .phone),
        SettingsSearchEntry("volume-brightness", page: .playback, title: "Volume and brightness gestures",
              keywords: "swipe sound louder quieter dim bright screen gestures gesture control", platform: .mobile),
        SettingsSearchEntry("display-fades", page: .playback, title: "Fade on display changes",
              keywords: "black screen HDR dynamic range frame rate transition", platform: .television)
    ]

    private static let subtitleAndThemeBaseEntries: [SettingsSearchEntry] = [
        SettingsSearchEntry("subtitle-default", page: .subtitles, title: "Show subtitles",
              keywords: "captions turn on off forced foreign dialogue movies anime"),
        SettingsSearchEntry("subtitle-language", page: .subtitles, title: "Subtitle language",
              keywords: "captions translation preferred language"),
        SettingsSearchEntry("subtitle-sdh", page: .subtitles, title: "SDH subtitles",
              keywords: "deaf hearing impaired closed captions sound descriptions accessibility"),
        SettingsSearchEntry("subtitle-remember", page: .subtitles, title: "Remember subtitles per series",
              keywords: "remember captions language track episodes"),
        SettingsSearchEntry("live-subtitle-style", page: .subtitles, title: "Use a separate style for Live TV",
              keywords: "live television channel captions appearance different"),
        SettingsSearchEntry("subtitle-size", page: .subtitleStyle, title: "Subtitle size",
              keywords: "make subtitles bigger larger smaller captions text size hard to read"),
        SettingsSearchEntry("subtitle-font", page: .subtitleStyle, title: "Subtitle font",
              keywords: "captions typeface lettering font family"),
        SettingsSearchEntry("subtitle-color", page: .subtitleStyle, title: "Subtitle color",
              keywords: "captions text colour yellow white"),
        SettingsSearchEntry("subtitle-reference", page: .subtitleStyle, title: "Position",
              keywords: "subtitles captions bottom of screen bottom of video picture black bars letterbox",
              preferredQueries: SubtitleStyle.PositionReference.allCases.map(\.displayName)),
        SettingsSearchEntry("subtitle-position", page: .subtitleStyle, title: "Vertical offset",
              keywords: "captions move up down vertical placement position on screen bottom top"),
        SettingsSearchEntry("subtitle-avoid-controls", page: .subtitleStyle, title: SubtitleStyle.controlAvoidanceTitle,
              keywords: "subtitles captions automatic movement move position playback controls progress bar play button overlap"),
        SettingsSearchEntry("theme", page: .theme, title: "Theme",
              keywords: "dark light mode appearance background colors colours"),
        SettingsSearchEntry("plozz-logo", page: .theme, title: "Plozz logo",
              keywords: "app icon home screen mascot classic branding"),
        SettingsSearchEntry("gradient-backgrounds", page: .theme, title: "Gradient Backgrounds",
              keywords: "background colors colours flat gradient"),
        SettingsSearchEntry("liquid-glass", page: .theme, title: "Liquid Glass",
              keywords: "transparency transparent opaque glass readable reduce effects"),
        SettingsSearchEntry("card-labels", page: .cards, title: "Labels",
              keywords: "show hide card titles names captions under posters show poster titles"),
        SettingsSearchEntry("watch-indicators", page: .cards, title: "Watch indicators",
              keywords: "watched unwatched checkmark badge status finished"),
        SettingsSearchEntry("episode-count", page: .cards, title: "Show unwatched episode count",
              keywords: "remaining episodes number badge count"),
        SettingsSearchEntry("progress-bars", page: .cards, title: "Show progress bars",
              keywords: "watched playback progress bar line card poster"),
        SettingsSearchEntry("card-style", page: .cards, title: "Style",
              keywords: "cards posters corners rounded square shape appearance"),
        SettingsSearchEntry("display-size", page: .cards, title: "Display Size",
              keywords: "make cards posters bigger larger smaller grid columns spacing scale"),
        SettingsSearchEntry("card-focus", page: .cards, title: "Focus",
              keywords: "selected card highlight zoom lift outline remote", platform: .television),
        SettingsSearchEntry("circadian", page: .circadian, title: "Circadian Mode",
              keywords: "night shift warm screen blue light evening night mode")
    ]

    private static let screenAndLiveTVBaseEntries: [SettingsSearchEntry] = [
        SettingsSearchEntry("content-ratings", page: .allScreens, title: "Show content ratings",
              keywords: "age classification badges parental PG movie rating"),
        SettingsSearchEntry("spoilers", page: .allScreens, title: "Protect unwatched episodes",
              keywords: "hide spoilers blur thumbnails unwatched episodes plot"),
        SettingsSearchEntry("hide-ratings", page: .allScreens, title: "Hide ratings until watched",
              keywords: "spoiler review scores blur hide ratings"),
        SettingsSearchEntry("navigation-layout", page: .navigation, title: "App navigation",
              keywords: "navigation tabs sidebar top bar rail menu layout", platform: .television),
        SettingsSearchEntry("navigation-order", page: .navigation, title: "Hide or Reorder Navigation",
              keywords: "move rearrange tabs libraries navigation menu order hide"),
        SettingsSearchEntry("discover-in-search", page: .searchScreen, title: "Show Discover in Search",
              keywords: "discover trending popular upcoming browse search hide"),
        SettingsSearchEntry("hero-enabled", page: .hero, title: "Show hero",
              keywords: "home hero carousel spotlight banner featured showcase enable disable turn on off hide",
              preferredQueries: ["hero", "home banner", "spotlight"]),
        SettingsSearchEntry("detail-background", page: .heroTrailers, title: "Detail background",
              keywords: "movie show details hero trailer theme music behind artwork"),
        SettingsSearchEntry("detail-size", page: .detail, title: "Logo & text size",
              keywords: "movie show details title logo synopsis description bigger larger smaller"),
        SettingsSearchEntry("detail-ratings", page: .detail, title: "Show ratings",
              keywords: "movie show ratings review scores reviews stars external"),
        SettingsSearchEntry("detail-age", page: .detail, title: "Show Common Sense age",
              keywords: "movie show family guidance recommended age children appropriate"),
        SettingsSearchEntry("live-start", page: .liveTV, title: "Live TV opens to",
              keywords: "start live channel guide categories default screen"),
        SettingsSearchEntry("channel-order", page: .liveTV, title: "Channel order",
              keywords: "sort channels alphabetically name number order"),
        SettingsSearchEntry("live-clean-channel-names", page: .liveTV, title: "Clean channel names",
              keywords: "iptv names cleanup decorations spacing region quality labels"),
        SettingsSearchEntry("guide-preferences", page: .liveTV, title: "Guide preferences",
              keywords: "channel preview keep watching browsing recently watched guide"),
        SettingsSearchEntry("channel-visibility", page: .liveTV, title: "Channel visibility",
              keywords: "hide channels favorites only guide listings filters"),
        SettingsSearchEntry("language", page: .language, title: "Language",
              keywords: "app interface translation language change menus")
    ]

    private static let familyEntries: [SettingsSearchEntry] = makeFamilyEntries()

    private static func makeFamilyEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = []
        result.append(contentsOf: makeQualityNetworkFamilyEntries())
        result.append(contentsOf: makeCardLabelFamilyEntries())
        result.append(contentsOf: makeArtworkFamilyEntries())
        result.append(contentsOf: makeContentCategoryFamilyEntries())
        result.append(contentsOf: makeSkipRuleFamilyEntries())
        return result
    }

    private static func makeQualityNetworkFamilyEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = []
        for network in SettingsSearchQualityNetwork.allCases {
            result.append(SettingsSearchEntry(
                "quality-custom-height-\(network.rawValue)", page: .streamingAdvanced,
                title: "Maximum resolution", keywords: "custom streaming quality resolution limit height",
                anchorID: "quality-custom-height", qualityNetwork: network
            ))
            result.append(SettingsSearchEntry(
                "quality-custom-bitrate-\(network.rawValue)", page: .streamingAdvanced,
                title: "Total bitrate (Kbps)", keywords: "custom streaming quality bitrate bandwidth data limit",
                anchorID: "quality-custom-bitrate", qualityNetwork: network
            ))
        }
        return result
    }

    private static func makeCardLabelFamilyEntries() -> [SettingsSearchEntry] {
        CardCaptionView.customizableCases.map { view in
            let page: SettingsSearchPage = (view == .home || view == .homeLibraries || view == .continueWatching)
                ? .homeLabels : .cardLabels
            return SettingsSearchEntry(
                "card-label-view-\(view.rawValue)",
                page: page,
                title: view.displayName,
                keywords: "card labels captions titles names text under posters show hide"
            )
        }
    }

    private static func makeArtworkFamilyEntries() -> [SettingsSearchEntry] {
        ArtworkArea.allCases.map { area in
            let platform: SettingsSearchEntry.Platform?
            if area == .topShelf || area == .music || area == .recommendedHero {
                platform = .television
            } else if area == .downloads {
                platform = .mobile
            } else {
                platform = nil
            }
            return SettingsSearchEntry(
                "artwork-view-\(area.rawValue)", page: .artwork, title: area.displayName,
                keywords: "artwork posters background backdrop logo local server library online metadata providers",
                platform: platform
            )
        }
    }

    private static func makeContentCategoryFamilyEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = []
        for category in SubtitleContentCategory.allCases where category != .other {
            result.append(SettingsSearchEntry(
                "audio-language-\(category.rawValue)", page: .playback, title: category.displayName,
                keywords: "preferred audio language spoken voices dub dubbing original",
                contentCategory: category
            ))
            result.append(SettingsSearchEntry(
                "subtitle-default-\(category.rawValue)", page: .subtitles, title: category.displayName,
                keywords: "subtitle captions show forced foreign language separate",
                contentCategory: category
            ))
            result.append(SettingsSearchEntry(
                "skip-content-\(category.rawValue)", page: .skipMarkers, title: category.displayName,
                keywords: "enable skip intros credits markers movies shows anime",
                contentCategory: category
            ))
        }
        return result
    }

    private static func makeSkipRuleFamilyEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = []
        let categories = SubtitleContentCategory.allCases.filter { $0 != .other }
        for kind in MediaSegment.Kind.skippable {
            for category in categories {
                result.append(SettingsSearchEntry(
                    "skip-rule-\(kind.rawValue)-\(category.rawValue)", page: .skipMarkers,
                    title: category.displayName, keywords: "skip behavior automatically instant manual disabled default",
                    skipKind: kind, contentCategory: category
                ))
                result.append(SettingsSearchEntry(
                    "skip-rule-\(kind.rawValue)-\(category.rawValue)-delay", page: .skipMarkers,
                    title: "Skip after", keywords: "skip delay seconds countdown wait duration",
                    skipKind: kind, contentCategory: category
                ))
            }
        }
        return result
    }

    private static let homeEntries: [SettingsSearchEntry] = makeHomeEntries()

    private static func makeHomeEntries() -> [SettingsSearchEntry] {
        var result: [SettingsSearchEntry] = homeStaticEntries
        result.append(contentsOf: makeHeroSourceEntries())
        result.append(contentsOf: makeHeroDiscoveryEntries())
        return result
    }

    private static let homeStaticEntries: [SettingsSearchEntry] = [
        SettingsSearchEntry("home-layout", page: .homeRowStyle, title: "Row style",
              keywords: "home layout classic showcase rows shelves", platform: .television),
        SettingsSearchEntry("home-row-style", page: .home, title: "Row style",
              keywords: "home layout classic showcase rows shelves", platform: .television),
        SettingsSearchEntry("hero-logo-size", page: .hero, title: "Logo size",
              keywords: "hero banner title logo bigger smaller"),
        SettingsSearchEntry("hero-text-size", page: .hero, title: "Text size",
              keywords: "hero synopsis description font bigger smaller"),
        SettingsSearchEntry("hero-items", page: .hero, title: "Items to show",
              keywords: "hero carousel banner number count limit"),
        SettingsSearchEntry("hero-auto-advance", page: .hero, title: "Advance automatically",
              keywords: "hero carousel banner rotate rotation timer slideshow"),
        SettingsSearchEntry("hero-advance-seconds", page: .hero, title: "Seconds per item",
              keywords: "hero carousel banner rotation timer delay interval speed duration"),
        SettingsSearchEntry("hero-ratings", page: .heroRatings, title: "Show ratings",
              keywords: "hero review scores stars ratings"),
        SettingsSearchEntry("hero-age", page: .heroRatings, title: "Show Common Sense age",
              keywords: "hero family guidance children recommended age"),
        SettingsSearchEntry("hero-rating-count", page: .heroRatings, title: "Maximum ratings shown",
              keywords: "hero review scores number limit"),
        SettingsSearchEntry("trailer-sources", page: .heroTrailers, title: "Trailers",
              keywords: "trailers music youtube server only off disable manual button sources"),
        SettingsSearchEntry("hero-trailers", page: .heroTrailers, title: "Home autoplay",
              keywords: "hero background video preview motion autoplay"),
        SettingsSearchEntry("hero-trailers-muted", page: .heroTrailers, title: "Start muted",
              keywords: "hero trailer sound audio silent background"),
        SettingsSearchEntry("hero-content", page: .hero, title: "Hero content sources",
              keywords: "hero banner carousel choose featured titles movies shows"),
        SettingsSearchEntry("hero-watchlist-rotation", page: .heroContent, title: "Prefer less recently shown Watchlist items",
              keywords: "hero watchlist fresh unseen rotation shuffle variety"),
        SettingsSearchEntry("hero-provider-labels", page: .heroDiscovery, title: "Show provider labels",
              keywords: "discovery recommendations provider name badges", requiresAdultProfile: true),
        SettingsSearchEntry("hero-all-libraries", page: .heroLibraries, title: "All libraries on Home",
              keywords: "hero random libraries select include movies shows"),
        SettingsSearchEntry("hero-choose-libraries", page: .heroContent, title: "Choose libraries",
              keywords: "hero random library sources choose include exclude"),
        SettingsSearchEntry("hero-choose-collections", page: .heroContent, title: "Choose collections",
              keywords: "hero collections playlists selected titles"),
        SettingsSearchEntry("showcase-logo-size", page: .homeRowStyle, title: "Logo size",
              keywords: "showcase spotlight title logo bigger smaller", platform: .television),
        SettingsSearchEntry("showcase-text-size", page: .homeRowStyle, title: "Text size",
              keywords: "showcase spotlight synopsis description font bigger smaller", platform: .television),
        SettingsSearchEntry("showcase-ratings", page: .homeRowStyle, title: "Show ratings",
              keywords: "showcase row review scores stars ratings", platform: .television),
        SettingsSearchEntry("showcase-age", page: .homeRowStyle, title: "Show Common Sense age",
              keywords: "showcase row family guidance children recommended age", platform: .television),
        SettingsSearchEntry("showcase-rating-count", page: .homeRowStyle, title: "Maximum ratings shown",
              keywords: "showcase row review scores number limit", platform: .television),
        SettingsSearchEntry("showcase-discovery-row", page: .homeRowStyle, title: "Discovery row",
              keywords: "showcase discover recommendations suggestions", platform: .television,
              requiresAdultProfile: true),
        SettingsSearchEntry("home-rows", page: .home, title: "Rows",
              keywords: "home shelves hubs sections rearrange order hide show customization"),
        SettingsSearchEntry("home-labels", page: .home, title: "Card labels",
              keywords: "home cards captions titles names posters thumbnails"),
        SettingsSearchEntry("home-filtering", page: .home, title: "Filtering",
              keywords: "home hide watched completed finished"),
        SettingsSearchEntry("home-hide-watched-recently-added", page: .homeFiltering, title: "Recently Added",
              keywords: "hide watched recently added home rows"),
        SettingsSearchEntry("hero-hide-watched", page: .homeFiltering, title: "Hero & discovery",
              keywords: "hide watched completed finished hero discovery"),
        SettingsSearchEntry("home-row-preset", page: .homeRows, title: "Preset",
              keywords: "home rows shelves hubs sections reset standard customize"),
        SettingsSearchEntry("home-row-arrangement", page: .homeRows, title: "Home rows",
              keywords: "add remove reorder rearrange move hide show home shelves hubs sections collections"),
        SettingsSearchEntry("continue-artwork-layout", page: .continueWatching, title: "Artwork choices",
              keywords: "continue watching thumbnail poster landscape portrait series artwork logo"),
        SettingsSearchEntry("continue-playback-details", page: .continueWatching, title: "Playback details",
              keywords: "continue watching duration remaining time progress"),
        SettingsSearchEntry("continue-labels", page: .continueWatching, title: "Labels",
              keywords: "continue watching title captions episode name number"),
        SettingsSearchEntry("continue-next-up", page: .continueWatching, title: "Include Next Up",
              keywords: "merge combine continue watching next up next episode"),
        SettingsSearchEntry("continue-action", page: .continueWatching, title: "When selecting an item",
              keywords: "continue watching tap click center button play details resume")
    ]

    private static func makeHeroSourceEntries() -> [SettingsSearchEntry] {
        HeroSourceKind.allCases.map { source in
            SettingsSearchEntry(
                "hero-source-\(source.rawValue)", page: .heroContent, title: source.displayName,
                keywords: "hero banner carousel featured content source include exclude enable disable",
                requiresAdultProfile: source == .featured
            )
        }
    }

    private static func makeHeroDiscoveryEntries() -> [SettingsSearchEntry] {
        HeroDiscoverySource.allCases.map { source in
            SettingsSearchEntry(
                "hero-discovery-\(source.rawValue)", page: .heroDiscovery, title: .verbatim(source.displayName),
                keywords: "discovery suggestions recommendations provider enable disable",
                requiresAdultProfile: true
            )
        }
    }

    public static func entry(id: String) -> SettingsSearchEntry? {
        entries.first { $0.id == id }
    }

    public static func entries(
        on platform: SettingsSearchEntry.Platform,
        osVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion, isKids: Bool = false,
        featureFlags: RuntimeFeatureFlags = .buildDefault, releaseChannel: AppReleaseChannel = .current
    ) -> [SettingsSearchEntry] {
        entries.filter {
            $0.isAvailable(on: platform, osVersion: osVersion, isKids: isKids,
                           featureFlags: featureFlags, releaseChannel: releaseChannel)
        }
    }
}
