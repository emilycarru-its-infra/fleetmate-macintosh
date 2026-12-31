import Foundation

/// Maps Ledgine's records into the Snipe-IT shapes the Assets view, the
/// device lookup and the activity feed already render.
///
/// The mapping writes Snipe-IT's JSON and decodes it with the Snipe-IT models'
/// own decoders, so both backends reach the views through one code path. Only
/// facts Ledgine states are carried: a Snipe-IT field with no Ledgine
/// counterpart is left empty, never filled with a guess.
///
/// - An item's `number` becomes the asset id. Ledgine accepts the number
///   wherever it takes an item id, so every later call can use it.
/// - Hardware facts Ledgine keeps as columns (CPU, memory, hostname, …) and
///   the class's attributes become custom fields, whose `field` is the name a
///   PATCH writes: the column, or `attributes.<key>`.
public enum LedgineAssetMapping {

    // MARK: Items

    public static func asset(from item: [String: Any]) -> SnipeAsset? {
        guard let json = snipeAssetJSON(from: item),
              let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(SnipeAsset.self, from: data)
    }

    public static func assets(from items: [[String: Any]]) -> [SnipeAsset] {
        items.compactMap(asset(from:))
    }

    /// The Snipe-IT asset JSON for one Ledgine item; nil without a number.
    static func snipeAssetJSON(from item: [String: Any]) -> [String: Any]? {
        guard let number = int(item["number"]) else { return nil }
        var out: [String: Any] = ["id": number]
        out["name"] = string(item["name"]) ?? string(item["hostname"])
        out["asset_tag"] = string(item["asset_tag"])
        out["serial"] = string(item["serial"])
        out["notes"] = string(item["notes"])

        let model = item["model"] as? [String: Any]
        if let name = string(model?["name"]) { out["model"] = ["name": name] }
        if let maker = string((model?["manufacturer"] as? [String: Any])?["name"]) {
            out["manufacturer"] = ["name": maker]
        }
        if let name = string((item["class"] as? [String: Any])?["name"]) { out["category"] = ["name": name] }
        if let status = item["status"] as? [String: Any], let name = string(status["name"]) {
            var label: [String: Any] = ["name": name]
            // As in Snipe-IT: anything checked out is deployed, whatever its status.
            if let meta = holder(of: item) != nil ? "deployed" : statusMeta(forStage: string(status["stage"])) {
                label["status_meta"] = meta
            }
            out["status_label"] = label
        }
        if let name = place(item["location"]) { out["location"] = ["name": name] }
        if let name = place(item["home_location"]) { out["rtd_location"] = ["name": name] }
        if let holder = holder(of: item) { out["assigned_to"] = holder }
        if let name = string((item["supplier"] as? [String: Any])?["name"]) { out["supplier"] = ["name": name] }

        out["purchase_date"] = date(item["purchase_date"])
        out["next_audit_date"] = date(item["next_audit_on"])
        out["warranty_expires"] = date(item["warranty_end"])
        out["asset_eol_date"] = date(item["end_of_life"])
        out["decommission_date"] = date(item["decommission_on"])
        out["lease_end_date"] = date(item["lease_end"])
        out["created_at"] = datetime(item["created_at"])
        out["updated_at"] = datetime(item["updated_at"])
        if let loan = item["open_loan"] as? [String: Any] {
            out["last_checkout"] = datetime(loan["checked_out_at"])
        }

        out["purchase_cost"] = string(item["purchase_cost"])
        out["po_number"] = string(item["po_number"])
        out["invoice_number"] = string(item["invoice_number"])
        out["lease_usage"] = string(item["usage"])
        out["lease_area"] = string(item["area"])
        if let requestable = item["requestable"] as? Bool { out["requestable"] = requestable }

        var fields: [String: Any] = [:]
        for column in columnFields {
            guard let value = text(item[column.key]) else { continue }
            fields[column.label] = ["field": column.key, "value": value, "field_group": column.group]
        }
        if let attributes = item["attributes"] as? [String: Any] {
            for (key, raw) in attributes {
                guard let value = text(raw) else { continue }
                let label = SnipeFieldChange.label(for: key)
                guard fields[label] == nil else { continue }
                fields[label] = ["field": "attributes.\(key)", "value": value]
            }
        }
        if !fields.isEmpty { out["custom_fields"] = fields }
        return out.filter { !($0.value is NSNull) }
    }

