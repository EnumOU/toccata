import Foundation

/// Bounded retry policy for transient network failures during HTTP audio stream open and mid-stream reads.
public struct StreamRecoveryPolicy: Codable, Equatable, Hashable, Sendable {
    public let maxAttempts: Int
    public let initialDelaySeconds: Double
    public let maxDelaySeconds: Double
    public let backoffMultiplier: Double
    public let rangeRequestTimeoutSeconds: Double
    public let streamOpenTimeoutSeconds: Double

    public static let `default` = StreamRecoveryPolicy(
        maxAttempts: 3,
        initialDelaySeconds: 0.35,
        maxDelaySeconds: 3.0,
        backoffMultiplier: 2.0,
        rangeRequestTimeoutSeconds: 15.0,
        streamOpenTimeoutSeconds: 15.0
    )

    public static let none = StreamRecoveryPolicy(
        maxAttempts: 0,
        initialDelaySeconds: 0,
        maxDelaySeconds: 0,
        backoffMultiplier: 1.0,
        rangeRequestTimeoutSeconds: 15.0,
        streamOpenTimeoutSeconds: 15.0
    )

    public static let fastForTests = StreamRecoveryPolicy(
        maxAttempts: 3,
        initialDelaySeconds: 0.01,
        maxDelaySeconds: 0.05,
        backoffMultiplier: 2.0,
        rangeRequestTimeoutSeconds: 5.0,
        streamOpenTimeoutSeconds: 5.0
    )

    public init(
        maxAttempts: Int = 3,
        initialDelaySeconds: Double = 0.35,
        maxDelaySeconds: Double = 3.0,
        backoffMultiplier: Double = 2.0,
        rangeRequestTimeoutSeconds: Double = 15.0,
        streamOpenTimeoutSeconds: Double = 15.0
    ) {
        self.maxAttempts = max(0, maxAttempts)
        self.initialDelaySeconds = max(0, initialDelaySeconds)
        self.maxDelaySeconds = max(self.initialDelaySeconds, maxDelaySeconds)
        self.backoffMultiplier = max(1.0, backoffMultiplier)
        self.rangeRequestTimeoutSeconds = max(0.5, rangeRequestTimeoutSeconds)
        self.streamOpenTimeoutSeconds = max(0.5, streamOpenTimeoutSeconds)
    }

    /// Bounded exponential backoff delay for a 1-based retry attempt.
    public func delaySeconds(forAttempt attempt: Int) -> Double {
        guard attempt >= 1, initialDelaySeconds > 0 else { return 0 }
        let scaled = initialDelaySeconds * pow(backoffMultiplier, Double(attempt - 1))
        return min(maxDelaySeconds, scaled)
    }

    /// Returns whether an HTTP status code represents a transient condition worth retrying.
    public static func isRetryableHTTPStatus(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
    }

    /// Classifies whether an error during stream open or mid-stream read is safe to retry.
    public static func isRetryable(error: Error) -> Bool {
        if error is CancellationError { return false }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled,
                 .userAuthenticationRequired,
                 .userCancelledAuthentication,
                 .badURL,
                 .unsupportedURL,
                 .appTransportSecurityRequiresSecureConnection,
                 .serverCertificateHasBadDate,
                 .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired:
                return false
            default:
                return true
            }
        }

        if let transportError = error as? HTTPTransportError {
            switch transportError {
            case .cancelled, .crossOriginRedirectBlocked, .nonHTTPResponse:
                return false
            case let .httpStatus(code, _):
                return isRetryableHTTPStatus(code)
            }
        }

        if let playbackError = error as? AudioPlaybackError {
            switch playbackError {
            case .cancelled, .invalidFile, .seekUnsupported, .engineStartFailed, .converterFailed:
                return false
            case let .httpStatus(code):
                return isRetryableHTTPStatus(code)
            case .streamOpenFailed, .decodeFailed:
                return false
            }
        }

        if let streamingError = error as? StreamingPlaybackError {
            return streamingError.isRetryable
        }

        if let jfError = error as? JellyfinClientError {
            switch jfError {
            case .networkFailure:
                return true
            case let .httpError(code):
                return isRetryableHTTPStatus(code)
            default:
                return false
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCancelled,
                 NSURLErrorUserAuthenticationRequired,
                 NSURLErrorUserCancelledAuthentication,
                 NSURLErrorBadURL,
                 NSURLErrorUnsupportedURL,
                 NSURLErrorAppTransportSecurityRequiresSecureConnection,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired:
                return false
            default:
                return true
            }
        }
        if nsError.domain == NSPOSIXErrorDomain || nsError.domain == "kCFErrorDomainCFNetwork" {
            return true
        }
        return false
    }
}

