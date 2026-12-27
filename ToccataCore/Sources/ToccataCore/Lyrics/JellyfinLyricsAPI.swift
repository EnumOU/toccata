import Foundation

/// Builds authenticated Jellyfin lyrics requests without placing tokens in query strings.
public enum JellyfinLyricsRequestBuilder: Sendable {
    public static func makeLyricsRequest(
        itemID: String,
        session: JellyfinSession,
        client: JellyfinClient
    ) throws -> URLRequest {
        let cleanedID = try LyricsItemIDValidator.validatedItemID(itemID)
        guard let encodedItemID = cleanedID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encodedItemID.isEmpty
        else {
            throw JellyfinClientError.invalidResponse("Invalid lyrics item identifier.")
        }

        let url = try session.serverAddress.endpointURL(path: "/Audio/\(encodedItemID)/Lyrics")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in client.authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }
}

/// Decodes Jellyfin's `LyricDto` payload into a normalized timed, plain, or missing result.
public enum JellyfinLyricsParser: Sendable {
    public static let ticksPerSecond: Double = 10_000_000.0

    public static func parse(
        data: Data,
        itemID: String,
        fetchedAt: Date = Date()
    ) throws -> LyricsFetchResult {
        guard !data.isEmpty else {
            return .missing
        }

        let dto: LyricResponseDTO
        do {
            dto = try JSONDecoder().decode(LyricResponseDTO.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Server did not return a valid Jellyfin lyrics response.")
        }

        let rawLines = dto.Lyrics ?? []
        guard !rawLines.isEmpty else {
            return .missing
        }

        let metadata = LyricsMetadata(
            artist: dto.Metadata?.Artist?.trimmedNonEmpty,
            album: dto.Metadata?.Album?.trimmedNonEmpty,
            title: dto.Metadata?.Title?.trimmedNonEmpty,
            author: dto.Metadata?.Author?.trimmedNonEmpty,
            by: dto.Metadata?.By?.trimmedNonEmpty,
            creator: dto.Metadata?.Creator?.trimmedNonEmpty,
            version: dto.Metadata?.Version?.trimmedNonEmpty,
            lengthSeconds: dto.Metadata?.Length.map { max(0, Double($0) / ticksPerSecond) },
            offsetTicks: dto.Metadata?.Offset,
            isSynced: dto.Metadata?.IsSynced,
            language: dto.Metadata?.Language?.trimmedNonEmpty
        )

        let hasAnyTimestamp = rawLines.contains { $0.Start != nil }
        let isTimed: Bool
        if let explicitSynced = metadata.isSynced {
            isTimed = explicitSynced && hasAnyTimestamp
        } else {
            isTimed = hasAnyTimestamp
        }

        let normalizedItemID = LyricsItemIDValidator.stripJellyfinPrefix(itemID)

        if isTimed {
            return parseTimedLines(
                rawLines,
                itemID: normalizedItemID,
                metadata: metadata,
                fetchedAt: fetchedAt
            )
        } else {
            return parsePlainLines(
                rawLines,
                itemID: normalizedItemID,
                metadata: metadata,
                fetchedAt: fetchedAt
            )
        }
    }

    private static func parseTimedLines(
        _ rawLines: [LyricLineDTO],
        itemID: String,
        metadata: LyricsMetadata,
        fetchedAt: Date
    ) -> LyricsFetchResult {
        struct IndexedTimedLine {
            let originalIndex: Int
            let startSeconds: Double
            let text: String
            let isInstrumental: Bool
        }

        var lastTime: Double = 0
        var staged: [IndexedTimedLine] = []
        staged.reserveCapacity(rawLines.count)

        for (offset, raw) in rawLines.enumerated() {
            let seconds: Double
            if let ticks = raw.Start {
                seconds = max(0, Double(ticks) / ticksPerSecond)
                lastTime = seconds
            } else {
                seconds = lastTime
            }

            let cleanedText = raw.Text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if cleanedText.isEmpty && raw.Start == nil { continue }

            staged.append(
                IndexedTimedLine(
                    originalIndex: offset,
                    startSeconds: seconds,
                    text: cleanedText,
                    isInstrumental: cleanedText.isEmpty
                )
            )
        }

        guard staged.contains(where: { !$0.isInstrumental }) else {
            return .missing
        }

        // Stable sort ascending by start timestamp.
        staged.sort { lhs, rhs in
            if lhs.startSeconds == rhs.startSeconds {
                return lhs.originalIndex < rhs.originalIndex
            }
            return lhs.startSeconds < rhs.startSeconds
        }

        let sungTimes = Set(staged.lazy.filter { !$0.isInstrumental }.map(\.startSeconds))
        // Drop breaks before the first sung line or at the same timestamp as one.
        // Collapse consecutive breaks and retain a later cue for an outro.
        var compacted: [IndexedTimedLine] = []
        compacted.reserveCapacity(staged.count)
        for item in staged {
            if item.isInstrumental {
                if compacted.isEmpty || sungTimes.contains(item.startSeconds) { continue }
                if compacted.last?.isInstrumental == true { continue }
            }
            compacted.append(item)
        }
        let lines = compacted.enumerated().map { idx, item in
            LyricsLine(
                index: idx,
                text: item.text,
                startTimeSeconds: item.startSeconds,
                isInstrumentalBreak: item.isInstrumental
            )
        }

        return .available(
            LyricsDocument(
                itemID: itemID,
                kind: .timed,
                metadata: metadata,
                lines: lines,
                fetchedAt: fetchedAt
            )
        )
    }

    private static func parsePlainLines(
        _ rawLines: [LyricLineDTO],
        itemID: String,
        metadata: LyricsMetadata,
        fetchedAt: Date
    ) -> LyricsFetchResult {
        var flattened: [String] = []
        for raw in rawLines {
            let normalized = raw.Text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let pieces = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            if pieces.isEmpty {
                flattened.append("")
            } else {
                for piece in pieces {
                    flattened.append(String(piece).trimmingCharacters(in: .whitespaces))
                }
            }
        }

        // Trim leading and trailing blank lines, and collapse runs of multiple blank lines.
        var trimmed = flattened
        while trimmed.first?.isEmpty == true {
            trimmed.removeFirst()
        }
        while trimmed.last?.isEmpty == true {
            trimmed.removeLast()
        }

        guard trimmed.contains(where: { !$0.isEmpty }) else {
            return .missing
        }

        var normalizedLines: [LyricsLine] = []
        normalizedLines.reserveCapacity(trimmed.count)
        var previousWasBlank = false
        for text in trimmed {
            if text.isEmpty {
                if previousWasBlank { continue }
                previousWasBlank = true
                normalizedLines.append(LyricsLine(index: normalizedLines.count, text: "", startTimeSeconds: nil))
            } else {
                previousWasBlank = false
                normalizedLines.append(LyricsLine(index: normalizedLines.count, text: text, startTimeSeconds: nil))
            }
        }

        return .available(
            LyricsDocument(
                itemID: itemID,
                kind: .plain,
                metadata: metadata,
                lines: normalizedLines,
                fetchedAt: fetchedAt
            )
        )
    }
}

// MARK: - JellyfinClient Lyrics Extension

extension JellyfinClient {
    /// Fetches plain, timed, or missing lyrics for a Jellyfin audio item (`GET /Audio/{itemId}/Lyrics`).
    ///
    /// Security:
    /// - Sends credentials exclusively in the `Authorization: MediaBrowser ...` header.
    /// - Blocks cross-origin redirects on credential-bearing requests.
    /// - Never leaks server URLs or tokens in thrown errors.
    public func fetchLyrics(
        session: JellyfinSession,
        itemID: String
    ) async throws -> LyricsFetchResult {
        let request = try JellyfinLyricsRequestBuilder.makeLyricsRequest(
            itemID: itemID,
            session: session,
            client: self
        )

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch HTTPTransportError.cancelled {
            throw CancellationError()
        } catch HTTPTransportError.crossOriginRedirectBlocked {
            throw JellyfinClientError.crossOriginRedirectBlocked
        } catch let error as JellyfinClientError {
            throw error
        } catch {
            throw JellyfinClientError.networkFailure
        }

        // Defense in depth for custom/mock transports returning unfollowed cross-origin 3xx redirects.
        if (300...399).contains(response.statusCode),
           HTTPRedirectPolicy.isCredentialBearing(request),
           let requestURL = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location, relativeTo: requestURL)?.absoluteURL,
           !HTTPRedirectPolicy.isSameOrigin(requestURL, targetURL) {
            throw JellyfinClientError.crossOriginRedirectBlocked
        }

        switch response.statusCode {
        case 204, 404:
            return .missing
        case 200...299:
            return try JellyfinLyricsParser.parse(data: data, itemID: itemID)
        case 401, 403:
            throw JellyfinClientError.invalidCredentials
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }
    }
}

// MARK: - Wire DTOs

private struct LyricResponseDTO: Decodable {
    let Metadata: LyricMetadataDTO?
    let Lyrics: [LyricLineDTO]?
}

private struct LyricMetadataDTO: Decodable {
    let Artist: String?
    let Album: String?
    let Title: String?
    let Author: String?
    let Length: Int64?
    let By: String?
    let Offset: Int64?
    let Creator: String?
    let Version: String?
    let IsSynced: Bool?
    let Language: String?
}

private struct LyricLineDTO: Decodable {
    let Text: String
    let Start: Int64?
}

private extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
