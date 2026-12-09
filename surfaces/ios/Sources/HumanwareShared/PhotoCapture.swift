import Foundation
import ImageIO

/// What a photo capture is for, when it is more than something for the inbox.
/// The mark is sent to capture intake as the capture's `context`: intake knows
/// these names and tells the agent's turn what to do with each (a meal is
/// estimated and added to the meal log). No mark sends the photo to the
/// selected inbox as before.
public enum CaptureMark: String, CaseIterable, Sendable, Identifiable {
    case meal, journal

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .meal: "Meal"
        case .journal: "Journal"
        }
    }

    public var symbol: String {
        switch self {
        case .meal: "fork.knife"
        case .journal: "book"
        }
    }

    /// What sending with this mark does, in the owner's words.
    public var explanation: String {
        switch self {
        case .meal: "Food or drink. Your agent estimates calories, macros and nutrition and adds it to your meal log."
        case .journal: "Kept for your journal. Nothing is done with it unless the note asks."
        }
    }
}

/// When a photo was taken, read from the photo itself, so a picture chosen
/// from the library is filed at the time of the meal, not the time it was sent.
public enum PhotoTimestamp {
    /// The EXIF original (else digitized) date and time. Photos record local
    /// wall-clock time and, since iOS 13, its UTC offset; without an offset
    /// the time is read in `zone`. Nil when the photo carries no date, as a
    /// screenshot or a saved image does not, or one later than `now`.
    public static func takenAt(_ data: Data, assuming zone: TimeZone = .current, now: Date = Date()) -> Date? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] else { return nil }
        let candidates = [(kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal),
                          (kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized)]
        for (dateKey, offsetKey) in candidates {
            guard let text = exif[dateKey] as? String,
                  let date = parse(text, offset: exif[offsetKey] as? String, zone: zone) else { continue }
            return date <= now ? date : nil
        }
        return nil
    }

    /// `2026:03:04 08:05:09` with an optional `-08:00`.
    static func parse(_ text: String, offset: String?, zone: TimeZone) -> Date? {
        let numbers = text.split(whereSeparator: { $0 == ":" || $0 == " " }).map { Int($0) }
        guard numbers.count == 6, !numbers.contains(nil) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = offset.flatMap(timeZone) ?? zone
        let parts = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2],
                                   hour: numbers[3], minute: numbers[4], second: numbers[5])
        // A camera with no clock set writes zeros; that is not a date.
        guard let year = numbers[0], year >= 1990, parts.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: parts)
    }

    static func timeZone(_ offset: String) -> TimeZone? {
        let trimmed = offset.trimmingCharacters(in: .whitespaces)
        guard let sign = trimmed.first, sign == "+" || sign == "-" else { return nil }
        let fields = trimmed.dropFirst().split(separator: ":").map { Int($0) }
        guard fields.count == 2, let hours = fields[0], let minutes = fields[1], hours <= 14, minutes < 60 else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60))
    }
}

/// The text of a dictated note as the recognizer reports it. On-device
/// recognition restarts its transcript after a pause in speech, reporting only
/// what came after, and gives no sign that it did; this keeps what was said
/// before the pause. It is a judgment from the text and its timing, so the
/// note stays on screen and editable while it is dictated.
public struct DictatedText: Sendable, Equatable {
    private var kept = ""
    private var latest = ""
    private var heardAt: Date?
    /// Results inside a phrase arrive several times a second; silence this long came first if the transcript restarted.
    static let pause: TimeInterval = 0.7

    public init() {}

    /// Everything said so far.
    public var text: String { [kept, latest].filter { !$0.isEmpty }.joined(separator: " ") }

    /// Takes the recognizer's transcript, which grows and is corrected in
    /// place while a phrase is spoken, so a correction may be shorter or begin
    /// differently ("Two eggs" becoming "2 eggs"). It is a new phrase when it
    /// is suddenly less than half as long, or when it follows a pause and
    /// begins with another word.
    public mutating func hear(_ transcript: String, at now: Date = Date()) {
        let heard = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let paused = heardAt.map { now.timeIntervalSince($0) >= Self.pause } ?? false
        let restarted = !latest.isEmpty
            && (heard.count < latest.count / 2 || (paused && Self.firstWord(heard) != Self.firstWord(latest)))
        if restarted { kept = text }
        latest = heard
        heardAt = now
    }

    private static func firstWord(_ text: String) -> Substring {
        text.lowercased().prefix { $0.isLetter || $0.isNumber }
    }
}
