import Foundation
import MediaTransportCore

// MARK: - Resolved Playable Media & Transfer Outcomes

/// A single cloud video/audio file resolved after share transfer and ready for immediate streaming in Plozz.
public struct CloudSharePlayableMedia: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let fileName: String
    public let relativePath: String
    public let stableFileID: String?
    public let streamURL: URL
    public let byteSize: Int64
    public let httpHeaders: [String: String]
    public let provider: CloudDriveProvider
    public let accountID: String
    public let accountDisplayName: String
    public let savedFolderPath: String

    public init(
        id: String,
        title: String,
        fileName: String,
        relativePath: String,
        stableFileID: String? = nil,
        streamURL: URL,
        byteSize: Int64 = 0,
        httpHeaders: [String: String] = [:],
        provider: CloudDriveProvider,
        accountID: String,
        accountDisplayName: String,
        savedFolderPath: String
    ) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.relativePath = relativePath
        self.stableFileID = stableFileID
        self.streamURL = streamURL
        self.byteSize = max(0, byteSize)
        self.httpHeaders = httpHeaders
        self.provider = provider
        self.accountID = accountID
        self.accountDisplayName = accountDisplayName
        self.savedFolderPath = savedFolderPath
    }
}

/// Outcome of saving a search result share link into a user's cloud drive.
public enum CloudShareSaveOutcome: Sendable {
    case saved(
        provider: CloudDriveProvider,
        account: CloudDriveAccount,
        folderPath: String,
        savedCount: Int,
        savedFileIDs: [String]
    )
    case requiresExternalOpen(
        provider: CloudDriveProvider?,
        shareURL: URL,
        extractionCode: String?,
        reason: String
    )
}

/// Outcome of "搜出来 -> 一键转存并直接播放".
public struct CloudShareInstantPlayOutcome: Sendable {
    public let saveOutcome: CloudShareSaveOutcome
    public let primaryMedia: CloudSharePlayableMedia
    public let playlist: [CloudSharePlayableMedia]

    public init(
        saveOutcome: CloudShareSaveOutcome,
        primaryMedia: CloudSharePlayableMedia,
        playlist: [CloudSharePlayableMedia]
    ) {
        self.saveOutcome = saveOutcome
        self.primaryMedia = primaryMedia
        self.playlist = playlist
    }
}

// MARK: - Orchestrator

/// Coordinates direct share saving to any chosen cloud folder and "save + resolve + play immediately"
/// across Quark Pan and Baidu Pan accounts connected in Plozz.
public struct CloudShareTransferOrchestrator: Sendable {
    private let accountStore: CloudDriveAccountStore
    private let quarkClient: QuarkPanClient
    private let quarkShareService: QuarkPanShareService
    private let baiduClient: BaiduPanClient
    private let baiduShareService: BaiduPanShareService
    private let oauthClient: CloudDriveOAuthClient

    public static let playableVideoExtensions: Set<String> = [
        "mp4", "mkv", "mov", "m4v", "ts", "m2ts", "avi", "flv", "webm", "rmvb", "wmv", "mpg", "mpeg", "iso"
    ]

    public static let playableAudioExtensions: Set<String> = [
        "flac", "ape", "wav", "alac", "dsd", "dsf", "dff", "mp3", "m4a", "aac", "ogg", "opus"
    ]

    public init(
        accountStore: CloudDriveAccountStore = .shared,
        quarkClient: QuarkPanClient = QuarkPanClient(),
        baiduClient: BaiduPanClient = BaiduPanClient(),
        oauthClient: CloudDriveOAuthClient = CloudDriveOAuthClient()
    ) {
        self.accountStore = accountStore
        self.quarkClient = quarkClient
        self.quarkShareService = QuarkPanShareService(client: quarkClient)
        self.baiduClient = baiduClient
        self.baiduShareService = BaiduPanShareService(client: baiduClient)
        self.oauthClient = oauthClient
    }

