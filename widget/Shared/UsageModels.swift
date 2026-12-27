// Usage data models and the loader that turns config.json and ai-usage.json into widget cards.
import Foundation

// MARK: - Raw JSON schemas

struct WidgetConfigFile: Decodable {
    let quietHours: WidgetQuietHours?
    let accounts: [WidgetAccountConfig]
}

struct WidgetQuietHours: Decodable {
    let start: Int
    let end: Int

    // Returns whether a local hour is inside the quiet window (end 24 means midnight).
    func contains(hour: Int) -> Bool {
        start <= end ? (start..<end).contains(hour) : hour >= start || hour < end
    }
}

struct WidgetAccountConfig: Decodable {
    let id: String
    let provider: String
    let label: String?
    let shortLabel: String?
    let enabled: Bool?
}

struct AIUsageFile: Decodable {
    let generatedAt: String
    let accounts: [RawAccount]
}

struct RawAccount: Decodable {
    let id: String
    let provider: String
    let plan: String?
    let status: String
    let fetchedAt: String?
    let windows: [RawWindow]
    let credits: [RawCredit]
    let error: String?
}

struct RawWindow: Decodable {
    let name: String
    let remainingPercent: Double?
    let remainingAmount: Double?
    let disabled: Bool?
    let durationMins: Int?
    let resetsAt: String?
    let resetText: String?
}

struct RawCredit: Decodable {
    let used: String
    let total: String
    let unit: String
    let state: String
    let resetText: String?
}

// MARK: - View models

enum BarKind: Equatable {
    case normal      // >= 50%
    case low         // < 50%
    case stale       // point-in-time observation
    case unknown     // unfetched / disabled / missing
}

struct QuotaRowModel: Identifiable, Equatable {
    let id: String
    let label: String
    var percent: Double? = nil  // 0...100
    let percentText: String
    let resetText: String
    let barKind: BarKind
    var subNote: String? = nil
    var timeLeft: String? = nil
}

struct AccountCardModel: Identifiable, Equatable {
    let id: String
    let title: String
    let shortTitle: String
    let plan: String?
    let timestampText: String
    let rows: [QuotaRowModel]
    let errorMessage: String?
    let notice: String?

    var headline: QuotaRowModel? {
        let current = rows.lazy.filter { $0.barKind == .normal || $0.barKind == .low }
        return current.min { ($0.percent ?? 0) < ($1.percent ?? 0) }
            ?? rows.first { $0.barKind == .stale } ?? rows.first
    }
}

struct UsageSnapshot: Equatable {
    var cards: [AccountCardModel] = []
    let nextSuggestedRefresh: Date
    // Shown alone in place of every card, e.g. when config.json enables no account.
    var notice: String? = nil
    var updatedText: String = ""
}

// MARK: - Loader & Formatter

struct UsageLoader {
    private let now: Date
    private var nextRefresh: Date
    private static let freshness: TimeInterval = 30 * 60
    private let iso8601 = ISO8601DateFormatter()
    private let dateTime = dateFormatter("M/d HH:mm")
    private let time = dateFormatter("HH:mm")

