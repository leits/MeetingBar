//
//  GoogleCalendarPolicy.swift
//  MeetingBar
//

import Foundation

/// Arbitrates a single resume between two racing callbacks.
///
/// A continuation must be resumed exactly once. When a wait is settled by
/// whichever of two independent callbacks arrives first — a library completion
/// handler and a timeout — the loser has to know to stay silent, and neither
/// side can assume which one that is. `claim()` returns `true` to the first
/// caller and `false` to every caller after it.
///
/// It lives in this file, rather than a utilities module, because only the
/// sources listed in `Package.swift` are reachable from `MeetingBarLogicTests`,
/// and a primitive whose whole job is to be correct under contention is worth
/// keeping under test.
final class SingleResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var isClaimed = false

    /// `true` for the first caller only; every later caller gets `false`.
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isClaimed { return false }
        isClaimed = true
        return true
    }
}

enum AuthError: LocalizedError {
    case cancelled
    case notSignedIn
    case refreshFailed
    /// The token endpoint could not be reached (offline, VPN still connecting,
    /// captive portal). The stored refresh token is still presumed valid, so
    /// callers must retry later rather than signing the user out.
    case temporarilyUnavailable(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Google Calendar authorization was cancelled"
        case .notSignedIn:
            return "Google Calendar authorization is required"
        case .refreshFailed:
            return "Google Calendar token refresh failed"
        case let .temporarilyUnavailable(underlying):
            return "Google Calendar is temporarily unreachable: \(underlying.localizedDescription)"
        }
    }
}

enum GoogleCalendarError: LocalizedError, Equatable {
    case unauthorized(URL)
    case forbiddenCalendar(calendarID: String?, url: URL)
    case httpStatus(Int, url: URL)
    case missingItems(URL)
    case invalidPagination(URL)

    var errorDescription: String? {
        switch self {
        case let .unauthorized(url):
            return "Google Calendar authorization failed: \(url.absoluteString)"
        case let .forbiddenCalendar(calendarID, url):
            if let calendarID {
                return "Google Calendar is not accessible: \(calendarID)"
            }
            return "Google Calendar access is forbidden: \(url.absoluteString)"
        case let .httpStatus(statusCode, url):
            return "Google Calendar request failed with HTTP \(statusCode): \(url.absoluteString)"
        case let .missingItems(url):
            return "Google Calendar response did not contain an items array: \(url.absoluteString)"
        case let .invalidPagination(url):
            return "Google Calendar returned an invalid or repeated page token: \(url.absoluteString)"
        }
    }
}

enum GoogleHTTPDecision: Equatable {
    case proceed
    case retryWithForcedTokenRefresh
    /// Surface "reconnect required" to the user without discarding the stored
    /// session. A 401 from the Calendar API only proves the *access* token was
    /// rejected; it says nothing about the refresh token, and a proxy or
    /// captive portal can produce one while the grant is perfectly valid.
    /// Only the token endpoint rejecting the refresh token (which AppAuth
    /// reports through `didEncounterAuthorizationError`) may clear the session.
    case throwAuthRequired
    case throwError(GoogleCalendarError)
}

/// A rate limit is transient, not an authorization or calendar access failure.
struct GoogleCalendarRateLimitError: LocalizedError, Equatable {
    let statusCode: Int
    let reason: String?
    let retryAfter: TimeInterval?

    var errorDescription: String? {
        let detail = reason.map { "HTTP \(statusCode), \($0)" } ?? "HTTP \(statusCode)"
        return "Google Calendar is rate limited (\(detail)). Retrying automatically."
    }

    static func retryDelay(failures: Int, retryAfter: TimeInterval?, randomUnit: Double) -> TimeInterval {
        // Start at three minutes (the former poll interval); cap the local
        // exponential delay at 30 minutes. A longer server deadline wins.
        let exponential = min(30 * 60, 180 * pow(2, Double(min(4, max(0, failures - 1)))))
        let jitter = 0.75 + 0.25 * min(1, max(0, randomUnit))
        return max(exponential * jitter, retryAfter ?? 0)
    }

    static func retryAfterInterval(_ header: String?, now: Date) -> TimeInterval? {
        guard let header else { return nil }
        if let seconds = TimeInterval(header), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { max(0, $0.timeIntervalSince(now)) }
    }
}

enum GoogleHTTPStatusPolicy {
    static func classify(
        statusCode: Int,
        url: URL,
        calendarID: String?,
        retrying: Bool,
        responseData: Data? = nil
    ) -> GoogleHTTPDecision {
        // Google's Calendar API reports quota/rate failures as either 403 or 429.
        // These are not permissions errors and must not discard a calendar's events.
        if statusCode == 429 || (statusCode == 403 && quotaReason(responseData) != nil) {
            return .throwError(.httpStatus(statusCode, url: url))
        }
        switch statusCode {
        case 200...299:
            return .proceed
        case 401:
            return retrying ? .throwAuthRequired : .retryWithForcedTokenRefresh
        case 403:
            return retrying
                ? .throwError(.forbiddenCalendar(calendarID: calendarID, url: url))
                : .retryWithForcedTokenRefresh
        default:
            return .throwError(.httpStatus(statusCode, url: url))
        }
    }

    static func quotaReason(_ data: Data?) -> String? {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any],
              let details = error["errors"] as? [[String: Any]] else { return nil }
        let quotaReasons: Set<String> = [
            "rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded"
        ]
        return details.compactMap { $0["reason"] as? String }
            .first(where: { quotaReasons.contains($0) })
    }
}

enum GoogleCalendarBatchPolicy {
    static func finish<Event>(
        events: [Event],
        successfulCalendars: Int,
        forbiddenErrors: [Error]
    ) throws -> [Event] {
        if successfulCalendars == 0, let error = forbiddenErrors.first {
            throw error
        }
        return events
    }
}
