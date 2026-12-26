// Usage data models and the loader that turns config.json and ai-usage.json into widget cards.
import Foundation

// MARK: - Raw JSON schemas

struct WidgetConfigFile: Decodable {
    let quietHours: WidgetQuietHours?
    let accounts: [WidgetAccountConfig]?

    enum CodingKeys: String, CodingKey {
        case quietHours = "quiet_hours"
        case accounts
    }
}

struct WidgetQuietHours: Decodable {
    let start: Int
    let end: Int

    // Returns whether a local hour is inside the quiet window (end 24 means midnight).
    func contains(hour: Int) -> Bool {
        guard (0...23).contains(start), (0...24).contains(end) else { return false }
        let endHour = end == 24 ? 0 : end
        if start == endHour { return false }
        return start < endHour
            ? (hour >= start && hour < endHour)
            : (hour >= start || hour < endHour)
    }
}

struct WidgetAccountConfig: Decodable {
    let id: String
    let provider: String?
    let label: String?
    let shortLabel: String?
    let enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case id, provider, label, enabled
        case shortLabel = "short_label"
    }
}

struct AIUsageFile: Decodable {
    let generatedAt: String?
    let accounts: [RawAccount]

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at"
        case accounts
    }
}

struct RawAccount: Decodable {
    let id: String
    let provider: String?
    let label: String
    let shortLabel: String?
    let plan: String?
    let status: String
    let fetchedAt: String?
    let windows: [RawWindow]?
    let credits: [RawCredit]?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id, provider, label, plan, status
        case shortLabel = "short_label"
        case fetchedAt = "fetched_at"
        case windows, credits, error
    }
}

struct RawWindow: Decodable {
    let name: String
    let remainingPercent: Double?
    let remainingAmount: Double?
    let disabled: Bool?
    let durationMins: Int?
    let resetsAt: String?
    let resetText: String?

    enum CodingKeys: String, CodingKey {
        case name, disabled
        case remainingPercent = "remaining_percent"
        case remainingAmount = "remaining_amount"
        case durationMins = "duration_mins"
        case resetsAt = "resets_at"
        case resetText = "reset_text"
    }
}

struct RawCredit: Decodable {
    let name: String
    let used: String?
    let total: String?
    let unit: String?
    let remainingPercent: Double?
    let state: String?
    let appliesTo: String?
    let hasCredits: Bool?
    let unlimited: Bool?
    let balance: String?
    let resetText: String?

    enum CodingKeys: String, CodingKey {
        case name, used, total, unit, state, unlimited, balance
        case remainingPercent = "remaining_percent"
        case appliesTo = "applies_to"
        case hasCredits = "has_credits"
        case resetText = "reset_text"
    }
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
    let percent: Double?        // 0...100
    let percentText: String
    let resetText: String
    let barKind: BarKind
    let subNote: String?
    var timeLeft: String? = nil
}

struct AccountCardModel: Identifiable, Equatable {
    let id: String
    let title: String
    let shortTitle: String
    let plan: String?
    let timestampText: String
    let rows: [QuotaRowModel]
    let footerNotes: [String]
    let errorMessage: String?
    var notice: String? = nil

    var headline: QuotaRowModel? {
        let current = rows.lazy.filter { $0.barKind == .normal || $0.barKind == .low }
        return current.min { ($0.percent ?? 0) < ($1.percent ?? 0) }
            ?? rows.first { $0.barKind == .stale } ?? rows.first
    }
}

struct UsageSnapshot: Equatable {
    let cards: [AccountCardModel]
    let nextSuggestedRefresh: Date
    // Shown alone in place of every card, e.g. when config.json enables no account.
    var notice: String? = nil
    var updatedText: String = ""
}

// MARK: - Loader & Formatter

