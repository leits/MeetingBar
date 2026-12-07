//
//  EventLocationFormatter.swift
//  MeetingBar
//

import Foundation

/// Formats an event location for display in the menu.
///
/// Google Calendar fills the location of an event with its booked rooms as a
/// comma-separated list, for example
/// `"Room North (8) [Video], Room South (4) [Video]"`.
/// The formatter keeps the first `maxEntries` entries and summarises the rest
/// as `+N`. A free-text address that contains commas is split the same way.
enum EventLocationFormatter {
    static func format(_ rawLocation: String?, maxEntries: Int) -> String? {
        guard let rawLocation else { return nil }

        let entries = rawLocation
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !entries.isEmpty else { return nil }

        let limit = max(1, maxEntries)
        var result = entries.prefix(limit).joined(separator: ", ")
        if entries.count > limit {
            result += " +\(entries.count - limit)"
        }
        return result
    }
}
