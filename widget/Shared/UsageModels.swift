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
}

struct UsageSnapshot: Equatable {
    let loadedAt: Date
    let generatedAt: Date?
    let cards: [AccountCardModel]
    let nextSuggestedRefresh: Date
    // Shown alone in place of every card, e.g. when config.json enables no account.
    var notice: String? = nil
}

// MARK: - Loader & Formatter

enum UsageLoader {
    private static let defaultRelativePath = "Library/Application Support/ai-usage-widget"
    static var displayTimeZone: TimeZone { .current }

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

    // Builds the widget snapshot from config.json and ai-usage.json, including the next refresh date.
    static func load(from directory: URL = defaultDataDirectory(), now: Date = Date()) -> UsageSnapshot {
        let configURL = directory.appendingPathComponent("config.json")
        let usageURL = directory.appendingPathComponent("ai-usage.json")

        let config = loadConfig(from: configURL)
        let configAccounts = config?.accounts?.filter { $0.enabled != false }
        var cards: [AccountCardModel] = []
        var generatedAt: Date? = nil
        var refreshCandidates: [Date] = []

        if let nextScheduled = nextCollectionRefreshDate(after: now, quietHours: config?.quietHours) {
            refreshCandidates.append(nextScheduled)
        } else {
            refreshCandidates.append(now.addingTimeInterval(10 * 60))
        }

        var parsedUsage: AIUsageFile? = nil
        var usageErrorCard: AccountCardModel? = nil
        if let data = try? Data(contentsOf: usageURL) {
            do {
                let parsed = try JSONDecoder().decode(AIUsageFile.self, from: data)
                parsedUsage = parsed
                generatedAt = parsed.generatedAt.flatMap(parseISO8601)
            } catch {
                usageErrorCard = AccountCardModel(
                    id: "ai-usage-error",
                    title: "AI利用枠",
                    shortTitle: "AI利用枠",
                    plan: nil,
                    timestampText: "未取得",
                    rows: [],
                    footerNotes: [],
                    errorMessage: "ai-usage.json の読み込みに失敗しました"
                )
            }
        } else {
            usageErrorCard = AccountCardModel(
                id: "ai-usage-missing",
                title: "AI利用枠",
                shortTitle: "AI利用枠",
                plan: nil,
                timestampText: "未取得",
                rows: [],
                footerNotes: [],
                errorMessage: "ai-usage.json が見つかりません"
            )
        }

        var notice: String? = nil
        if configAccounts?.isEmpty == true {
            notice = "表示するアカウントがありません"
        } else if let configured = configAccounts {
            let accountsByID = Dictionary(
                (parsedUsage?.accounts ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var addedErrorCard = false

            for entry in configured {
                let provider = normalizedProvider(entry.provider, id: entry.id)
                let title = entry.label ?? entry.id
                let shortTitle = entry.shortLabel ?? title

                if let raw = accountsByID[entry.id] {
                    let (card, resetDates) = buildAccountCard(
                        raw,
                        providerOverride: provider,
                        titleOverride: entry.label,
                        shortTitleOverride: entry.shortLabel,
                        now: now
                    )
                    cards.append(card)
                    for d in resetDates where d > now {
                        refreshCandidates.append(d.addingTimeInterval(60))
                    }
                } else if let errCard = usageErrorCard {
                    if !addedErrorCard {
                        cards.append(errCard)
                        addedErrorCard = true
                    }
                } else {
                    cards.append(AccountCardModel(
                        id: entry.id,
                        title: title,
                        shortTitle: shortTitle,
                        plan: nil,
                        timestampText: "未取得",
                        rows: [],
                        footerNotes: [],
                        errorMessage: "未取得（データなし）"
                    ))
                }
            }
        } else if let parsed = parsedUsage {
            for account in parsed.accounts {
                let (card, resetDates) = buildAccountCard(account, now: now)
                cards.append(card)
                for d in resetDates where d > now {
                    refreshCandidates.append(d.addingTimeInterval(60))
                }
            }
        } else if let errCard = usageErrorCard {
            cards.append(errCard)
        }

        let nextRefresh = refreshCandidates.min() ?? now.addingTimeInterval(15 * 60)
        return UsageSnapshot(
            loadedAt: now,
            generatedAt: generatedAt,
            cards: cards,
            nextSuggestedRefresh: max(nextRefresh, now.addingTimeInterval(60)),
            notice: notice
        )
    }

    // Reads config.json; returns nil when it is missing or invalid.
    private static func loadConfig(from url: URL) -> WidgetConfigFile? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(WidgetConfigFile.self, from: data)
    }

    // MARK: Card builders

    private static func normalizedProvider(_ explicit: String?, id: String) -> String {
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
    private static func buildAccountCard(
        _ account: RawAccount,
        providerOverride: String? = nil,
        titleOverride: String? = nil,
        shortTitleOverride: String? = nil,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        let title = titleOverride ?? account.label
        let shortTitle = shortTitleOverride ?? account.shortLabel ?? title
        let fetchedDate = account.fetchedAt.flatMap(parseISO8601)
        let timestampText = fetchedDate.map { "\(formatHeaderDate($0)) 取得" } ?? "未取得"

        if account.status != "ok" {
            let reason = account.error ?? account.status
            return (
                AccountCardModel(
                    id: account.id,
                    title: title,
                    shortTitle: shortTitle,
                    plan: account.plan,
                    timestampText: timestampText,
                    rows: [],
                    footerNotes: [],
                    errorMessage: "未取得（理由：\(reason)）"
                ),
                []
            )
        }

        // The collector reports success with no windows or credits only when the config excludes every window.
        if (account.windows ?? []).isEmpty && (account.credits ?? []).isEmpty {
            return (
                AccountCardModel(
                    id: account.id,
                    title: title,
                    shortTitle: shortTitle,
                    plan: account.plan,
                    timestampText: timestampText,
                    rows: [],
                    footerNotes: [],
                    errorMessage: nil,
                    notice: "表示する枠はありません"
                ),
                []
            )
        }

        switch normalizedProvider(providerOverride ?? account.provider, id: account.id) {
        case "claude":
            return buildClaudeCard(
                account,
                title: title,
                shortTitle: shortTitle,
                fetchedDate: fetchedDate,
                timestampText: timestampText,
                now: now
            )
        case "codex":
            return buildCodexCard(
                account,
                title: title,
                shortTitle: shortTitle,
                timestampText: timestampText,
                now: now
            )
        case "copilot":
            return buildCopilotCard(
                account,
                title: title,
                shortTitle: shortTitle,
                timestampText: timestampText,
                now: now
            )
        case "antigravity":
            return buildAntigravityCard(
                account,
                title: title,
                shortTitle: shortTitle,
                timestampText: timestampText,
                now: now
            )
        default:
            return buildGenericCard(
                account,
                title: title,
                shortTitle: shortTitle,
                fetchedDate: fetchedDate,
                timestampText: timestampText,
                now: now
            )
        }
    }

    private static func buildClaudeCard(
        _ account: RawAccount,
        title: String,
        shortTitle: String,
        fetchedDate: Date?,
        timestampText: String,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        var rows: [QuotaRowModel] = []
        var resetDates: [Date] = []

        for (index, win) in (account.windows ?? []).enumerated() {
            let label = claudeWindowLabel(win.name)
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: win.resetsAt,
                resetText: win.resetText,
                referenceDate: fetchedDate ?? now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }
            rows.append(makeRow(
                id: "\(account.id)-\(index)-\(win.name)",
                label: label,
                percent: win.remainingPercent,
                resetText: resetStr,
                isStale: false,
                subNote: nil
            ))
        }

        if rows.isEmpty {
            rows.append(unknownRow(id: "\(account.id)-empty", label: "利用枠"))
        }

        return (
            AccountCardModel(
                id: account.id,
                title: title,
                shortTitle: shortTitle,
                plan: account.plan,
                timestampText: timestampText,
                rows: rows,
                footerNotes: [],
                errorMessage: nil
            ),
            resetDates
        )
    }

    // Builds the Codex card: short windows first, then the weekly window and longer windows.
    private static func buildCodexCard(
        _ account: RawAccount,
        title: String,
        shortTitle: String,
        timestampText: String,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        let windows = account.windows ?? []
        var rows: [QuotaRowModel] = []
        var resetDates: [Date] = []

        let shortWindows = windows.filter { win in
            if let mins = win.durationMins {
                return mins > 0 && mins < 10080
            }
            return win.name == "primary" || win.name.hasSuffix("/primary")
        }
        let longWindows = windows.filter { ($0.durationMins ?? 0) > 10080 }
        let weeklyWindow = windows.first { $0.durationMins == 10080 }
            ?? windows.first { $0.durationMins == nil && ($0.name == "secondary" || $0.name.hasSuffix("/secondary")) }

        for (index, win) in shortWindows.enumerated() {
            let label = codexDurationLabel(win.durationMins) ?? "5時間枠"
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: win.resetsAt,
                resetText: win.resetText,
                referenceDate: now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }
            rows.append(makeRow(
                id: "\(account.id)-short-\(index)",
                label: label,
                percent: win.remainingPercent,
                resetText: resetStr,
                isStale: false,
                subNote: nil
            ))
        }

        if let weekly = weeklyWindow {
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: weekly.resetsAt,
                resetText: weekly.resetText,
                referenceDate: now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }
            rows.append(makeRow(
                id: "\(account.id)-weekly",
                label: "週次枠",
                percent: weekly.remainingPercent,
                resetText: resetStr,
                isStale: false,
                subNote: nil
            ))
        } else {
            rows.append(unknownRow(id: "\(account.id)-weekly-missing", label: "週次枠"))
        }