    /// Who or what has the item, as Snipe-IT's `assigned_to`: the assignee, or
    /// the person, location or other asset its open loan is to; nil when it is
    /// not checked out.
    static func holder(of item: [String: Any]) -> [String: Any]? {
        let loan = item["open_loan"] as? [String: Any]
        for person in [item["assignee"], loan?["person"]] {
            guard let person = person as? [String: Any], let name = string(person["name"]) else { continue }
            var who: [String: Any] = ["name": name, "type": "user"]
            if let username = string(person["username"]) { who["username"] = username }
            if let email = string(person["email"]) { who["email"] = email }
            if let number = string(person["employee_number"]) { who["employee_number"] = number }
            return who
        }
        if let name = place(loan?["location"]) { return ["name": name, "type": "location"] }
        if let other = loan?["target_item"] as? [String: Any],
           let name = string(other["name"]) ?? string(other["asset_tag"]) {
            return ["name": name, "type": "asset"]
        }
        return nil
    }

    /// Hardware and management facts Ledgine keeps as item columns, shown as
    /// the custom fields Snipe-IT kept them in, in the same groups.
    static let columnFields: [(key: String, label: String, group: String)] = [
        ("hostname", "Hostname", "networking"),
        ("cpu", "CPU", "specs"),
        ("gpu", "GPU", "specs"),
        ("chip", "Chip", "specs"),
        ("memory_gb", "Memory (GB)", "specs"),
        ("storage_gb", "Storage (GB)", "specs"),
        ("display", "Display", "specs"),
        ("display_resolution", "Display Resolution", "specs"),
        ("colour", "Colour", "specs"),
        ("imei", "IMEI", "identity"),
        ("enrollment_status", "Enrollment Status", "management"),
        ("fleet", "Fleet", "management"),
        ("catalog", "Catalog", "management"),
        ("order_number", "Order Number", "procurement"),
    ]

    /// Ledgine item columns that hold whole numbers, for a field edit.
    static let integerColumns: Set<String> = ["memory_gb", "storage_gb"]

    /// Item columns a field edit may write as text.
    static let textColumns: Set<String> = Set(columnFields.map(\.key)).subtracting(integerColumns)
        .union(["name", "serial", "asset_tag", "notes", "po_number", "invoice_number", "usage", "area"])

    /// Whether a field edit can be written on Ledgine, so the sidebar offers
    /// the pencil only where the change can be sent.
    public static func canEdit(field: String) -> Bool {
        patchBody(field: field, value: "1") != nil
    }