    // App Sandbox redirects NSHomeDirectory() to the container; getpwuid returns the real user home.
    static let dataDirectory: URL = {
        let relativePath = Bundle.main.object(forInfoDictionaryKey: "AIUsageDataDirectoryRelativePath") as! String
        return URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_dir))
            .appendingPathComponent(relativePath, isDirectory: true)
    }()

    // Builds the widget snapshot from config.json and ai-usage.json, including the next refresh date.
    static func load(from directory: URL = dataDirectory, now: Date = Date()) -> UsageSnapshot {
        var loader = UsageLoader(now: now, nextRefresh: now.addingTimeInterval(10 * 60))
        return loader.snapshot(from: directory)
    }

    // Build account cards and status text from the saved files.
    private mutating func snapshot(from directory: URL) -> UsageSnapshot {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let config = try? decoder.decode(WidgetConfigFile.self, from: data) else {
            return UsageSnapshot(nextSuggestedRefresh: nextRefresh, notice: "config.json を読み込めません。設定を確認してください。")
        }
        nextRefresh = nextCollectionRefresh(quietHours: config.quietHours)
        let accounts = config.accounts.filter { $0.enabled != false }
        if accounts.isEmpty {
            return UsageSnapshot(nextSuggestedRefresh: nextRefresh, notice: "表示するアカウントがありません")
        }
        guard Set(accounts.map(\.id)).count == accounts.count else {
            return UsageSnapshot(nextSuggestedRefresh: nextRefresh, notice: "設定のアカウント ID が重複しています")
        }
        let usage: AIUsageFile
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("ai-usage.json"))
            usage = try decoder.decode(AIUsageFile.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return UsageSnapshot(nextSuggestedRefresh: nextRefresh, notice: "データがありません。アプリの「今すぐ更新」で取得できます。")
        } catch {
            return UsageSnapshot(nextSuggestedRefresh: nextRefresh, notice: "ai-usage.json を読み込めません。")
        }

        let cards = accounts.map { account in
            accountCard(account, reading: usage.accounts.first { $0.id == account.id && $0.provider == account.provider })
        }
        let paused = config.quietHours?.contains(hour: Calendar.current.component(.hour, from: now)) == true
        let updated = iso8601.date(from: usage.generatedAt).map { "\(dateTime.string(from: $0)) 更新" } ?? ""
        return UsageSnapshot(cards: cards, nextSuggestedRefresh: nextRefresh,
                             updatedText: paused ? "定期収集は休止中" : updated)
    }

    // MARK: Card builders

    // Builds one account's card, or an error card, from its latest reading.
    private mutating func accountCard(_ account: WidgetAccountConfig, reading: RawAccount?) -> AccountCardModel {
        let title = account.label ?? account.id
        let fetched = reading?.fetchedAt.flatMap(iso8601.date(from:))
        var rows: [QuotaRowModel] = []
        var errorMessage: String?
        var notice: String?

        if reading == nil {
            errorMessage = "未取得（データなし）"
        } else if let reading, reading.status != "ok" {
            errorMessage = errorDescription(reading.error ?? reading.status)
        } else if let reading, reading.windows.isEmpty && reading.credits.isEmpty {
            // The collector reports success with no windows or credits only when the config excludes every window.
            notice = "表示する枠はありません"
        } else if let reading {
            switch account.provider {
            case "codex":
                rows = codexRows(reading.windows, fetched: fetched)
            case "copilot":
                rows = copilotRows(reading, fetched: fetched)
            default:
                rows = reading.windows.map {
                    makeRow($0, label: windowLabel($0.name), fetched: fetched, allowDecimal: account.provider == "antigravity")
                }
            }
        }

        return AccountCardModel(
            id: account.id,
            title: title,
            shortTitle: account.shortLabel ?? title,
            plan: reading?.plan,
            timestampText: fetched.map { "\(dateTime.string(from: $0)) 取得" } ?? "未取得",
            rows: rows,
            errorMessage: errorMessage,
            notice: notice
        )
    }

    // Multiple Codex limits can share a duration, including the weekly window.
    private mutating func codexRows(_ windows: [RawWindow], fetched: Date?) -> [QuotaRowModel] {
        let groups = Dictionary(grouping: windows) {
            $0.durationMins ?? ($0.name.hasSuffix("/secondary") ? 10080 : 300)
        }
        return Set(groups.keys).union([10080]).sorted().flatMap { minutes -> [QuotaRowModel] in
            guard let group = groups[minutes] else {
                return [QuotaRowModel(id: "weekly", label: "週次枠", percentText: "未取得", resetText: "未取得", barKind: .unknown)]
            }
            return group.map { window in
                var label = codexDurationLabel(minutes)
                if group.count > 1 {
                    label = "\(window.name.split(separator: "/").dropLast().joined(separator: "/")) \(label)"
                }
                return makeRow(window, label: label, fetched: fetched)
            }
        }
    }

    // Attach the Copilot credits to the plan row.
    private mutating func copilotRows(_ reading: RawAccount, fetched: Date?) -> [QuotaRowModel] {
        // A zero total has no remaining percent, so the collector adds no window for it; show the amounts as they are.
        if reading.windows.isEmpty, let credit = reading.credits.first {
            let reset = windowReset(resetsAt: nil, resetText: credit.resetText, fetched: fetched)
            return [QuotaRowModel(
                id: "Plan",
                label: "Plan",
                percentText: "\(formatAmount(credit.used)) / \(formatAmount(credit.total))",
                resetText: reset.text,
                barKind: readingKind(.unknown, fetched: fetched, reset: reset.date),
                timeLeft: reset.date.flatMap(timeUntilReset)
            )]
        }
        return reading.windows.map {
            makeRow($0, label: $0.name, fetched: fetched, subNote: reading.credits.first.map(creditNote))
        }
    }

    // MARK: Formatting helpers

    // Mark a reading stale once its freshness window or reset time has passed.
    // A batch can include older readings from Orca. Use each account's own observation time.
    private mutating func readingKind(_ current: BarKind, fetched: Date?, reset: Date?) -> BarKind {
        let expires = min(fetched?.addingTimeInterval(Self.freshness) ?? now, reset ?? .distantFuture)
        guard expires > now else { return .stale }
        nextRefresh = min(nextRefresh, expires)
        return current
    }

    // Convert a usage window into a display row.
    private mutating func makeRow(
        _ window: RawWindow,
        label: String,
        fetched: Date?,
        allowDecimal: Bool = false,
        subNote: String? = nil
    ) -> QuotaRowModel {
        if window.disabled == true {
            return QuotaRowModel(id: window.name, label: label, percentText: "無効", resetText: "", barKind: .unknown)
        }
        let reset = windowReset(resetsAt: window.resetsAt, resetText: window.resetText, fetched: fetched)
        var row: (text: String, kind: BarKind, note: String?) = ("未取得", .unknown, subNote)
        if let percent = window.remainingPercent {
            row.text = formatPercent(percent, allowDecimal: allowDecimal)
            row.kind = readingKind(percent < 50 ? .low : .normal, fetched: fetched, reset: reset.date)
        } else if let amount = window.remainingAmount {
            row = (formatNumber(amount), readingKind(.unknown, fetched: fetched, reset: reset.date), "単位未提示")
        }
        return QuotaRowModel(
            id: window.name, label: label, percent: window.remainingPercent, percentText: row.text,
            resetText: reset.text, barKind: row.kind, subNote: row.note,
            timeLeft: reset.date.flatMap(timeUntilReset)
        )
    }

    // Translate a collection error for the dashboard.
    private func errorDescription(_ error: String) -> String {
        switch error {
        case "cli_missing": return "コマンドが見つかりません"
        case "timeout": return "取得がタイムアウトしました"
        case "io_error", "rpc_error": return "コマンドとの通信に失敗しました"
        case "claude_not_ready", "copilot_not_ready": return "コマンドの起動を確認できませんでした"
        case "orca_error": return "Orca から利用枠を取得できませんでした"
        case "orca_unavailable": return "Orca を起動してください"
        case "orca_access_denied": return "Orca へのアクセスが拒否されました"
        case "orca_account_ambiguous": return "Orca のアカウント ID を指定してください"
        case "account_not_found": return "Orca のアカウント設定を確認してください"
        case "copilot_repo_unavailable", "copilot_repo_trust_unconfirmed": return "Copilot の信頼済みフォルダを確認してください"
        case "claude_trust_confirmation_required": return "Claude Code でフォルダの確認が必要です"
        case "parse_failed", "claude_usage_unconfirmed", "copilot_usage_unconfirmed",
             "rate_limits_unavailable", "antigravity_quota_unconfirmed": return "利用枠を読み取れませんでした"
        default: return "取得失敗（\(error)）"
        }
    }

    // Shorten a Claude or Antigravity quota name for display.
    private func windowLabel(_ name: String) -> String {
        switch name {
        case "Current session": return "5時間枠"
        case "Current week (all models)": return "週次・全モデル"
        case "gemini-5h": return "Gemini 5時間"
        case "gemini-weekly": return "Gemini週次"
        default:
            guard name.hasPrefix("Current week ("), name.hasSuffix(")") else { return name }
            return "\(name.dropFirst("Current week (".count).dropLast())週次"
        }
    }

    // Label a Codex quota by its duration.
    private func codexDurationLabel(_ mins: Int) -> String {
        if mins == 10080 { return "週次枠" }
        if mins % 1440 == 0 { return "\(mins / 1440)日枠" }
        if mins % 60 == 0 { return "\(mins / 60)時間枠" }
        return "\(mins)分枠"
    }

    // Format a Copilot credit summary for a row note.
    private func creditNote(_ credit: RawCredit) -> String {
        if credit.state == "zero_total" { return "枠なし" }
        return "\(formatAmount(credit.total)) \(credit.unit) 中 \(formatAmount(credit.used)) \(credit.unit) 使用"
    }

    // Format a numeric value supplied as text.
    private func formatAmount(_ text: String) -> String {
        Double(text).map(formatNumber) ?? text
    }

    // Format a quota amount for display.
    private func formatNumber(_ value: Double) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")).precision(.fractionLength(0...2)))
    }

    // Format remaining quota with the requested precision.
    private func formatPercent(_ value: Double, allowDecimal: Bool) -> String {
        let rounded = allowDecimal ? (value * 10).rounded() / 10 : value.rounded()
        if rounded == 0 && value > 0 { return "<1%" }
        if rounded == 50 && value < 50 { return "<50%" }
        if rounded == 100 && value < 100 { return ">99%" }
        return rounded == rounded.rounded() ? "\(Int(rounded))%" : String(format: "%.1f%%", rounded)
    }

    // Calculate the remaining time before a reset.
    private func timeUntilReset(_ date: Date) -> String? {
        let minutes = Int(ceil(date.timeIntervalSince(now) / 60))
        guard minutes > 0 else { return nil }
        let hours = minutes / 60
        if hours >= 24 {
            return "\(hours / 24)日" + (hours % 24 == 0 ? "" : "\(hours % 24)時間")
        }
        if hours == 0 { return "\(minutes)分" }
        return "\(hours)時間" + (minutes % 60 == 0 ? "" : "\(minutes % 60)分")
    }

    // Resolve a window's reset time and update the refresh schedule.
    private mutating func windowReset(
        resetsAt: String?,
        resetText: String?,
        fetched: Date?
    ) -> (text: String, date: Date?) {
        let date = resetsAt.flatMap(iso8601.date(from:))
            ?? resetText.flatMap { parseResetText($0, observed: fetched ?? now) }
        if let date {
            if date <= now { return ("\(dateTime.string(from: date)) 済", date) }
            nextRefresh = min(nextRefresh, date.addingTimeInterval(60))
            return (Calendar.current.isDate(date, inSameDayAs: now)
                ? "今日 \(time.string(from: date))" : dateTime.string(from: date), date)
        }
        if let days = resetText?.wholeMatch(of: #/resets in (\d+) days?/#.ignoresCase())?.1 {
            return ("約\(days)日後", nil)
        }
        return (resetText ?? "未取得", nil)
    }

    // Reuse the two local display formats throughout a single snapshot.
    private static func dateFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    // Interpret a human-readable reset label relative to the collection date.
    private func parseResetText(_ text: String, observed: Date) -> Date? {
        let pattern = #/resets?\s+(?:on\s+)?(?:([a-z]{3})[a-z]*\s+(\d{1,2})(?:,?\s+(\d{4}))?,?\s+(?:at\s+)?)?(0?[1-9]|1[0-2])(?::([0-5]\d))?\s*([ap])m(?:\s*\((.+)\))?/#
        guard let (_, monthName, day, year, hour, minute, half, zone) = text.wholeMatch(of: pattern.ignoresCase())?.output else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone.flatMap { TimeZone(identifier: String($0)) } ?? .current
        var parts = calendar.dateComponents([.year, .month, .day], from: observed)
        parts.hour = Int(hour)! % 12 + (half.lowercased() == "p" ? 12 : 0)
        parts.minute = minute.flatMap { Int($0) } ?? 0
        if let monthName, let day {
            let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
            guard let month = months.firstIndex(of: monthName.lowercased()) else { return nil }
            parts.month = month + 1
            parts.day = Int(day)
            parts.year = year.flatMap { Int($0) } ?? parts.year
        }
        guard let date = calendar.date(from: parts) else { return nil }
        if monthName == nil {
            return date < observed.addingTimeInterval(-3600) ? calendar.date(byAdding: .day, value: 1, to: date) : date
        }
        return year == nil && date < observed.addingTimeInterval(-180 * 86400)
            ? calendar.date(byAdding: .year, value: 1, to: date) : date
    }

    // Matches collector schedule (:00, :10, :20, :30, :40, :50, skipping config.quiet_hours); refresh 1 minute later.
    private func nextCollectionRefresh(quietHours: WidgetQuietHours?) -> Date {
        let calendar = Calendar.current
        let start = calendar.dateInterval(of: .minute, for: now)!.end
        let next = (0..<24 * 60).lazy.map { start.addingTimeInterval(Double($0) * 60) }.first {
            calendar.component(.minute, from: $0) % 10 == 1
                && quietHours?.contains(hour: calendar.component(.hour, from: $0)) != true
        }
        return max(next ?? nextRefresh, now.addingTimeInterval(60))
    }
}
