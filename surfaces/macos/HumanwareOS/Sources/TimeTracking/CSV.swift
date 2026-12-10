import Foundation

/// RFC 4180: fields containing a comma, a double quote or a line break are quoted
/// with embedded quotes doubled; records end in CRLF. A missing value is an empty field.
enum CSV {
    static func field(_ value: String?) -> String {
        guard let value else { return "" }
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\r" || $0 == "\n" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func record(_ values: [String?]) -> String {
        values.map(field).joined(separator: ",") + "\r\n"
    }
}