        for (index, win) in longWindows.enumerated() {
            let label = codexDurationLabel(win.durationMins) ?? win.name
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: win.resetsAt,
                resetText: win.resetText,
                referenceDate: now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }
            rows.append(makeRow(
                id: "\(account.id)-long-\(index)",
                label: label,
                percent: win.remainingPercent,
                resetText: resetStr,
                isStale: false,
                subNote: nil
            ))
        }

        return (
            AccountCardModel(
                id: account.id,
                title: title,
                shortTitle: shortTitle,
                plan: account.plan,
                timestampText: timestampText,
                rows: rows,
                footerNotes: [],
                errorMessage: nil
            ),
            resetDates
        )
    }

    private static func buildCopilotCard(
        _ account: RawAccount,
        title: String,
        shortTitle: String,
        timestampText: String,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        let windows = account.windows ?? []
        let credits = account.credits ?? []
        var rows: [QuotaRowModel] = []
        var resetDates: [Date] = []
        var footerNotes: [String] = []

        for (index, win) in windows.enumerated() {
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: win.resetsAt,
                resetText: win.resetText,
                referenceDate: now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }

            let matchingCredit = credits.first { $0.appliesTo == win.name }
            let subNote = matchingCredit.flatMap(formatCreditNote)

            rows.append(makeRow(
                id: "\(account.id)-\(index)-\(win.name)",
                label: win.name,
                percent: win.remainingPercent,
                resetText: resetStr,
                isStale: false,
                subNote: subNote
            ))
        }

        // A zero total has no remaining percent, so the collector adds no window for it; show the amounts as they are.
        for credit in credits where credit.state == "zero_total" {
            guard let owner = credit.appliesTo, let used = credit.used, let total = credit.total,
                  !windows.contains(where: { $0.name == owner }) else { continue }
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: nil,
                resetText: credit.resetText,
                referenceDate: now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }
            rows.append(QuotaRowModel(
                id: "\(account.id)-credit-\(owner)",
                label: owner,
                percent: nil,
                percentText: "\(formatNumericString(used)) / \(formatNumericString(total))",
                resetText: resetStr,
                barKind: .unknown,
                subNote: nil
            ))
        }

        for credit in credits where credit.appliesTo == nil {
            if let note = formatCreditNote(credit) {
                footerNotes.append("\(credit.name): \(note)")
            }
        }

        if rows.isEmpty {
            rows.append(unknownRow(id: "\(account.id)-empty", label: "Plan"))
        }

        return (
            AccountCardModel(
                id: account.id,
                title: title,
                shortTitle: shortTitle,
                plan: account.plan,
                timestampText: timestampText,
                rows: rows,
                footerNotes: footerNotes,
                errorMessage: nil
            ),
            resetDates
        )
    }

    private static func buildGenericCard(
        _ account: RawAccount,
        title: String,
        shortTitle: String,
        fetchedDate: Date?,
        timestampText: String,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        var rows: [QuotaRowModel] = []
        var resetDates: [Date] = []
        for (index, win) in (account.windows ?? []).enumerated() {
            let (resetStr, parsedDate) = formatWindowReset(
                resetsAt: win.resetsAt,
                resetText: win.resetText,
                referenceDate: fetchedDate ?? now,
                now: now
            )
            if let d = parsedDate { resetDates.append(d) }
            rows.append(makeRow(
                id: "\(account.id)-\(index)-\(win.name)",
                label: win.name,
                percent: win.remainingPercent,
                resetText: resetStr,
                isStale: false,
                subNote: nil
            ))
        }
        return (
            AccountCardModel(
                id: account.id,
                title: title,
                shortTitle: shortTitle,
                plan: account.plan,
                timestampText: timestampText,
                rows: rows,
                footerNotes: [],
                errorMessage: nil
            ),
            resetDates
        )
    }

    // Builds the Antigravity card from its per-model quota buckets.
    private static func buildAntigravityCard(
        _ account: RawAccount,
        title: String,
        shortTitle: String,
        timestampText: String,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        let windows = (account.windows ?? []).sorted { lhs, rhs in
            let order = ["gemini-5h", "gemini-weekly"]
            let li = order.firstIndex(of: lhs.name) ?? Int.max
            let ri = order.firstIndex(of: rhs.name) ?? Int.max
            if li != ri { return li < ri }
            return lhs.name < rhs.name
        }

        var rows: [QuotaRowModel] = []
        var resetDates: [Date] = []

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

            if win.disabled == true {
                rows.append(QuotaRowModel(
                    id: "\(account.id)-\(win.name)",
                    label: label,
                    percent: nil,
                    percentText: "無効",
                    resetText: "",
                    barKind: .unknown,
                    subNote: nil
                ))
                continue
            }

            let resetDate = win.resetsAt.flatMap(parseISO8601)
            if let rd = resetDate { resetDates.append(rd) }
            let resetPassed = resetDate.map { now > $0 } ?? false
            let resetText: String
            if let rd = resetDate {
                resetText = resetPassed
                    ? "\(formatResetDateTime(rd, now: now, preferToday: false)) にリセット済み"
                    : "リセット \(formatResetDateTime(rd, now: now, preferToday: true))"
            } else {
                resetText = "リセット 未取得"
            }

            if let pct = win.remainingPercent {
                let clamped = min(max(pct, 0.0), 100.0)
                let barKind: BarKind = resetPassed ? .stale : (clamped < 50.0 ? .low : .normal)
                rows.append(QuotaRowModel(
                    id: "\(account.id)-\(win.name)",
                    label: label,
                    percent: clamped,
                    percentText: formatPercent(clamped, allowDecimal: true),
                    resetText: resetText,
                    barKind: barKind,
                    subNote: resetPassed ? "取得後にリセット時刻を過ぎたため、現在値は不明です。" : nil
                ))
            } else if let amount = win.remainingAmount {
                rows.append(QuotaRowModel(
                    id: "\(account.id)-\(win.name)",
                    label: label,
                    percent: nil,
                    percentText: "\(formatNumber(amount))（単位未提示）",
                    resetText: resetText,
                    barKind: .unknown,
                    subNote: nil
                ))
            } else {
                rows.append(unknownRow(id: "\(account.id)-\(win.name)", label: label))
            }
        }

        if rows.isEmpty {
            rows.append(unknownRow(id: "\(account.id)-empty", label: "利用枠"))
        }

        return (
            AccountCardModel(
                id: account.id,
                title: title,
                shortTitle: shortTitle,
                plan: account.plan,
                timestampText: timestampText,
                rows: rows,
                footerNotes: [],
                errorMessage: nil
            ),
            resetDates
        )
    }

    // MARK: Formatting helpers

    private static func makeRow(
        id: String,
        label: String,
        percent: Double?,
        resetText: String,
        isStale: Bool,
        subNote: String?
    ) -> QuotaRowModel {
        guard let rawPct = percent else {
            return QuotaRowModel(
                id: id,
                label: label,
                percent: nil,
                percentText: "未取得",
                resetText: resetText,
                barKind: .unknown,
                subNote: subNote
            )
        }
        let clamped = min(max(rawPct, 0.0), 100.0)
        let kind: BarKind = isStale ? .stale : (clamped < 50.0 ? .low : .normal)
        return QuotaRowModel(
            id: id,
            label: label,
            percent: clamped,
            percentText: formatPercent(clamped, allowDecimal: false),
            resetText: resetText,
            barKind: kind,
            subNote: subNote
        )
    }

    private static func unknownRow(id: String, label: String) -> QuotaRowModel {
        QuotaRowModel(
            id: id,
            label: label,
            percent: nil,
            percentText: "未取得",
            resetText: "リセット 未取得",
            barKind: .unknown,
            subNote: nil
        )
    }

    private static func claudeWindowLabel(_ raw: String) -> String {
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

    private static func codexDurationLabel(_ mins: Int?) -> String? {
        guard let mins else { return nil }
        if mins == 10080 { return "週次枠" }
        if mins % 1440 == 0 && mins >= 1440 { return "\(mins / 1440)日枠" }
        if mins % 60 == 0 && mins >= 60 { return "\(mins / 60)時間枠" }
        return "\(mins)分枠"
    }

    private static func formatCreditNote(_ credit: RawCredit) -> String? {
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

    private static func formatNumericString(_ str: String) -> String {
        guard let val = Double(str) else { return str }
        return formatNumber(val)
    }

    private static func formatNumber(_ value: Double) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        nf.locale = Locale(identifier: "en_US")
        nf.usesGroupingSeparator = true
        nf.maximumFractionDigits = value.truncatingRemainder(dividingBy: 1) == 0 ? 0 : 2
        return nf.string(from: NSNumber(value: value)) ?? String(value)
    }

    private static func formatPercent(_ value: Double, allowDecimal: Bool) -> String {
        if !allowDecimal || abs(value - value.rounded()) < 0.05 {
            return "\(Int(value.rounded()))%"
        }
        return String(format: "%.1f%%", value)
    }

    private static func formatWindowReset(
        resetsAt: String?,
        resetText: String?,
        referenceDate: Date,
        now: Date
    ) -> (String, Date?) {
        if let iso = resetsAt, let date = parseISO8601(iso) {
            return ("リセット \(formatResetDateTime(date, now: now, preferToday: true))", date)
        }
        if let text = resetText, !text.isEmpty {
            if let date = parseClaudeResetText(text, referenceDate: referenceDate) {
                return ("リセット \(formatResetDateTime(date, now: now, preferToday: true))", date)
            }
            return (text, nil)
        }
        return ("リセット 未取得", nil)
    }

    private static func formatHeaderDate(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = displayTimeZone
        df.dateFormat = "M/d HH:mm"
        return df.string(from: date)
    }

    private static func formatResetDateTime(_ date: Date, now: Date, preferToday: Bool) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = displayTimeZone
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = displayTimeZone
        if preferToday && cal.isDate(date, inSameDayAs: now) {
            df.dateFormat = "HH:mm"
            return "今日 \(df.string(from: date))"
        }
        df.dateFormat = "M/d HH:mm"
        return df.string(from: date)
    }

    private static func parseClaudeResetText(_ raw: String, referenceDate: Date) -> Date? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("Resets ") {
            cleaned = String(cleaned.dropFirst("Resets ".count))
        }
        var tz = displayTimeZone
        if let open = cleaned.lastIndex(of: "("), let close = cleaned.lastIndex(of: ")"), open < close {
            let tzName = String(cleaned[cleaned.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            if let parsedTZ = TimeZone(identifier: tzName) {
                tz = parsedTZ
            }
            cleaned = String(cleaned[..<open]).trimmingCharacters(in: .whitespaces)
        }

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
        let tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.count == 3,
           let month = englishMonth(tokens[0]),
           let day = Int(tokens[1]),
           let (hour, minute) = parse12HourTime(tokens[2]) {
            var comps = DateComponents()
            comps.timeZone = tz
            comps.year = refParts.year
            comps.month = month
            comps.day = day
            comps.hour = hour
            comps.minute = minute
            guard var candidate = cal.date(from: comps) else { return nil }
            if candidate < referenceDate.addingTimeInterval(-180 * 86400) {
                comps.year = (refParts.year ?? 2026) + 1
                candidate = cal.date(from: comps) ?? candidate
            }
            return candidate
        }

        return nil
    }

    private static func parse12HourTime(_ token: String) -> (Int, Int)? {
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

    private static func englishMonth(_ token: String) -> Int? {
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

    static func parseISO8601(_ str: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: str) { return d }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: str)
    }

    // Matches collector schedule (:00, :10, :20, :30, :40, :50, skipping config.quiet_hours); refresh 1 minute later.
    private static func nextCollectionRefreshDate(after now: Date, quietHours: WidgetQuietHours?) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = displayTimeZone
        let base = cal.dateComponents([.year, .month, .day, .hour], from: now)
        let minuteSlots = [1, 11, 21, 31, 41, 51]
        var candidates: [Date] = []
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
                        candidates.append(shifted)
                    }
                }
            }
        }
        return candidates.min()
    }
}
