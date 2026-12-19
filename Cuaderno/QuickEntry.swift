import Foundation

/// Convierte una frase corta ("Dentista 10:30") en un evento: si lleva hora, es un evento con hora
/// de una hora de duración; si no, de todo el día.
enum QuickEntry {
    // "10:30", "10.30", "10h30", "a las 10:30"
    private static let withMinutes = try! NSRegularExpression(
        pattern: #"(?i)(?:\ba\s+las\s+)?\b([01]?\d|2[0-3])\s*[:.h]\s*([0-5]\d)\b"#
    )
    // "a las 10", "a las 10h"
    private static let hourOnly = try! NSRegularExpression(
        pattern: #"(?i)\ba\s+las\s+([01]?\d|2[0-3])(?:\s*h(?:oras)?)?\b"#
    )

    // "21h", "9 horas"
    private static let bareHour = try! NSRegularExpression(
        pattern: #"(?i)\b([01]?\d|2[0-3])\s*h(?:oras)?\b"#
    )

    static func draft(from text: String, day: Date, calendar: Calendar) -> EventDraft {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var draft = EventDraft(start: calendar.startOfDay(for: day))
        draft.title = original

        let ns = original as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard let match = withMinutes.firstMatch(in: original, range: full) ?? hourOnly.firstMatch(in: original, range: full) ?? bareHour.firstMatch(in: original, range: full),
              let hour = Int(ns.substring(with: match.range(at: 1))) else { return draft }
        let minute = match.numberOfRanges > 2 && match.range(at: 2).location != NSNotFound
            ? Int(ns.substring(with: match.range(at: 2))) ?? 0
            : 0
        guard let start = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) else { return draft }

        let rest = ns.replacingCharacters(in: match.range, with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        // Si solo era una hora, se conserva el texto original como título.
        let tidy = rest.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        draft.title = tidy.isEmpty ? original : tidy
        draft.isAllDay = false
        draft.start = start
        draft.end = start.addingTimeInterval(3600)
        return draft
    }
}
