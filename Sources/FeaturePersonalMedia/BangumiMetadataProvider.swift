import Foundation
import MediaTransportCloudDrive

enum BangumiMetadataProvider {
    enum LookupError: Error {
        case transient
    }

    private actor RateLimiter {
        static let shared = RateLimiter()

        private var lastRequestDate: Date?

        func waitForTurn() async throws {
            let now = Date()
            let delay: TimeInterval
            if let lastRequestDate {
                delay = max(0, 0.35 - now.timeIntervalSince(lastRequestDate))
            } else {
                delay = 0
            }
            lastRequestDate = now.addingTimeInterval(delay)
            if delay > 0 {
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private struct SearchRequest: Encodable, Sendable {
        struct Filter: Encodable, Sendable {
            let type: [Int]
        }

        let keyword: String
        let filter: Filter
    }

    private struct SearchResponse: Decodable, Sendable {
        let data: [Subject]
    }

    private struct Subject: Decodable, Sendable {
        struct Images: Decodable, Sendable {
            let large: String?
            let common: String?
        }

        let name: String?
        let nameCN: String?
        let date: String?
        let summary: String?
        let images: Images?

        enum CodingKeys: String, CodingKey {
            case name
            case nameCN = "name_cn"
            case date
            case summary
            case images
        }
    }

    static func containsCJKOrAnimeHint(_ text: String) -> Bool {
        let animeHints = [
            "番剧", "动漫", "动画", "日漫", "新番", "追番", "anime", "manga"
        ]
        if animeHints.contains(where: {
            text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }) {
            return true
        }
        return text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
    }

    static func search(
        title: String,
        year: Int?,
        isSeries: Bool,
        session: URLSession = CloudDriveHTTPPool.shared.apiSession
    ) async throws -> HomeMediaMetadata? {
        try Task.checkCancellation()
        try await RateLimiter.shared.waitForTurn()
        try Task.checkCancellation()

        var request = URLRequest(
            url: URL(string: "https://api.bgm.tv/v0/search/subjects?limit=5")!
        )
        request.httpMethod = "POST"
        request.timeoutInterval = 4.0
        request.setValue(
            "Plozz/1.0 (https://github.com/looooown2006/Plozz)",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let filterTypes = isSeries ? [2, 6] : [6, 2]
        request.httpBody = try JSONEncoder().encode(
            SearchRequest(
                keyword: title,
                filter: SearchRequest.Filter(type: filterTypes)
            )
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw LookupError.transient
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return nil
        }
        if httpResponse.statusCode == 429 || (500...599).contains(httpResponse.statusCode) {
            throw LookupError.transient
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            return nil
        }

        guard let searchResponse = try? JSONDecoder().decode(SearchResponse.self, from: data) else {
            return nil
        }

        let normalizedTitle = normalize(title)
        guard !normalizedTitle.isEmpty else { return nil }

        for subject in searchResponse.data {
            let names = [subject.name, subject.nameCN].compactMap { $0 }
            guard names.contains(where: { isAcceptableMatch(normalize($0), normalizedTitle) }) else {
                continue
            }
            if let year, let resultYear = parsedYear(subject.date),
               abs(resultYear - year) > 1 {
                continue
            }
            guard let imageString = subject.images?.large ?? subject.images?.common,
                  let imageURL = URL(string: imageString),
                  imageURL.scheme?.lowercased() == "https",
                  imageURL.host != nil else {
                continue
            }
            let cleanedOverview = subject.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            return HomeMediaMetadata(
                posterURL: imageURL,
                backdropURL: nil,
                overview: (cleanedOverview?.isEmpty == false) ? cleanedOverview : nil,
                releaseDate: subject.date,
                isSeries: isSeries
            )
        }

        return nil
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func isAcceptableMatch(_ candidate: String, _ title: String) -> Bool {
        guard !candidate.isEmpty, !title.isEmpty else { return false }
        if candidate == title { return true }
        guard candidate.contains(title) || title.contains(candidate) else { return false }
        let shorter = min(candidate.count, title.count)
        let longer = max(candidate.count, title.count)
        return Double(shorter) / Double(longer) >= 0.65
    }

    private static func parsedYear(_ date: String?) -> Int? {
        guard let date, date.count >= 4 else { return nil }
        return Int(date.prefix(4))
    }
}