/// Parsed RFC 9110 `Content-Range` header (`bytes start-end/total` or `bytes start-end/*`).
public struct ParsedContentRange: Equatable, Hashable, Sendable {
    public let start: Int64
    public let end: Int64
    public let total: Int64?

    public var length: Int64 {
        end - start + 1
    }

    public init(start: Int64, end: Int64, total: Int64?) {
        self.start = start
        self.end = end
        self.total = total
    }

    public static func parse(_ rawHeader: String?) -> ParsedContentRange? {
        guard let rawHeader else { return nil }
        let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst("bytes ".count).trimmingCharacters(in: .whitespaces)
        let slashParts = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }

        let rangePart = String(slashParts[0]).trimmingCharacters(in: .whitespaces)
        let totalPart = String(slashParts[1]).trimmingCharacters(in: .whitespaces)
        guard rangePart != "*" else { return nil }

        let bounds = rangePart.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0,
              end >= start else {
            return nil
        }

        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else if let parsedTotal = Int64(totalPart), parsedTotal > end {
            total = parsedTotal
        } else {
            return nil
        }

        return ParsedContentRange(start: start, end: end, total: total)
    }
}

/// Strictly validates HTTP byte-range responses before writing bytes into audio buffers.
/// Prevents offset corruption when proxies/servers ignore `Range`, return mismatched `Content-Range`,
/// or truncate a `206 Partial Content` body.
public enum HTTPRangeResponseValidator: Sendable {
    /// Validates a buffered `data(for:)` response to a `Range: bytes=lower-upper` request
    /// and returns the exact byte slice starting at `requestedRange.lowerBound`.
    public static func validateDataResponse(
        response: HTTPURLResponse,
        data: Data,
        requestedRange: ClosedRange<Int64>,
        expectedTotalLength: Int64
    ) throws -> Data {
        let status = response.statusCode
        switch status {
        case 206:
            guard let parsed = ParsedContentRange.parse(response.value(forHTTPHeaderField: "Content-Range")) else {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            guard parsed.start == requestedRange.lowerBound else {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            if let total = parsed.total, total != expectedTotalLength {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            guard parsed.end < expectedTotalLength else {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            // Reject truncated or oversized bodies relative to Content-Range.
            guard Int64(data.count) == parsed.length else {
                throw StreamingPlaybackError.streamInterrupted(
                    attempts: 0,
                    reason: "Truncated 206 range response (\(data.count) of \(parsed.length) bytes)."
                )
            }
            let maxWanted = Int(min(parsed.length, requestedRange.upperBound - requestedRange.lowerBound + 1))
            guard maxWanted > 0 else {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            if data.count > maxWanted {
                return data.subdata(in: 0..<maxWanted)
            }
            return data

        case 200:
            // Server ignored Range header and sent from offset 0. Only accept if the full length matches
            // and the payload actually contains the requested lower bound.
            if let rawLength = response.value(forHTTPHeaderField: "Content-Length"),
               let declaredLength = Int64(rawLength.trimmingCharacters(in: .whitespaces)),
               declaredLength != expectedTotalLength {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            let lower = Int(requestedRange.lowerBound)
            let upper = min(data.count - 1, Int(requestedRange.upperBound))
            guard lower >= 0, lower <= upper, Int64(data.count) == expectedTotalLength else {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: requestedRange.lowerBound,
                    statusCode: status
                )
            }
            return data.subdata(in: lower..<(upper + 1))

        default:
            throw AudioPlaybackError.httpStatus(status)
        }
    }

    /// Validates a streaming `stream(for:)` response intended to resume sequential ingestion
    /// at `expectedStartOffset > 0`.
    ///
    /// Requires `206 Partial Content` with a `Content-Range` whose start matches `expectedStartOffset`
    /// and whose total (when specified) matches `expectedTotalLength`. Rejects `200 OK` to prevent
    /// writing offset-0 audio bytes into a mid-file position.
    public static func validateStreamResumeResponse(
        response: HTTPURLResponse,
        expectedStartOffset: Int64,
        expectedTotalLength: Int64
    ) throws -> ParsedContentRange {
        let status = response.statusCode
        guard status == 206 else {
            if (200...299).contains(status) {
                throw StreamingPlaybackError.invalidRangeResponse(
                    expectedOffset: expectedStartOffset,
                    statusCode: status
                )
            }
            throw AudioPlaybackError.httpStatus(status)
        }
        guard let parsed = ParsedContentRange.parse(response.value(forHTTPHeaderField: "Content-Range")),
              parsed.start == expectedStartOffset,
              parsed.end < expectedTotalLength else {
            throw StreamingPlaybackError.invalidRangeResponse(
                expectedOffset: expectedStartOffset,
                statusCode: status
            )
        }
        if let total = parsed.total, total != expectedTotalLength {
            throw StreamingPlaybackError.invalidRangeResponse(
                expectedOffset: expectedStartOffset,
                statusCode: status
            )
        }
        return parsed
    }
}

/// Maps low-level streaming, transport, Jellyfin, and CoreAudio errors into structured,
/// actionable, credential-free `PlaybackFailureInfo` values for engine snapshots and UI.
public enum PlaybackErrorMapper: Sendable {
    public static func map(error: Error, resumePosition: Double = 0) -> PlaybackFailureInfo {
        let clampedResume = max(0, resumePosition)

        if let streamingError = error as? StreamingPlaybackError {
            switch streamingError {
            case let .transcodingDenied(_, _, selectedQuality, canDirectPlayAtMaximum):
                return PlaybackFailureInfo(
                    kind: .transcodingDenied,
                    message: sanitize(streamingError.localizedDescription),
                    recoverySuggestion: streamingError.recoverySuggestion,
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume,
                    canSwitchToMaximumForDirectPlay: canDirectPlayAtMaximum && selectedQuality != .maximum
                )
            case .directPlayUnavailable:
                return PlaybackFailureInfo(
                    kind: .directPlayUnavailable,
                    message: sanitize(streamingError.localizedDescription),
                    recoverySuggestion: streamingError.recoverySuggestion,
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume,
                    canSwitchToMaximumForDirectPlay: false
                )
            case .streamInterrupted:
                return PlaybackFailureInfo(
                    kind: .networkInterrupted,
                    message: sanitize(streamingError.localizedDescription),
                    recoverySuggestion: streamingError.recoverySuggestion,
                    isRetryable: true,
                    httpStatusCode: nil,
                    resumePosition: clampedResume,
                    canSwitchToMaximumForDirectPlay: false
                )
            case let .invalidRangeResponse(_, statusCode):
                return PlaybackFailureInfo(
                    kind: .httpError,
                    message: sanitize(streamingError.localizedDescription),
                    recoverySuggestion: streamingError.recoverySuggestion,
                    isRetryable: false,
                    httpStatusCode: statusCode,
                    resumePosition: clampedResume,
                    canSwitchToMaximumForDirectPlay: false
                )
            }
        }

        if let playbackError = error as? AudioPlaybackError {
            switch playbackError {
            case let .httpStatus(code):
                return mapHTTPStatus(code, resumePosition: clampedResume)
            case let .streamOpenFailed(_, context):
                let isTimeout = context.lowercased().contains("timed out")
                return PlaybackFailureInfo(
                    kind: isTimeout ? .networkInterrupted : .decodeError,
                    message: isTimeout
                        ? "Timed out waiting for the audio stream to start. Tap Retry to try again."
                        : sanitize(playbackError.localizedDescription),
                    recoverySuggestion: isTimeout
                        ? "Check your network connection and retry playback."
                        : "Verify that the track format is valid or try a different streaming quality.",
                    isRetryable: isTimeout,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case .decodeFailed, .converterFailed, .invalidFile:
                return PlaybackFailureInfo(
                    kind: .decodeError,
                    message: sanitize(playbackError.localizedDescription),
                    recoverySuggestion: String(localized: "Try playing another track or verify the audio file on the server."),
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case .engineStartFailed:
                return PlaybackFailureInfo(
                    kind: .engineError,
                    message: sanitize(playbackError.localizedDescription),
                    recoverySuggestion: String(localized: "Check the active audio output route and tap Retry."),
                    isRetryable: true,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case .seekUnsupported:
                return PlaybackFailureInfo(
                    kind: .engineError,
                    message: sanitize(playbackError.localizedDescription),
                    recoverySuggestion: nil,
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case .cancelled:
                return PlaybackFailureInfo(
                    kind: .unknown,
                    message: String(localized: "Playback was cancelled."),
                    recoverySuggestion: nil,
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            }
        }

        if let transportError = error as? HTTPTransportError {
            switch transportError {
            case let .httpStatus(code, _):
                return mapHTTPStatus(code, resumePosition: clampedResume)
            case .crossOriginRedirectBlocked:
                return PlaybackFailureInfo(
                    kind: .httpError,
                    message: String(localized: "Blocked an unsafe cross-origin redirect while opening the audio stream."),
                    recoverySuggestion: String(localized: "Check your Jellyfin server address and reverse proxy redirect settings."),
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case .nonHTTPResponse:
                return PlaybackFailureInfo(
                    kind: .networkInterrupted,
                    message: String(localized: "Received an invalid response while opening the audio stream."),
                    recoverySuggestion: String(localized: "Check your server connection and retry playback."),
                    isRetryable: true,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case .cancelled:
                return PlaybackFailureInfo(
                    kind: .unknown,
                    message: String(localized: "The network request was cancelled."),
                    recoverySuggestion: nil,
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            }
        }

        if let jfError = error as? JellyfinClientError {
            switch jfError {
            case .networkFailure:
                return PlaybackFailureInfo(
                    kind: .networkInterrupted,
                    message: String(localized: "Unable to reach the Jellyfin server. Check your connection and tap Retry."),
                    recoverySuggestion: String(localized: "Check your network connection and retry playback."),
                    isRetryable: true,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            case let .httpError(code):
                return mapHTTPStatus(code, resumePosition: clampedResume)
            case .invalidCredentials, .sessionExpired:
                return mapHTTPStatus(401, resumePosition: clampedResume)
            case .endpointNotFound:
                return mapHTTPStatus(404, resumePosition: clampedResume)
            default:
                return PlaybackFailureInfo(
                    kind: .httpError,
                    message: sanitize(jfError.localizedDescription),
                    recoverySuggestion: String(localized: "Check your Jellyfin server connection and account settings."),
                    isRetryable: false,
                    httpStatusCode: nil,
                    resumePosition: clampedResume
                )
            }
        }

        if let urlError = error as? URLError {
            let retryable = StreamRecoveryPolicy.isRetryable(error: urlError)
            let message: String
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                message = String(localized: "Audio stream was interrupted because the network connection was lost. Tap Retry to resume from your current position.")
            case .timedOut:
                message = String(localized: "The audio stream timed out waiting for data from the server. Tap Retry to resume from your current position.")
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                message = String(localized: "Unable to connect to the Jellyfin server. Check your network connection and tap Retry.")
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                message = String(localized: "The server TLS certificate could not be verified.")
            default:
                message = retryable
                    ? "Audio stream was interrupted due to a network error. Tap Retry to resume from your current position."
                    : "Unable to open the audio stream due to a connection error."
            }
            return PlaybackFailureInfo(
                kind: .networkInterrupted,
                message: message,
                recoverySuggestion: retryable
                    ? "Check your network connection and retry playback."
                    : "Verify your server address and TLS configuration.",
                isRetryable: retryable,
                httpStatusCode: nil,
                resumePosition: clampedResume
            )
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain || nsError.domain == NSPOSIXErrorDomain || nsError.domain == "kCFErrorDomainCFNetwork" {
            let retryable = StreamRecoveryPolicy.isRetryable(error: error)
            return PlaybackFailureInfo(
                kind: .networkInterrupted,
                message: String(localized: "Audio stream was interrupted due to a network error. Tap Retry to resume from your current position."),
                recoverySuggestion: String(localized: "Check your network connection and retry playback."),
                isRetryable: retryable,
                httpStatusCode: nil,
                resumePosition: clampedResume
            )
        }

        return PlaybackFailureInfo(
            kind: .unknown,
            message: sanitize(error.localizedDescription),
            recoverySuggestion: String(localized: "Tap Retry to try again."),
            isRetryable: false,
            httpStatusCode: nil,
            resumePosition: clampedResume
        )
    }

    public static func mapHTTPStatus(_ code: Int, resumePosition: Double = 0) -> PlaybackFailureInfo {
        let clampedResume = max(0, resumePosition)
        let retryable = StreamRecoveryPolicy.isRetryableHTTPStatus(code)
        let message: String
        let suggestion: String?

        switch code {
        case 401:
            message = String(localized: "Your Jellyfin session expired or is no longer authorized (HTTP 401). Sign in again to resume playback.")
            suggestion = "Sign in to your Jellyfin account again in Settings."
        case 403:
            message = String(localized: "Access to this audio stream was denied by the Jellyfin server (HTTP 403). Check your account playback and transcoding permissions.")
            suggestion = "Ask your Jellyfin administrator to verify your playback and audio transcoding permissions."
        case 404:
            message = String(localized: "This track could not be found on the Jellyfin server (HTTP 404). Refresh your library and try again.")
            suggestion = "Refresh your library in Settings and try again."
        case 408, 429, 500...599:
            message = "The Jellyfin server returned a temporary error (HTTP \(code)). Tap Retry to resume from your current position."
            suggestion = "Wait a moment and tap Retry."
        default:
            message = "Audio stream request failed with HTTP \(code)."
            suggestion = retryable ? "Wait a moment and tap Retry." : "Check server availability and try again."
        }

        return PlaybackFailureInfo(
            kind: .httpError,
            message: message,
            recoverySuggestion: suggestion,
            isRetryable: retryable,
            httpStatusCode: code,
            resumePosition: clampedResume
        )
    }

    /// Removes or replaces raw server URLs, hostnames, and credential fragments before surfacing messages.
    public static func sanitize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Audio playback failed due to an unexpected error."
        }
        let lower = trimmed.lowercased()
        let sensitiveMarkers = [
            "http://",
            "https://",
            "://",
            "token=",
            "api_key=",
            "apikey=",
            "secret=",
            "mediabrowser ",
            "authorization"
        ]
        if sensitiveMarkers.contains(where: { lower.contains($0) }) {
            return "Audio stream failed due to a network or server error."
        }
        return trimmed
    }
}
