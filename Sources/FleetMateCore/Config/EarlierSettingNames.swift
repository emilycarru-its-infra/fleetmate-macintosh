import Foundation

/// The names Ledgine's settings had before the product took that name, so a settings file,
/// a profile or an environment written earlier still works.
///
/// This is the only place that knows them. They are read up to and including `lastDay`; after
/// it this file, its test and its callers' `renamed` calls are removed.
enum EarlierSettingNames {
    /// The last day, in UTC, on which the earlier names are read.
    static let lastDay = DateComponents(calendar: utc, year: 2027, month: 1, day: 31)

    private static let earlier = "cellarum"
    private static let current = "ledgine"
    private static let backendKeys: Set<String> = [
        "inventory_backend", "inventoryBackend", "FLEETMATE_INVENTORY_BACKEND",
    ]
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func areRead(on day: Date = Date()) -> Bool {
        guard let last = lastDay.date, let end = utc.date(byAdding: .day, value: 1, to: last) else { return false }
        return day < end
    }

    /// The settings under the names used now. A setting already present under its name now wins.
    static func renamed<Value>(_ settings: [String: Value], on day: Date = Date()) -> [String: Value] {
        guard areRead(on: day) else { return settings }
        var result = settings
        for (key, value) in settings {
            if backendKeys.contains(key), let text = value as? String, let same = name(text) as? Value {
                result[key] = same
            }
            let now: String
            if key.hasPrefix(earlier) {
                now = current + key.dropFirst(earlier.count)
            } else if key.hasPrefix(earlier.uppercased()) {
                now = current.uppercased() + key.dropFirst(earlier.count)
            } else {
                continue
            }
            result[key] = nil
            let present = settings[now].map { ($0 as? String)?.isEmpty != true } ?? false
            if !present { result[now] = value }
        }
        return result
    }

    private static func name(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == earlier ? current : value
    }
}