    private func withAutoRefresh<T>(
        for account: CloudDriveAccount,
        operation: (CloudDriveTokens) async throws -> T
    ) async throws -> T {
        guard var tokens = await accountStore.tokens(for: account.id) else {
            throw MediaTransportError.authentication(reason: "\(account.displayName) 登录凭证已失效，请重新登录")
        }
        if account.provider == .baiduPan && BaiduPanClient.isWebCookieAuth(tokens) {
            let bootstrapped = await baiduClient.ensureWebSessionSTOKEN(tokens: tokens)
            if BaiduPanShareService.extractCookieHeader(from: bootstrapped) != BaiduPanShareService.extractCookieHeader(from: tokens) {
                _ = try? await accountStore.saveTokensIfAccountExists(bootstrapped, for: account.id)
                tokens = bootstrapped
            }
        }
        do {
            return try await operation(tokens)
        } catch MediaTransportError.authentication {
            let refreshed = try await CloudDriveRefreshCoordinator.shared.refresh(
                accountID: account.id,
                provider: account.provider,
                store: accountStore,
                oauth: oauthClient,
                fallbackConfig: CloudDriveOAuthConfig.fromBundle(provider: account.provider),
                failedAccessToken: tokens.accessToken
            )
            return try await operation(refreshed)
        }
    }

    /// Saves a share link into `destinationRelativePath` inside `account`, auto-creating missing folders.
    public func saveToFolder(
        shareURL: URL,
        extractionCode: String?,
        cloudKind: PanResourceCloudKind,
        account: CloudDriveAccount?,
        destinationRelativePath: String,
        selectedQuarkItems: [QuarkPanShareFileItem]? = nil
    ) async throws -> CloudShareSaveOutcome {
        let shareInput = buildShareInput(url: shareURL, extractionCode: extractionCode)

        guard let targetAccount = account else {
            let reason = cloudKind.plozzProvider.map { "请先在「资源库」登录\($0.displayName)账号，或点击外部打开" }
                ?? "当前网盘暂不支持应用内直存，请外部打开保存"
            return .requiresExternalOpen(
                provider: cloudKind.plozzProvider,
                shareURL: shareURL,
                extractionCode: extractionCode,
                reason: reason
            )
        }

        guard let tokens = await accountStore.tokens(for: targetAccount.id) else {
            throw MediaTransportError.authentication(reason: "\(targetAccount.displayName) 登录凭证已失效，请重新登录")
        }

        let cleanDest = try Self.sanitizeRelativePath(destinationRelativePath)
        plozzDebugLog("转存", "开始云盘转存", meta: ["provider": targetAccount.provider.rawValue, "dest": cleanDest.isEmpty ? "/" : cleanDest])

        switch targetAccount.provider {
        case .quarkPan:
            guard let parsed = QuarkPanShareService.parseShareLink(shareInput) else {
                throw MediaTransportError.invalidInput(reason: "无法识别夸克网盘分享链接")
            }
            return try await withAutoRefresh(for: targetAccount) { activeTokens in
                plozzDebugLog("转存", "获取夸克分享凭证")
                let overrideCode = extractionCode?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectivePasscode = (overrideCode?.isEmpty == false) ? overrideCode : parsed.passcode
                let session = try await quarkShareService.fetchShareToken(
                    pwdID: parsed.pwdID,
                    passcode: effectivePasscode,
                    tokens: activeTokens
                )
                let itemsToSave: [QuarkPanShareFileItem]
                if let selectedQuarkItems, !selectedQuarkItems.isEmpty {
                    itemsToSave = selectedQuarkItems
                } else {
                    itemsToSave = try await fetchAllQuarkShareRootItems(
                        pwdID: parsed.pwdID,
                        stoken: session.stoken,
                        tokens: activeTokens
                    )
                }
                plozzDebugLog("转存", "夸克分享文件列表已读取", meta: ["count": String(itemsToSave.count)])
                let destFID = try await quarkClient.ensureFolderPath(
                    relativePath: cleanDest,
                    rootPath: targetAccount.rootPath,
                    tokens: activeTokens
                )
                plozzDebugLog("转存", "夸克目标目录已就绪", meta: ["destFID": destFID])
                let result = try await quarkShareService.saveSharedFiles(
                    pwdID: parsed.pwdID,
                    stoken: session.stoken,
                    items: itemsToSave,
                    toParentFID: destFID,
                    tokens: activeTokens,
                    pollUntilComplete: true
                )
                plozzDebugLog("转存", "夸克转存完成", meta: ["savedCount": String(result.savedCount), "savedFileIDs": String(result.savedFileIDs.count)])
                return .saved(
                    provider: .quarkPan,
                    account: targetAccount,
                    folderPath: cleanDest.isEmpty ? "/" : "/\(cleanDest)",
                    savedCount: result.savedCount,
                    savedFileIDs: result.savedFileIDs
                )
            }

        case .baiduPan:
            guard BaiduPanShareService.hasWebTransferCookies(in: tokens) else {
                return .requiresExternalOpen(
                    provider: .baiduPan,
                    shareURL: shareURL,
                    extractionCode: extractionCode,
                    reason: "百度网盘 OAuth 模式暂不支持静默转存；已自动复制提取码，可外部打开保存或在账号设置补充 Cookie 开启应用内一键直存。"
                )
            }
            return try await withAutoRefresh(for: targetAccount) { activeTokens in
                let result = try await baiduShareService.transferShare(
                    shareInput: shareInput,
                    toRelativePath: cleanDest,
                    rootPath: targetAccount.rootPath,
                    tokens: activeTokens
                )
                plozzDebugLog("转存", "百度转存完成", meta: ["savedCount": String(result.transferredCount)])
                return .saved(
                    provider: .baiduPan,
                    account: targetAccount,
                    folderPath: result.destinationPath,
                    savedCount: result.transferredCount,
                    savedFileIDs: []
                )
            }

        default:
            return .requiresExternalOpen(
                provider: targetAccount.provider,
                shareURL: shareURL,
                extractionCode: extractionCode,
                reason: "\(targetAccount.provider.displayName)暂不支持应用内自动转存，请外部打开保存后在「资源库」直接播放。"
            )
        }
    }

