import Foundation

/// One tag the owner can start: a category and, when the category has details, one of them.
public struct TagChoice: Equatable {
    public var category: String
    public var detail: String?

    public init(category: String, detail: String? = nil) {
        self.category = category
        self.detail = detail
    }

    /// What the menu bar and the status line call it: the detail when there is one, else the category.
    public var name: String { detail ?? category }
    /// Unambiguous in a list, where "Walk" alone could sit under two categories: `Health › Walk`.
    public var label: String { detail.map { "\(category) › \($0)" } ?? category }
}

/// A category and the fixed set of details under it. `details` may be empty, and then
/// the category is itself the tag.
public struct TagCategory: Equatable {
    public var category: String
    public var details: [String]

    public init(category: String, details: [String] = []) {
        self.category = category
        self.details = details
    }

    /// Every tag this category offers, in order.
    public var choices: [TagChoice] {
        details.isEmpty ? [TagChoice(category: category)] : details.map { TagChoice(category: category, detail: $0) }
    }
}

/// The owner's editable list of categories, `categories.json` beside `settings.json`.
/// Written once with a short generic list when missing and never rewritten, so the
/// owner's edits and layout are theirs. The menu reads it each time it is built, so
/// an edit shows without a relaunch.
public enum TagCatalog {
    public static let defaults: [TagCategory] = [
        TagCategory(category: "Work", details: ["Deep work", "Meetings", "Email and admin", "Planning"]),
        TagCategory(category: "Learning", details: ["Reading", "Course", "Practice"]),
        TagCategory(category: "Health", details: ["Workout", "Walk", "Cooking", "Medical"]),
        TagCategory(category: "Home", details: ["Chores", "Errands", "Repairs"]),
        TagCategory(category: "Family", details: ["Kids", "Partner", "Relatives"]),
        TagCategory(category: "Leisure", details: ["Hobbies", "Games", "Film"]),
        TagCategory(category: "Other"),
    ]

    /// Reads the file, creating it with `defaults` when missing. A file that is present is
    /// never rewritten; one that is not a list of `{"category": …, "details": […]}` yields
    /// the defaults plus a `problem` to log, and is left for the owner to fix.
    public static func load(from url: URL) -> (categories: [TagCategory], problem: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try defaultFileContents().write(to: url, options: .withoutOverwriting)
                return (defaults, nil)
            } catch {
                return (defaults, "could not create \(url.path): \(error.localizedDescription)")
            }
        }
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return (defaults, "\(url.path) is not a JSON list of categories; using defaults")
        }
        var categories: [TagCategory] = []
        for entry in list {
            guard let name = (entry["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                return (defaults, "\(url.path) has an entry without a category name; using defaults")
            }
            let details = (entry["details"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            categories.append(TagCategory(category: name, details: details))
        }
        guard !categories.isEmpty else { return (defaults, "\(url.path) lists no categories; using defaults") }
        return (categories, nil)
    }

    private static func defaultFileContents() throws -> Data {
        let list = defaults.map { ["category": $0.category, "details": $0.details] as [String: Any] }
        var data = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }
}