struct UsageLoader {
    private let now: Date
    private var nextRefresh: Date
    private var quietHours: WidgetQuietHours?
    private var accounts: [WidgetAccountConfig]?
    private var usage: AIUsageFile?
    private var accountsByID: [String: RawAccount] = [:]
    private var notice: String?
    private static let freshness: TimeInterval = 30 * 60
    private let plain = ISO8601DateFormatter()
    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let dateTime = dateFormatter("M/d HH:mm")
    private let time = dateFormatter("HH:mm")
    private let localCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal
    }()

    private static let defaultRelativePath = "Library/Application Support/ai-usage-widget"

    // App Sandbox redirects NSHomeDirectory() to the container; getpwuid returns the real user home.
    static func defaultDataDirectory() -> URL {
        let relPath = (Bundle.main.object(forInfoDictionaryKey: "AIUsageDataDirectoryRelativePath") as? String)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? defaultRelativePath
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let realHome = String(cString: dir)
            return URL(fileURLWithPath: realHome)
                .appendingPathComponent(relPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(relPath, isDirectory: true)
    }

    // Use one batch and one set of formatters for the entire widget timeline.
    private init(from directory: URL, now: Date) {
        self.now = now
        nextRefresh = now.addingTimeInterval(10 * 60)
        let decoder = JSONDecoder()
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("config.json"))
            let config = try decoder.decode(WidgetConfigFile.self, from: data)
            quietHours = config.quietHours
            accounts = config.accounts?.filter { $0.enabled != false }
        } catch CocoaError.fileReadNoSuchFile {
            // Without a config, show the accounts in the saved batch.
        } catch {
            notice = "config.json を読み込めません。設定を確認してください。"
            return
        }
        if let scheduled = Self.nextCollectionRefreshDate(after: now, quietHours: quietHours) {
            nextRefresh = max(scheduled, now.addingTimeInterval(60))
        }
        if let accounts {
            if accounts.isEmpty {
                notice = "表示するアカウントがありません"
                return
            }
            guard Set(accounts.map(\.id)).count == accounts.count else {
                notice = "設定のアカウント ID が重複しています"
                return
            }
        }

        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("ai-usage.json"))
            let batch = try decoder.decode(AIUsageFile.self, from: data)
            usage = batch
            if accounts != nil {
                accountsByID = Dictionary(batch.accounts.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
        } catch CocoaError.fileReadNoSuchFile {
            notice = "データがありません。アプリの「今すぐ更新」で取得できます。"
        } catch {
            notice = "ai-usage.json を読み込めません。"
        }
    }

    // Builds the widget snapshot from config.json and ai-usage.json, including the next refresh date.
    static func load(from directory: URL = defaultDataDirectory(), now: Date = Date()) -> UsageSnapshot {
        var loader = UsageLoader(from: directory, now: now)
        return loader.snapshot()
    }

    // Render the loaded batch at a timeline date.
    private mutating func snapshot() -> UsageSnapshot {
        guard let usage else {
            return UsageSnapshot(cards: [], nextSuggestedRefresh: nextRefresh, notice: notice)
        }
        var cards: [AccountCardModel] = []
        if let accounts {
            for entry in accounts {
                if let raw = accountsByID[entry.id], entry.provider == nil || raw.provider == nil || entry.provider == raw.provider {
                    cards.append(buildAccountCard(raw, config: entry))
                } else {
                    let title = entry.label ?? entry.id
                    cards.append(AccountCardModel(
                        id: entry.id,
                        title: title,
                        shortTitle: entry.shortLabel ?? title,
                        plan: nil,
                        timestampText: "未取得",
                        rows: [],
                        footerNotes: [],
                        errorMessage: "未取得（データなし）"
                    ))
                }
            }
        } else {
            for account in usage.accounts {
                cards.append(buildAccountCard(account))
            }
        }

        let updated = usage.generatedAt.flatMap(parseISO8601)
        let paused = quietHours?.contains(hour: localCalendar.component(.hour, from: now)) == true
        let status = paused ? "定期収集は休止中" : updated.map { "\(dateTime.string(from: $0)) 更新" } ?? ""
        return UsageSnapshot(cards: cards, nextSuggestedRefresh: nextRefresh,
                             notice: cards.isEmpty ? "表示するアカウントがありません" : nil,
                             updatedText: status)
    }

    // Schedule a refresh one minute after the earliest upcoming reset.
    private mutating func recordReset(_ date: Date?) {
        if let date, date > now {
            nextRefresh = min(nextRefresh, date.addingTimeInterval(60))
        }
    }

    // MARK: Card builders

    // Infer the provider from the account ID when the source omits it.
    private func normalizedProvider(_ explicit: String?, id: String) -> String {
        if let explicit = explicit?.lowercased(), !explicit.isEmpty {
            return explicit
        }
        let lowerID = id.lowercased()
        if lowerID.hasPrefix("claude") { return "claude" }
        if lowerID.hasPrefix("codex") { return "codex" }
        if lowerID.hasPrefix("copilot") { return "copilot" }
        if lowerID.hasPrefix("antigravity") { return "antigravity" }
        return "generic"
    }

    // Builds one account's card, or an error card, by dispatching to the provider-specific builder.
    private mutating func buildAccountCard(
        _ account: RawAccount,
        config: WidgetAccountConfig? = nil
    ) -> AccountCardModel {
        let title = config?.label ?? account.label
        let fetchedDate = account.fetchedAt.flatMap(parseISO8601)
        let windows = account.windows ?? []
        let credits = account.credits ?? []
        var rows: [QuotaRowModel] = []
        var footerNotes: [String] = []
        var errorMessage: String?
        var notice: String?

        if account.status != "ok" {
            errorMessage = errorDescription(account.error ?? account.status)
        } else if windows.isEmpty && credits.isEmpty {
            // The collector reports success with no windows or credits only when the config excludes every window.
            notice = "表示する枠はありません"
        } else {
            let provider = normalizedProvider(config?.provider ?? account.provider, id: account.id)
            switch provider {
            case "codex":
                rows = codexRows(account.id, windows: windows, fetched: fetchedDate)
            case "copilot":
                (rows, footerNotes) = copilotRows(account.id, windows: windows, credits: credits, fetched: fetchedDate)
            case "antigravity":
                rows = antigravityRows(account.id, windows: windows, fetched: fetchedDate)
            default:
                for (index, win) in windows.enumerated() {
                    rows.append(makeRow(
                        win,
                        id: "\(account.id)-\(index)-\(win.name)",
                        label: provider == "claude" ? claudeWindowLabel(win.name) : win.name,
                        fetched: fetchedDate
                    ))
                }
                if provider == "claude" && rows.isEmpty {
                    rows.append(unknownRow(id: "\(account.id)-empty", label: "利用枠"))
                }
            }
        }

        return AccountCardModel(
            id: account.id,
            title: title,
            shortTitle: config?.shortLabel ?? account.shortLabel ?? title,
            plan: account.plan,
            timestampText: fetchedDate.map { "\(dateTime.string(from: $0)) 取得" } ?? "未取得",
            rows: rows,
            footerNotes: footerNotes,
            errorMessage: errorMessage,
            notice: notice
        )
    }

    // Multiple Codex limits can share a duration, including the weekly window.
    private mutating func codexRows(_ id: String, windows: [RawWindow], fetched: Date?) -> [QuotaRowModel] {
        let groups = Dictionary(grouping: windows.enumerated()) { _, window in
            window.durationMins ?? (window.name.split(separator: "/").last == "secondary" ? 10080 : 300)
        }
        var rows: [QuotaRowModel] = []
        for minutes in Set(groups.keys).union([10080]).sorted() {
            guard let group = groups[minutes] else {
                rows.append(unknownRow(id: "\(id)-weekly-missing", label: "週次枠"))
                continue
            }
            for (index, window) in group {
                var label = codexDurationLabel(minutes)
                if group.count > 1 {
                    let limit = window.name.split(separator: "/").dropLast().joined(separator: "/")
                    label = "\(limit.isEmpty ? window.name : limit) \(label)"
                }
                rows.append(makeRow(window, id: "\(id)-\(index)", label: label, fetched: fetched))
            }
        }
        return rows
    }

    // Matches Copilot credits to their windows and keeps standalone notes in the footer.
    private mutating func copilotRows(
        _ id: String,
        windows: [RawWindow],
        credits: [RawCredit],
        fetched: Date?
    ) -> ([QuotaRowModel], [String]) {
        var rows: [QuotaRowModel] = []
        var footerNotes: [String] = []

        for (index, win) in windows.enumerated() {
            let matchingCredit = credits.first { $0.appliesTo == win.name }
            rows.append(makeRow(
                win,
                id: "\(id)-\(index)-\(win.name)",
                label: win.name,
                fetched: fetched,
                subNote: matchingCredit.flatMap(formatCreditNote)
            ))
        }

        // A zero total has no remaining percent, so the collector adds no window for it; show the amounts as they are.
        for credit in credits where credit.state == "zero_total" {
            guard let owner = credit.appliesTo, let used = credit.used, let total = credit.total,
                  !windows.contains(where: { $0.name == owner }) else { continue }
            let reset = windowReset(resetsAt: nil, resetText: credit.resetText, fetched: fetched)
            rows.append(QuotaRowModel(
                id: "\(id)-credit-\(owner)",
                label: owner,
                percent: nil,
                percentText: "\(formatNumericString(used)) / \(formatNumericString(total))",
                resetText: reset.text,
                barKind: readingKind(.unknown, fetched: fetched, reset: reset.date),
                subNote: nil,
                timeLeft: reset.date.flatMap(timeUntilReset)
            ))
        }

        for credit in credits where credit.appliesTo == nil {
            if let note = formatCreditNote(credit) {
                footerNotes.append("\(credit.name): \(note)")
            }
        }

        if rows.isEmpty {
            rows.append(unknownRow(id: "\(id)-empty", label: "Plan"))
        }

        return (rows, footerNotes)
    }

    // Builds the Antigravity rows from per-model quota buckets.
    private mutating func antigravityRows(
        _ id: String,
        windows: [RawWindow],
        fetched: Date?
    ) -> [QuotaRowModel] {
        let order = ["gemini-5h", "gemini-weekly"]
        let windows = windows.sorted { lhs, rhs in
            let li = order.firstIndex(of: lhs.name) ?? Int.max
            let ri = order.firstIndex(of: rhs.name) ?? Int.max
            if li != ri { return li < ri }
            return lhs.name < rhs.name
        }

        var rows: [QuotaRowModel] = []

        for win in windows {
            let label: String
            switch win.name {
            case "gemini-5h":
                label = "Gemini 5時間"
            case "gemini-weekly":
                label = "Gemini週次"
            default:
                label = win.name
            }

            rows.append(makeRow(win, id: "\(id)-\(win.name)", label: label, fetched: fetched, allowDecimal: true))
        }

        if rows.isEmpty {
            rows.append(unknownRow(id: "\(id)-empty", label: "利用枠"))
        }

        return rows
    }

    // MARK: Formatting helpers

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
        id: String,
        label: String,
        fetched: Date?,
        allowDecimal: Bool = false,
        subNote: String? = nil
    ) -> QuotaRowModel {
        if window.disabled == true {
            return QuotaRowModel(id: id, label: label, percent: nil, percentText: "無効",
                                 resetText: "", barKind: .unknown, subNote: nil)
        }
        let reset = windowReset(resetsAt: window.resetsAt, resetText: window.resetText, fetched: fetched)
        let percent = window.remainingPercent.map { min(max($0, 0), 100) }
        let text: String
        let kind: BarKind
        if let percent {
            text = formatPercent(percent, allowDecimal: allowDecimal)
            kind = readingKind(percent < 50 ? .low : .normal, fetched: fetched, reset: reset.date)
        } else if let amount = window.remainingAmount {
            text = formatNumber(amount)
            kind = readingKind(.unknown, fetched: fetched, reset: reset.date)
        } else {
            text = "未取得"
            kind = .unknown
        }
        return QuotaRowModel(
            id: id, label: label, percent: percent, percentText: text,
            resetText: reset.text, barKind: kind,
            subNote: window.remainingAmount != nil && percent == nil ? "単位未提示" : subNote,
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

    // Represent a quota whose value is unavailable.
    private func unknownRow(id: String, label: String) -> QuotaRowModel {
        QuotaRowModel(
            id: id,
            label: label,
            percent: nil,
            percentText: "未取得",
            resetText: "未取得",
            barKind: .unknown,
            subNote: nil
        )
    }

    // Shorten a Claude quota name for display.
    private func claudeWindowLabel(_ raw: String) -> String {
        switch raw {
        case "Current session":
            return "5時間枠"
        case "Current week (all models)":
            return "週次・全モデル"
        default:
            if raw.hasPrefix("Current week (") && raw.hasSuffix(")") {
                let inner = raw.dropFirst("Current week (".count).dropLast()
                return "\(inner)週次"
            }
            return raw
        }
    }

    // Label a Codex quota by its duration.
    private func codexDurationLabel(_ mins: Int) -> String {
        if mins == 10080 { return "週次枠" }
        if mins % 1440 == 0 && mins >= 1440 { return "\(mins / 1440)日枠" }
        if mins % 60 == 0 && mins >= 60 { return "\(mins / 60)時間枠" }
        return "\(mins)分枠"
    }

    // Format the credit balance and unit for a card.
    private func formatCreditNote(_ credit: RawCredit) -> String? {
        if credit.state == "zero_total" {
            return "枠なし"
        }
        if credit.unlimited == true {
            return "無制限"
        }
        if let totalStr = credit.total, let usedStr = credit.used {
            let unit = credit.unit.map { " \($0)" } ?? ""
            let formattedTotal = formatNumericString(totalStr)
            let formattedUsed = formatNumericString(usedStr)
            return "\(formattedTotal)\(unit) 中 \(formattedUsed)\(unit) 使用"
        }
        if let balance = credit.balance {
            let unit = credit.unit ?? "単位未提示"
            return "残高 \(formatNumericString(balance))（\(unit)）"
        }
        return nil
    }

    // Format a numeric value supplied as text.
    private func formatNumericString(_ str: String) -> String {
        guard let val = Double(str) else { return str }
        return formatNumber(val)
    }

    // Format a quota amount for display.
    private func formatNumber(_ value: Double) -> String {
        value.formatted(
            .number
                .locale(Locale(identifier: "en_US"))
                .grouping(.automatic)
                .precision(.fractionLength(0...2))
        )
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
        let date = resetsAt.flatMap(parseISO8601)
            ?? resetText.flatMap { parseResetText($0, referenceDate: fetched ?? now) }
        if let date {
            recordReset(date)
            let label = date <= now ? "\(dateTime.string(from: date)) 済" : formatResetDateTime(date)
            return (label, date)
        }
        guard let resetText, !resetText.isEmpty else { return ("未取得", nil) }
        let parts = resetText.lowercased().split(separator: " ")
        if parts.count == 4, parts[0] == "resets", parts[1] == "in", let days = Int(parts[2]),
           parts[3] == "day" || parts[3] == "days" {
            return ("約\(days)日後", nil)
        }
        return (resetText, nil)
    }

    // Reuse the two local display formats throughout a single snapshot.
    private static func dateFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = format
        return formatter
    }

    // Use a shorter time label for resets on the same local day.
    private func formatResetDateTime(_ date: Date) -> String {
        if localCalendar.isDate(date, inSameDayAs: now) {
            return "今日 \(time.string(from: date))"
        }
        return dateTime.string(from: date)
    }

    // Interpret a human-readable reset label relative to the collection date.
    private func parseResetText(_ raw: String, referenceDate: Date) -> Date? {
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^resets?[\s:：]+(on\s+)?"#, with: "", options: options)
        var tz = TimeZone.current
        if let open = cleaned.lastIndex(of: "("), let close = cleaned.lastIndex(of: ")"), open < close {
            let tzName = String(cleaned[cleaned.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            if let parsedTZ = TimeZone(identifier: tzName) {
                tz = parsedTZ
            }
            cleaned = String(cleaned[..<open]).trimmingCharacters(in: .whitespaces)
        }
        cleaned = cleaned.replacingOccurrences(of: #"\s+(?=[ap]m$)"#, with: "", options: options)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let refParts = cal.dateComponents([.year, .month, .day, .hour, .minute], from: referenceDate)

        if let (hour, minute) = parse12HourTime(cleaned) {
            var comps = DateComponents()
            comps.timeZone = tz
            comps.year = refParts.year
            comps.month = refParts.month
            comps.day = refParts.day
            comps.hour = hour
            comps.minute = minute
            guard var candidate = cal.date(from: comps) else { return nil }
            if candidate < referenceDate.addingTimeInterval(-3600) {
                candidate = cal.date(byAdding: .day, value: 1, to: candidate) ?? candidate
            }
            return candidate
        }

        let normalized = cleaned
            .replacingOccurrences(of: " at ", with: " ")
            .replacingOccurrences(of: ",", with: " ")
        var tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var year: Int?
        if tokens.count == 4, let explicit = Int(tokens[2]) {
            year = explicit
            tokens.remove(at: 2)
        }
        if tokens.count == 3,
           let month = englishMonth(tokens[0]),
           let day = Int(tokens[1]),
           let (hour, minute) = parse12HourTime(tokens[2]) {
            var comps = DateComponents()
            comps.timeZone = tz
            comps.year = year ?? refParts.year
            comps.month = month
            comps.day = day
            comps.hour = hour
            comps.minute = minute
            guard var candidate = cal.date(from: comps) else { return nil }
            if year == nil, candidate < referenceDate.addingTimeInterval(-180 * 86400) {
                comps.year = (refParts.year ?? 2026) + 1
                candidate = cal.date(from: comps) ?? candidate
            }
            return candidate
        }

        return nil
    }

    // Parse a clock time with a meridiem marker.
    private func parse12HourTime(_ token: String) -> (Int, Int)? {
        let lower = token.lowercased()
        let isPM: Bool
        let core: String
        if lower.hasSuffix("am") {
            isPM = false
            core = String(lower.dropLast(2))
        } else if lower.hasSuffix("pm") {
            isPM = true
            core = String(lower.dropLast(2))
        } else {
            return nil
        }

        let parts = core.split(separator: ":")
        guard let first = parts.first, let h = Int(first), h >= 1 && h <= 12 else { return nil }
        let m: Int
        if parts.count == 2 {
            guard let parsedM = Int(parts[1]), parsedM >= 0 && parsedM < 60 else { return nil }
            m = parsedM
        } else if parts.count == 1 {
            m = 0
        } else {
            return nil
        }

        var hour24 = h % 12
        if isPM { hour24 += 12 }
        return (hour24, m)
    }

    // Resolve an English month label to a calendar month.
    private func englishMonth(_ token: String) -> Int? {
        switch token.lowercased().prefix(3) {
        case "jan": return 1
        case "feb": return 2
        case "mar": return 3
        case "apr": return 4
        case "may": return 5
        case "jun": return 6
        case "jul": return 7
        case "aug": return 8
        case "sep": return 9
        case "oct": return 10
        case "nov": return 11
        case "dec": return 12
        default: return nil
        }
    }

    // Accept both whole and fractional seconds in stored timestamps.
    private func parseISO8601(_ str: String) -> Date? {
        fractional.date(from: str) ?? plain.date(from: str)
    }

    // Matches collector schedule (:00, :10, :20, :30, :40, :50, skipping config.quiet_hours); refresh 1 minute later.
    private static func nextCollectionRefreshDate(after now: Date, quietHours: WidgetQuietHours?) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let base = cal.dateComponents([.year, .month, .day, .hour], from: now)
        let minuteSlots = [1, 11, 21, 31, 41, 51]
        for hourOffset in 0...48 {
            for m in minuteSlots {
                var c = base
                c.minute = m
                c.second = 0
                if let d = cal.date(from: c),
                   let shifted = cal.date(byAdding: .hour, value: hourOffset, to: d),
                   shifted > now {
                    let hour = cal.component(.hour, from: shifted)
                    if quietHours?.contains(hour: hour) != true {
                        return shifted
                    }
                }
            }
        }
        return nil
    }
}