    /// Saves a share link into a dedicated folder, locates the playable video file(s), resolves direct streaming URLs,
    /// and returns a ready-to-play primary item + episode playlist.
    public func saveAndPrepareInstantPlay(
        shareURL: URL,
        extractionCode: String?,
        cloudKind: PanResourceCloudKind,
        account: CloudDriveAccount,
        destinationRelativePath: String,
        selectedQuarkItems: [QuarkPanShareFileItem]? = nil
    ) async throws -> CloudShareInstantPlayOutcome {
        guard let tokens = await accountStore.tokens(for: account.id) else {
            throw MediaTransportError.authentication(reason: "\(account.displayName) 登录凭证已失效，请重新登录")
        }

        let cleanDest = try Self.sanitizeRelativePath(destinationRelativePath)

        // Snapshot pre-existing files so instant-play selects newly saved media instead of stale leftover items.
        let preSnapshot: [RemoteFileEntry]
        switch account.provider {
        case .quarkPan:
            preSnapshot = (try? await withAutoRefresh(for: account) { activeTokens in
                try await collectPlayableEntries(client: quarkClient, folderRelativePath: cleanDest, rootPath: account.rootPath, tokens: activeTokens, maxDepth: 2)
            }) ?? []
        case .baiduPan:
            preSnapshot = (try? await withAutoRefresh(for: account) { activeTokens in
                try await collectPlayableEntries(client: baiduClient, folderRelativePath: cleanDest, rootPath: account.rootPath, tokens: activeTokens, maxDepth: 2)
            }) ?? []
        default:
            preSnapshot = []
        }
        let preExistingPaths = Set(preSnapshot.map(\.relativePath))
        let preExistingIDs = Set(preSnapshot.compactMap(\.stableFileID))

        let saveOutcome = try await saveToFolder(
            shareURL: shareURL,
            extractionCode: extractionCode,
            cloudKind: cloudKind,
            account: account,
            destinationRelativePath: destinationRelativePath,
            selectedQuarkItems: selectedQuarkItems
        )

        guard case let .saved(provider, savedAccount, folderPath, _, savedFileIDs) = saveOutcome else {
            if case let .requiresExternalOpen(_, _, _, reason) = saveOutcome {
                throw MediaTransportError.authentication(reason: reason)
            }
            throw MediaTransportError.transport(code: 500)
        }

        switch provider {
        case .quarkPan:
            plozzDebugLog("转存", "扫描夸克可播文件")
            let entries = try await withAutoRefresh(for: savedAccount) { refreshedTokens in
                try await collectPlayableEntries(
                    client: quarkClient,
                    folderRelativePath: cleanDest,
                    rootPath: savedAccount.rootPath,
                    tokens: refreshedTokens,
                    maxDepth: 4
                )
            }
            let prioritized = prioritizeSavedEntries(
                entries,
                savedFileIDs: savedFileIDs,
                excludingPaths: preExistingPaths,
                excludingFileIDs: preExistingIDs
            )
            guard let firstEntry = prioritized.first else {
                // Fallback: only resolve directly by FID if `selectedQuarkItems` confirms a non-folder media file.
                if let fid = savedFileIDs.first, !fid.isEmpty,
                   let matchingFile = selectedQuarkItems?.first(where: { !$0.isDirectory && Self.isPlayableMediaFile($0.fileName) }) {
                    let (desc, resolvedTokens) = try await withAutoRefresh(for: savedAccount) { refreshedTokens in
                        let desc = try await quarkClient.resolveDownloadByFID(fid: fid, tokens: refreshedTokens)
                        return (desc, refreshedTokens)
                    }
                    let media = buildPlayableMedia(
                        entryName: matchingFile.fileName,
                        relativePath: cleanDest.isEmpty ? matchingFile.fileName : "\(cleanDest)/\(matchingFile.fileName)",
                        stableFileID: fid,
                        descriptor: desc,
                        account: savedAccount,
                        tokens: resolvedTokens,
                        savedFolderPath: folderPath
                    )
                    return CloudShareInstantPlayOutcome(saveOutcome: saveOutcome, primaryMedia: media, playlist: [media])
                }
                throw MediaTransportError.protocolViolation(reason: "转存成功但目录内未找到可播放视频文件")
            }

            plozzDebugLog("转存", "解析夸克播放地址", meta: ["file": firstEntry.name])
            let (primaryDesc, resolvedTokens) = try await withAutoRefresh(for: savedAccount) { refreshedTokens in
                let desc = try await resolveEntryDescriptor(
                    entry: firstEntry,
                    client: quarkClient,
                    rootPath: savedAccount.rootPath,
                    tokens: refreshedTokens
                )
                return (desc, refreshedTokens)
            }
            let primaryMedia = buildPlayableMedia(
                entryName: firstEntry.name,
                relativePath: firstEntry.relativePath,
                stableFileID: firstEntry.stableFileID,
                descriptor: primaryDesc,
                account: savedAccount,
                tokens: resolvedTokens,
                savedFolderPath: folderPath
            )
            var playlist: [CloudSharePlayableMedia] = [primaryMedia]
            for sibling in prioritized.dropFirst().prefix(5) {
                if let (siblingDesc, siblingTokens) = try? await withAutoRefresh(for: savedAccount, operation: { refreshedTokens in
                    let desc = try await resolveEntryDescriptor(
                        entry: sibling,
                        client: quarkClient,
                        rootPath: savedAccount.rootPath,
                        tokens: refreshedTokens
                    )
                    return (desc, refreshedTokens)
                }) {
                    playlist.append(buildPlayableMedia(
                        entryName: sibling.name,
                        relativePath: sibling.relativePath,
                        stableFileID: sibling.stableFileID,
                        descriptor: siblingDesc,
                        account: savedAccount,
                        tokens: siblingTokens,
                        savedFolderPath: folderPath
                    ))
                }
            }
            return CloudShareInstantPlayOutcome(
                saveOutcome: saveOutcome,
                primaryMedia: primaryMedia,
                playlist: playlist
            )

        case .baiduPan:
            let entries = try await withAutoRefresh(for: savedAccount) { refreshedTokens in
                try await collectPlayableEntries(
                    client: baiduClient,
                    folderRelativePath: cleanDest,
                    rootPath: savedAccount.rootPath,
                    tokens: refreshedTokens,
                    maxDepth: 4
                )
            }
            let prioritized = prioritizeSavedEntries(
                entries,
                savedFileIDs: savedFileIDs,
                excludingPaths: preExistingPaths,
                excludingFileIDs: preExistingIDs
            )
            plozzDebugLog("播放", "百度转存后扫描可播视频", meta: ["count": String(prioritized.count), "folder": cleanDest])
            guard let firstEntry = prioritized.first else {
                plozzDebugLog("播放", level: "error", "百度转存目录未发现可播视频", meta: ["folder": cleanDest])
                throw MediaTransportError.protocolViolation(reason: "转存成功但目录内未找到可播放视频文件")
            }
            let (primaryDesc, resolvedTokens) = try await withAutoRefresh(for: savedAccount) { refreshedTokens in
                let desc = try await baiduClient.resolveDownload(
                    relativePath: firstEntry.relativePath,
                    rootPath: savedAccount.rootPath,
                    tokens: refreshedTokens
                )
                return (desc, refreshedTokens)
            }
            plozzDebugLog("播放", "百度直链解析完成", meta: ["file": firstEntry.name])
            let primaryMedia = buildPlayableMedia(
                entryName: firstEntry.name,
                relativePath: firstEntry.relativePath,
                stableFileID: firstEntry.stableFileID,
                descriptor: primaryDesc,
                account: savedAccount,
                tokens: resolvedTokens,
                savedFolderPath: folderPath
            )
            return CloudShareInstantPlayOutcome(
                saveOutcome: saveOutcome,
                primaryMedia: primaryMedia,
                playlist: [primaryMedia]
            )

        default:
            throw MediaTransportError.invalidInput(reason: "当前网盘暂不支持一键直播")
        }
    }

