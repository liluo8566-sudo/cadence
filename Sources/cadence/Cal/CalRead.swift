import ArgumentParser
import Foundation

struct CalRead: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read",
        abstract: "Read calendar events."
    )

    @Argument(help: "Dates to read (YYYY-MM-DD). Defaults to yesterday, today, tomorrow.")
    var dates: [String] = []

    @Flag(name: .long, help: "Output as JSON (default).")
    var json: Bool = false

    @Flag(name: .long, help: "Output in human-readable format.")
    var human: Bool = false

    static let skipCalendars: Set<String> = ["Birthdays", "Facebook Birthdays"]

    func run() throws {
        let targetDates: [Date]
        if dates.isEmpty {
            let today = Date()
            let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)!
            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: today)!
            targetDates = [yesterday, today, tomorrow]
        } else {
            targetDates = try dates.map { str in
                guard let d = DateUtil.parseDate(str) else {
                    throw ValidationError("Invalid date: \(str). Use YYYY-MM-DD.")
                }
                return d
            }
        }

        let db = try SQLiteDB(path: DBPath.calendar)

        var allEvents: [[String: Any?]] = []

        for date in targetDates {
            let start = DateUtil.toCoreData(DateUtil.startOfDay(date))
            let end = DateUtil.toCoreData(DateUtil.endOfDay(date))
            let floatStart = DateUtil.toLocalCoreData(DateUtil.startOfDay(date))
            let floatEnd = DateUtil.toLocalCoreData(DateUtil.endOfDay(date))

            let sql = """
            SELECT ci.summary as summary,
                   ci.start_date as start_date,
                   ci.end_date as end_date,
                   ci.all_day as all_day,
                   c.title as calendar_name,
                   ci.description as description,
                   loc.title as location,
                   ci.url as url,
                   ci.UUID as uuid,
                   ci.start_tz as start_tz
            FROM CalendarItem ci
            JOIN Calendar c ON ci.calendar_id = c.ROWID
            LEFT JOIN Location loc ON loc.item_owner_id = ci.ROWID
            WHERE (
                (ci.start_tz = '_float' AND ci.start_date < \(floatEnd) AND (ci.end_date IS NULL OR ci.end_date > \(floatStart)))
                OR
                (ci.start_tz IS NOT '_float' AND ci.start_date < \(end) AND (ci.end_date IS NULL OR ci.end_date > \(start)))
              )
              AND ci.hidden = 0
              AND c.title NOT IN ('Birthdays', 'Facebook Birthdays')
            ORDER BY ci.start_date ASC
            """

            let rows = try db.query(sql)
            allEvents.append(contentsOf: rows)
        }

        // Deduplicate by uuid
        var seen = Set<String>()
        let deduped = allEvents.filter { row in
            let uuid = row["uuid"] as? String ?? UUID().uuidString
            return seen.insert(uuid).inserted
        }

        // Sort by true instant (floating rows corrected, absolute rows as-is)
        let sorted = deduped.sorted { a, b in
            trueStart(a) < trueStart(b)
        }

        if human && !json {
            printHuman(sorted)
        } else {
            printJSON(sorted)
        }
    }

    // Floating rows (start_tz = '_float') store the raw local wall-clock reading as if it
    // were UTC; correct it back to a true absolute Date before using it for anything.
    func isFloating(_ row: [String: Any?]) -> Bool {
        (row["start_tz"] as? String) == "_float"
    }

    func trueDate(_ row: [String: Any?], _ key: String) -> Date? {
        guard let ts = row[key] as? Double else { return nil }
        return isFloating(row) ? DateUtil.fromLocalCoreData(ts) : DateUtil.fromCoreData(ts)
    }

    func trueStart(_ row: [String: Any?]) -> Date {
        trueDate(row, "start_date") ?? Date.distantPast
    }

    func eventToDict(_ row: [String: Any?]) -> [String: Any] {
        var out: [String: Any] = [:]
        if let s = row["summary"] as? String { out["title"] = s }
        if let d = trueDate(row, "start_date") {
            out["start"] = DateUtil.formatISO(d)
        }
        if let d = trueDate(row, "end_date") {
            out["end"] = DateUtil.formatISO(d)
        }
        if let ad = row["all_day"] as? Int64 { out["all_day"] = ad != 0 }
        if let cal = row["calendar_name"] as? String { out["calendar"] = cal }
        if let notes = row["description"] as? String { out["description"] = notes }
        if let loc = row["location"] as? String { out["location"] = loc }
        if let url = row["url"] as? String { out["url"] = url }
        if let uuid = row["uuid"] as? String { out["uuid"] = uuid }
        return out
    }

    func printJSON(_ rows: [[String: Any?]]) {
        let dicts = rows.map { eventToDict($0) }
        if let data = try? JSONSerialization.data(withJSONObject: dicts, options: [.sortedKeys]) {
            print(String(data: data, encoding: .utf8) ?? "[]")
        }
    }

    func printHuman(_ rows: [[String: Any?]]) {
        // Group by date
        var groups: [(String, [[String: Any?]])] = []
        var groupMap: [String: [[String: Any?]]] = [:]
        var groupOrder: [String] = []

        for row in rows {
            let date = trueDate(row, "start_date") ?? Date.distantPast
            let key = DateUtil.formatDate(date)
            if groupMap[key] == nil {
                groupMap[key] = []
                groupOrder.append(key)
            }
            groupMap[key]!.append(row)
        }
        groups = groupOrder.map { ($0, groupMap[$0]!) }

        for (dateStr, events) in groups {
            print("\n\(dateStr)")
            print(String(repeating: "-", count: dateStr.count))
            for event in events {
                let title = event["summary"] as? String ?? "(no title)"
                let cal = event["calendar_name"] as? String ?? ""
                let isAllDay = (event["all_day"] as? Int64) != 0
                if isAllDay {
                    print("  [all-day] \(title)  [\(cal)]")
                } else {
                    var timeStr = ""
                    if let d = trueDate(event, "start_date") {
                        timeStr = DateUtil.formatHuman(d)
                    }
                    if let d = trueDate(event, "end_date") {
                        timeStr += "-" + DateUtil.formatHuman(d)
                    }
                    print("  \(timeStr)  \(title)  [\(cal)]")
                }
                if let loc = event["location"] as? String, !loc.isEmpty {
                    print("    @ \(loc)")
                }
            }
        }
        if rows.isEmpty { print("No events found.") }
    }
}
