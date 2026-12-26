import Foundation

/// Fetches the latest GitHub release for the NanoTeams repo.
///
/// Stateless — owns no caching or throttling. The 24h cadence and skip-tag
/// filtering lives on `AppUpdateState`. `AppUpdateChecker` only knows how to
/// hit the GitHub REST endpoint and decode the JSON.
///
/// `NetworkSession` (from `LLMClient.swift`) abstracts URLSession so tests can
/// inject a mock. Errors surface as thrown values — `AppUpdateState.refresh`
/// swallows them silently so an offline user never sees an error banner.
@MainActor
final class AppUpdateChecker {

    struct Release: Equatable, Codable {
        let tag: String
        let name: String?
        let htmlURL: URL
        let body: String

        init(tag: String, name: String? = nil, htmlURL: URL, body: String) {
            self.tag = tag
            self.name = name
            self.htmlURL = htmlURL
            self.body = body
        }

        /// Human-readable release title derived from `name`, omitting names that
        /// merely repeat `tag` (or `"NanoTeams <tag>"`) and stripping redundant
        /// leading version prefixes such as `"v1.3.0 — "`.
        var displayTitle: String? {
            guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return nil }
            let prefixes = redundantTitlePrefixes()
            if prefixes.contains(where: { raw.compare($0, options: .caseInsensitive) == .orderedSame }) {
                return nil
            }
            return Self.stripLeadingVersionPrefix(from: raw, prefixes: prefixes)
        }

        private func redundantTitlePrefixes() -> [String] {
            let trimmedTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTag.isEmpty else { return [] }
            let bareTag: String
            if let first = trimmedTag.first, first == "v" || first == "V" {
                bareTag = String(trimmedTag.dropFirst())
            } else {
                bareTag = trimmedTag
            }
            var prefixes: [String] = ["NanoTeams \(trimmedTag)"]
            if !bareTag.isEmpty && bareTag != trimmedTag {
                prefixes.append("NanoTeams \(bareTag)")
            }
            prefixes.append(trimmedTag)
            if !bareTag.isEmpty && bareTag != trimmedTag {
                prefixes.append(bareTag)
            }
            return prefixes
        }

        private static let titleSeparators = [" — ", " – ", " - ", ": ", " · "]

        private static func stripLeadingVersionPrefix(from rawTitle: String, prefixes: [String]) -> String? {
            for candidate in prefixes {
                for separator in titleSeparators {
                    let token = candidate + separator
                    if let match = rawTitle.range(of: token, options: [.anchored, .caseInsensitive]) {
                        let remainder = rawTitle[match.upperBound...]
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return remainder.isEmpty ? nil : remainder
                    }
                    let bareToken = String(token.dropLast())
                    if rawTitle.compare(bareToken, options: .caseInsensitive) == .orderedSame {
                        return nil
                    }
                }
            }
            return rawTitle
        }
    }

    enum CheckerError: LocalizedError {
        case badStatus(Int)
        case invalidResponse
        case unexpectedContentType(String)
        case decodeFailed(underlying: Error)

        var errorDescription: String? {
            switch self {
            case .badStatus(let code):
                if code == 403 { return "GitHub API rate limit reached. Try again in an hour." }
                if code == 404 { return "No releases published for this repository yet." }
                return "Update check failed with HTTP \(code)."
            case .invalidResponse:
                return "Update check got a non-HTTP response."
            case .unexpectedContentType(let ct):
                return "Update check got an unexpected response type (\(ct)). "
                    + "A captive portal or proxy may be intercepting requests."
            case .decodeFailed(let underlying):
                return "Could not parse the update response from GitHub: \(underlying.localizedDescription)"
            }
        }
    }

    private let session: any NetworkSession

    init(session: any NetworkSession = URLSession.shared) {
        self.session = session
    }

    func fetchLatestRelease() async throws -> Release {
        var request = URLRequest(url: AppURLs.githubReleasesLatestAPI)
        // GitHub requires a User-Agent on every API request.
        request.setValue("NanoTeams/\(AppVersion.current)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.sessionData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CheckerError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CheckerError.badStatus(http.statusCode)
        }
        // Pre-validate content-type so a captive-portal HTML response doesn't
        // surface as a bare `DecodingError`.
        if let ct = http.value(forHTTPHeaderField: "Content-Type"),
           !ct.localizedCaseInsensitiveContains("json")
        {
            throw CheckerError.unexpectedContentType(ct)
        }
        do {
            let decoded = try JSONCoderFactory.makeWireDecoder()
                .decode(LatestReleasePayload.self, from: data)
            let trimmedName = decoded.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedName = (trimmedName?.isEmpty == false) ? trimmedName : nil
            return Release(
                tag: decoded.tag_name,
                name: normalizedName,
                htmlURL: decoded.html_url,
                body: decoded.body ?? ""
            )
        } catch {
            throw CheckerError.decodeFailed(underlying: error)
        }
    }
}

// MARK: - Wire types

// snake_case keys match the GitHub API literally. (Keep the prose on its own line —
// SwiftLint parses everything after `disable` as a space-separated rule list.)
// swiftlint:disable identifier_name
private struct LatestReleasePayload: Decodable {
    let tag_name: String
    let name: String?
    let html_url: URL
    let body: String?
}
// swiftlint:enable identifier_name