    // MARK: - Helpers

    private static func sanitizeRelativePath(_ path: String) throws -> String {
        guard !path.contains("\0") else {
            throw MediaTransportError.invalidInput(reason: "invalid folder path")
        }
        let cleaned = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let segments = cleaned.split(separator: "/").map(String.init)
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
            throw MediaTransportError.invalidInput(reason: "invalid folder path")
        }
        return segments.joined(separator: "/")
    }

    private func buildShareInput(url: URL, extractionCode: String?) -> String {
        if let code = extractionCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            // Strip any stale pwd/passcode/code query params so explicit retry codes always win.
            if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let staleKeys: Set<String> = ["pwd", "passcode", "code"]
                var items = (comps.queryItems ?? []).filter { !staleKeys.contains($0.name.lowercased()) }
                items.append(URLQueryItem(name: "pwd", value: code))
                comps.queryItems = items
                if let rewritten = comps.url {
                    return "\(rewritten.absoluteString) 提取码: \(code)"
                }
            }
            return "\(url.absoluteString) 提取码: \(code)"
        }
        return url.absoluteString
    }

    private func fetchAllQuarkShareRootItems(
        pwdID: String,
        stoken: String,
        tokens: CloudDriveTokens
    ) async throws -> [QuarkPanShareFileItem] {
        let pageSize = 100
        var all: [QuarkPanShareFileItem] = []
        var seen: Set<String> = []
        for page in 1...20 {
            let batch = try await quarkShareService.listSharedFiles(
                pwdID: pwdID,
                stoken: stoken,
                page: page,
                pageSize: pageSize,
                tokens: tokens
            )
            var added = 0
            for item in batch where seen.insert(item.fid).inserted {
                all.append(item)
                added += 1
            }
            if batch.count < pageSize || added == 0 {
                break
            }
        }
        return all
    }

    private func collectPlayableEntries(
        client: any CloudDriveBackendClient,
        folderRelativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens,
        maxDepth: Int
    ) async throws -> [RemoteFileEntry] {
        let topEntries = try await client.list(
            relativePath: folderRelativePath,
            rootPath: rootPath,
            tokens: tokens
        )
        var mediaFiles: [RemoteFileEntry] = []
        var subdirs: [RemoteFileEntry] = []
        for entry in topEntries {
            if entry.kind == .directory {
                subdirs.append(entry)
            } else if Self.isPlayableMediaFile(entry.name) {
                mediaFiles.append(entry)
            }
        }
        guard maxDepth > 0, !subdirs.isEmpty else {
            return mediaFiles
        }
        // Inspect the newest folders first (most likely the freshly transferred share folder).
        let sortedDirs = subdirs.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        for dir in sortedDirs.prefix(24) {
            if let nested = try? await collectPlayableEntries(
                client: client,
                folderRelativePath: dir.relativePath,
                rootPath: rootPath,
                tokens: tokens,
                maxDepth: maxDepth - 1
            ) {
                mediaFiles.append(contentsOf: nested)
            }
            if mediaFiles.count >= 24 { break }
        }
        return mediaFiles
    }

    private func prioritizeSavedEntries(
        _ entries: [RemoteFileEntry],
        savedFileIDs: [String],
        excludingPaths: Set<String> = [],
        excludingFileIDs: Set<String> = []
    ) -> [RemoteFileEntry] {
        let idSet = Set(savedFileIDs)
        let directHits = entries.filter { entry in
            guard let fid = entry.stableFileID else { return false }
            return idSet.contains(fid)
        }
        if !directHits.isEmpty {
            return Self.sortPlayableEntries(directHits)
        }
        let newlyAdded = entries.filter { entry in
            if excludingPaths.contains(entry.relativePath) { return false }
            if let fid = entry.stableFileID, excludingFileIDs.contains(fid) { return false }
            return true
        }
        if !newlyAdded.isEmpty {
            return Self.sortPlayableEntries(newlyAdded)
        }
        // Otherwise pick entries sorted by recency group (newest batch within 120s) then natural episode order.
        if let newestDate = entries.compactMap(\.modifiedAt).max() {
            let recentBatch = entries.filter { entry in
                guard let mtime = entry.modifiedAt else { return false }
                return abs(newestDate.timeIntervalSince(mtime)) <= 120
            }
            if !recentBatch.isEmpty {
                return Self.sortPlayableEntries(recentBatch)
            }
        }
        return Self.sortPlayableEntries(entries)
    }

    private func resolveEntryDescriptor(
        entry: RemoteFileEntry,
        client: QuarkPanClient,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        if let fid = entry.stableFileID, !fid.isEmpty {
            return try await client.resolveDownloadByFID(fid: fid, tokens: tokens)
        }
        return try await client.resolveDownload(relativePath: entry.relativePath, rootPath: rootPath, tokens: tokens)
    }

    private func buildPlayableMedia(
        entryName: String,
        relativePath: String,
        stableFileID: String?,
        descriptor: CloudDriveDownloadDescriptor,
        account: CloudDriveAccount,
        tokens: CloudDriveTokens,
        savedFolderPath: String
    ) -> CloudSharePlayableMedia {
        var headers = descriptor.headers
        if account.provider == .quarkPan,
           let extra = try? QuarkPanClient.scopedDownloadHeaders(for: descriptor.url, tokens: tokens) {
            for (k, v) in extra {
                if k.caseInsensitiveCompare("Cookie") == .orderedSame {
                    var existingCookie = ""
                    for existingKey in Array(headers.keys) where existingKey.caseInsensitiveCompare("Cookie") == .orderedSame {
                        if existingCookie.isEmpty, let value = headers[existingKey] {
                            existingCookie = value
                        }
                        headers.removeValue(forKey: existingKey)
                    }
                    headers["Cookie"] = existingCookie.isEmpty ? v : QuarkPanClient.mergeCookieHeader(v, updated: CloudDriveCookieAuthHelper.parseCookieDictionary(existingCookie))
                } else {
                    headers[k] = v
                }
            }
        } else if account.provider == .baiduPan, headers["User-Agent"] == nil {
            headers["User-Agent"] = BaiduPanClient.requiredUserAgent
        }
        let title = URL(fileURLWithPath: entryName).deletingPathExtension().lastPathComponent
        return CloudSharePlayableMedia(
            id: "\(account.id)::\(relativePath)",
            title: title.isEmpty ? entryName : title,
            fileName: entryName,
            relativePath: relativePath,
            stableFileID: stableFileID,
            streamURL: descriptor.url,
            byteSize: descriptor.byteSize,
            httpHeaders: headers,
            provider: account.provider,
            accountID: account.id,
            accountDisplayName: account.displayName,
            savedFolderPath: savedFolderPath
        )
    }

    /// Checks whether a filename has a playable video or lossless audio extension.
    public static func isPlayableMediaFile(_ fileName: String) -> Bool {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return playableVideoExtensions.contains(ext) || playableAudioExtensions.contains(ext)
    }

    /// Sorts playable media files: videos before audio, and natural episode order (`S01E01 < S01E02 < S01E10`).
    public static func sortPlayableEntries(_ entries: [RemoteFileEntry]) -> [RemoteFileEntry] {
        entries.sorted { lhs, rhs in
            let lIsVideo = playableVideoExtensions.contains(URL(fileURLWithPath: lhs.name).pathExtension.lowercased())
            let rIsVideo = playableVideoExtensions.contains(URL(fileURLWithPath: rhs.name).pathExtension.lowercased())
            if lIsVideo != rIsVideo { return lIsVideo }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