    /// The PATCH body for one field edit, or nil when the field is not one a
    /// FleetMate edit can write on Ledgine. An empty value clears the field.
    public static func patchBody(field: String, value: String) -> [String: Any]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleared: Any = NSNull()
        if field.hasPrefix("attributes.") {
            let key = String(field.dropFirst("attributes.".count))
            guard !key.isEmpty else { return nil }
            return ["attributes": [key: trimmed.isEmpty ? cleared : trimmed]]
        }
        if integerColumns.contains(field) {
            if trimmed.isEmpty { return [field: cleared] }
            guard let number = Int(trimmed) else { return nil }
            return [field: number]
        }
        // Snipe-IT's names for the same columns, as the sidebar sends them.
        let column = ["lease_usage": "usage", "lease_area": "area"][field] ?? field
        guard textColumns.contains(column) else { return nil }
        if column == "asset_tag" && trimmed.isEmpty { return nil }
        return [column: trimmed.isEmpty ? cleared : trimmed]
    }

    /// The choices of a class's select fields, by the name an edit writes.
    static func fieldOptions(classFields: Any?) -> [String: [String]] {
        var options: [String: [String]] = [:]
        for field in (classFields as? [[String: Any]]) ?? [] {
            guard string(field["type"]) == "select", let key = string(field["key"]),
                  let values = field["options"] as? [String], !values.isEmpty else { continue }
            options["attributes.\(key)"] = values
        }
        return options
    }

    /// A domain's own lists for usage, catalog and area, under the column and
    /// under Snipe-IT's name for it, which the sidebar sends.
    static func fieldOptions(domainConfig: Any?) -> [String: [String]] {
        let lists = ((domainConfig as? [String: Any])?["item_values"] as? [String: Any]) ?? [:]
        var options: [String: [String]] = [:]
        for (column, names) in ["usage": ["usage", "lease_usage"], "area": ["area", "lease_area"], "catalog": ["catalog"]] {
            guard let values = lists[column] as? [String], !values.isEmpty else { continue }
            for name in names { options[name] = values }
        }
        return options
    }

    /// Snipe-IT's status meta for a Ledgine stage, which drives the status
    /// pill's colour and the lifecycle filters.
    static func statusMeta(forStage stage: String?) -> String? {
        switch stage {
        case "in_stock": return "deployable"
        case "in_use": return "deployed"
        case "ordered": return "pending"
        case "in_repair": return "undeployable"
        case "retired", "disposed", "lost": return "archived"
        default: return nil
        }
    }

    // MARK: Events

    /// One Ledgine event as a row of an asset's history.
    public static func historyEntry(from event: [String: Any]) -> SnipeHistoryEntry? {
        guard let id = int(event["id"]) else { return nil }
        var out: [String: Any] = ["id": id]
        out["action_type"] = actionName(string(event["type"]))
        if let actor = actor(event) { out["created_by"] = actor }
        if let target = target(event) { out["target"] = target }
        out["created_at"] = datetime(event["occurred_at"])
        var meta: [String: Any] = [:]
        for (key, raw) in (event["data"] as? [String: Any]) ?? [:] {
            if let pair = raw as? [Any], pair.count == 2 {
                meta[key] = ["old": scalar(pair[0]), "new": scalar(pair[1])]
            } else if let value = text(raw) {
                meta[key] = value
            }
        }
        if !meta.isEmpty { out["log_meta"] = meta }
        guard let data = try? JSONSerialization.data(withJSONObject: out) else { return nil }
        return try? JSONDecoder().decode(SnipeHistoryEntry.self, from: data)
    }

    /// One Ledgine event as a row of the inventory activity feed.
    public static func activity(from event: [String: Any]) -> SnipeActivityLog? {
        guard let id = int(event["id"]) else { return nil }
        var out: [String: Any] = ["id": id]
        out["action_type"] = actionName(string(event["type"]))
        if let actor = actor(event) { out["admin"] = actor }
        if let target = target(event) { out["target"] = target }
        out["created_at"] = datetime(event["occurred_at"])
        let ref = event["item"] as? [String: Any]
        let isItem = ref != nil || string(event["subject_type"]) == "item"
        var item: [String: Any] = ["type": isItem ? "asset" : (string(event["subject_type"]) ?? "record")]
        if let number = int(ref?["number"]) { item["id"] = number }
        if let name = string(event["subject_name"]) ?? string(ref?["name"]) ?? string(ref?["asset_tag"]) {
            item["name"] = name
        }
        out["item"] = item
        guard let data = try? JSONSerialization.data(withJSONObject: out) else { return nil }
        return try? JSONDecoder().decode(SnipeActivityLog.self, from: data)
    }

    /// `item.status_changed` reads as "status changed".
    static func actionName(_ type: String?) -> String? {
        guard let type, !type.isEmpty else { return nil }
        let verb = type.split(separator: ".").last.map(String.init) ?? type
        return verb.replacingOccurrences(of: "_", with: " ")
    }

    private static func actor(_ event: [String: Any]) -> [String: Any]? {
        if let person = event["actor"] as? [String: Any], let name = string(person["name"]) {
            return ["name": name, "type": "user"]
        }
        switch string(event["actor_kind"]) {
        case "api_key": return ["name": "API key", "type": "api_key"]
        case "system": return ["name": "Ledgine", "type": "system"]
        default: return nil
        }
    }

    private static func target(_ event: [String: Any]) -> [String: Any]? {
        guard let target = event["target"] as? [String: Any], let name = string(target["name"]) else { return nil }
        let kind = string(target["kind"]) == "person" ? "user" : (string(target["kind"]) ?? "")
        return ["name": name, "type": kind]
    }

    // MARK: Values

    private static func place(_ value: Any?) -> String? {
        guard let location = value as? [String: Any] else { return nil }
        return string(location["name"]) ?? string(location["path"])
    }

    private static func date(_ value: Any?) -> Any {
        guard let raw = string(value) else { return NSNull() }
        return ["date": raw, "formatted": raw]
    }

    private static func datetime(_ value: Any?) -> Any {
        guard let raw = string(value) else { return NSNull() }
        return ["datetime": raw, "formatted": localTime(raw)]
    }

    /// Ledgine's UTC time as this Mac's own, written the way Snipe-IT shows
    /// one. A value that is not a time is shown as it came.
    static func localTime(_ raw: String, in zone: TimeZone = .current) -> String {
        let reader = ISO8601DateFormatter()
        var time = reader.date(from: raw)
        if time == nil {
            reader.formatOptions.insert(.withFractionalSeconds)
            time = reader.date(from: raw)
        }
        guard let time else { return raw }
        let writer = DateFormatter()
        writer.locale = Locale(identifier: "en_US_POSIX")
        writer.timeZone = zone
        writer.dateFormat = "yyyy-MM-dd h:mm a"
        return writer.string(from: time)
    }

    static func string(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : s
    }

    static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    /// A scalar as display text; nil for null, empty text, objects and lists.
    static func text(_ value: Any?) -> String? {
        switch value {
        case let s as String: return string(s)
        // JSON numbers and booleans both arrive as NSNumber; only the
        // CFBoolean ones are yes/no.
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "Yes" : "No" }
            return n.stringValue
        default: return nil
        }
    }

    private static func scalar(_ value: Any) -> Any {
        if value is NSNull { return NSNull() }
        return text(value) ?? NSNull()
    }
}
