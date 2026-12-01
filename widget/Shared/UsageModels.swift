import Foundation

// MARK: - Raw JSON schemas

struct WidgetConfigFile: Decodable {
    let accounts: [WidgetAccountConfig]?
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
    let schemaVersion: Int?
    let collectorVersion: Int?
    let generatedAt: String?
    let accounts: [RawAccount]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case collectorVersion = "collector_version"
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
    let detailsComplete: Bool?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id, provider, label, plan, status
        case shortLabel = "short_label"
        case fetchedAt = "fetched_at"
        case windows, credits
        case detailsComplete = "details_complete"
        case error
    }
}

struct RawWindow: Decodable {
    let name: String
    let remainingPercent: Double?
    let durationMins: Int?
    let resetsAt: String?
    let resetText: String?

    enum CodingKeys: String, CodingKey {
        case name
        case remainingPercent = "remaining_percent"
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

struct AntigravityQuotaFile: Decodable {
    let observedAt: String?
    let quota: [String: RawAntigravityQuota]?

    enum CodingKeys: String, CodingKey {
        case observedAt = "observed_at"
        case quota
    }
}

struct RawAntigravityQuota: Decodable {
    let remainingFraction: Double?
    let remainingAmount: Double?
    let resetTime: String?
    let disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case remainingFraction = "remaining_fraction"
        case remainingAmount = "remaining_amount"
        case resetTime = "reset_time"
        case disabled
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
}

struct UsageSnapshot: Equatable {
    let loadedAt: Date
    let generatedAt: Date?
    let cards: [AccountCardModel]
    let nextSuggestedRefresh: Date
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

    static func load(from directory: URL = defaultDataDirectory(), now: Date = Date()) -> UsageSnapshot {
        let configURL = directory.appendingPathComponent("config.json")
        let usageURL = directory.appendingPathComponent("ai-usage.json")
        let agURL = directory.appendingPathComponent("antigravity-quota.json")

        let configAccounts = loadEnabledConfigAccounts(from: configURL)
        var cards: [AccountCardModel] = []
        var generatedAt: Date? = nil
        var refreshCandidates: [Date] = [now.addingTimeInterval(10 * 60)]

        if let nextScheduled = nextCollectionRefreshDate(after: now) {
            refreshCandidates.append(nextScheduled)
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

        if let configured = configAccounts, !configured.isEmpty {
            let accountsByID = Dictionary(
                (parsedUsage?.accounts ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var addedErrorCard = false

            for entry in configured {
                let provider = normalizedProvider(entry.provider, id: entry.id)
                let title = entry.label ?? entry.id
                let shortTitle = entry.shortLabel ?? title

                if provider == "antigravity" {
                    let (agCard, agResetDates) = loadAntigravityCard(
                        from: agURL,
                        id: entry.id,
                        title: title,
                        shortTitle: shortTitle,
                        now: now
                    )
                    cards.append(agCard)
                    for d in agResetDates where d > now {
                        refreshCandidates.append(d.addingTimeInterval(60))
                    }
                    continue
                }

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
        } else {
            if let parsed = parsedUsage {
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

            if FileManager.default.fileExists(atPath: agURL.path) {
                let (agCard, agResetDates) = loadAntigravityCard(
                    from: agURL,
                    id: "antigravity",
                    title: "Antigravity CLI",
                    shortTitle: "Antigravity",
                    now: now
                )
                cards.append(agCard)
                for d in agResetDates where d > now {
                    refreshCandidates.append(d.addingTimeInterval(60))
                }
            }
        }

        let nextRefresh = refreshCandidates.min() ?? now.addingTimeInterval(15 * 60)
        return UsageSnapshot(
            loadedAt: now,
            generatedAt: generatedAt,
            cards: cards,
            nextSuggestedRefresh: max(nextRefresh, now.addingTimeInterval(60))
        )
    }

    private static func loadEnabledConfigAccounts(from url: URL) -> [WidgetAccountConfig]? {
        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(WidgetConfigFile.self, from: data),
              let accounts = parsed.accounts else {
            return nil
        }
        return accounts.filter { $0.enabled != false }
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

        let longWindows = windows.filter { ($0.durationMins ?? 0) > 10080 }
        let weeklyWindow = windows.first { ($0.durationMins ?? 0) == 10080 || $0.name == "codex/secondary" }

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

    private static func loadAntigravityCard(
        from url: URL,
        id: String,
        title: String,
        shortTitle: String,
        now: Date
    ) -> (AccountCardModel, [Date]) {
        guard let data = try? Data(contentsOf: url) else {
            return (
                AccountCardModel(
                    id: id,
                    title: title,
                    shortTitle: shortTitle,
                    plan: nil,
                    timestampText: "未取得",
                    rows: [],
                    footerNotes: [],
                    errorMessage: "未取得（観測ファイルなし）"
                ),
                []
            )
        }

        guard let parsed = try? JSONDecoder().decode(AntigravityQuotaFile.self, from: data) else {
            return (
                AccountCardModel(
                    id: id,
                    title: title,
                    shortTitle: shortTitle,
                    plan: nil,
                    timestampText: "未取得",
                    rows: [],
                    footerNotes: [],
                    errorMessage: "未取得（JSON解析失敗）"
                ),
                []
            )
        }

        guard let observedStr = parsed.observedAt, let observedDate = parseISO8601(observedStr) else {
            return (
                AccountCardModel(
                    id: id,
                    title: title,
                    shortTitle: shortTitle,
                    plan: nil,
                    timestampText: "未取得",
                    rows: [],
                    footerNotes: [],
                    errorMessage: "未取得（観測時刻が不正）"
                ),
                []
            )
        }

        let isFresh = now.timeIntervalSince(observedDate) < 30 * 60
        let timestampText = isFresh
            ? "\(formatHeaderDate(observedDate)) 取得"
            : "\(formatHeaderDate(observedDate)) 観測"
        guard let quotaMap = parsed.quota, !quotaMap.isEmpty else {
            return (
                AccountCardModel(
                    id: id,
                    title: title,
                    shortTitle: shortTitle,
                    plan: nil,
                    timestampText: timestampText,
                    rows: [],
                    footerNotes: [],
                    errorMessage: "未取得（利用枠が空）"
                ),
                []
            )
        }

        let sortedKeys = quotaMap.keys.sorted { lhs, rhs in
            let order = ["gemini-5h", "gemini-weekly"]
            let li = order.firstIndex(of: lhs) ?? Int.max
            let ri = order.firstIndex(of: rhs) ?? Int.max
            if li != ri { return li < ri }
            return lhs < rhs
        }

        var rows: [QuotaRowModel] = []
        var resetDates: [Date] = []

        for key in sortedKeys {
            guard let item = quotaMap[key] else { continue }
            let label: String
            switch key {
            case "gemini-5h":
                label = "Gemini 5時間"
            case "gemini-weekly":
                label = "Gemini週次"
            default:
                label = key
            }

            if item.disabled == true {
                rows.append(QuotaRowModel(
                    id: "ag-\(key)",
                    label: label,
                    percent: nil,
                    percentText: "無効",
                    resetText: "",
                    barKind: .unknown,
                    subNote: nil
                ))
                continue
            }

            let resetDate = item.resetTime.flatMap(parseISO8601)
            if let rd = resetDate { resetDates.append(rd) }

            let resetPassed = resetDate.map { now > $0 } ?? false
            let resetText: String
            if let rd = resetDate {
                if resetPassed {
                    resetText = "\(formatResetDateTime(rd, now: now, preferToday: false)) にリセット済み"
                } else {
                    resetText = "リセット \(formatResetDateTime(rd, now: now, preferToday: true))"
                }
            } else {
                resetText = "リセット 未取得"
            }

            let subNote = resetPassed ? "観測後にリセット時刻を過ぎたため、現在値は不明です。" : nil

            if let fraction = item.remainingFraction {
                let pct = min(max(fraction * 100.0, 0.0), 100.0)
                let barKind: BarKind = (!isFresh || resetPassed)
                    ? .stale
                    : (pct < 50.0 ? .low : .normal)
                rows.append(QuotaRowModel(
                    id: "ag-\(key)",
                    label: label,
                    percent: pct,
                    percentText: formatPercent(pct, allowDecimal: true),
                    resetText: resetText,
                    barKind: barKind,
                    subNote: subNote
                ))
            } else if let amount = item.remainingAmount {
                rows.append(QuotaRowModel(
                    id: "ag-\(key)",
                    label: label,
                    percent: nil,
                    percentText: "\(formatNumber(amount))（単位未提示）",
                    resetText: resetText,
                    barKind: .unknown,
                    subNote: subNote
                ))
            } else {
                rows.append(QuotaRowModel(
                    id: "ag-\(key)",
                    label: label,
                    percent: nil,
                    percentText: "未取得",
                    resetText: resetText,
                    barKind: .unknown,
                    subNote: subNote
                ))
            }
        }

        var footerNotes: [String] = []
        if now.timeIntervalSince(observedDate) >= 24 * 60 * 60 {
            footerNotes.append("観測から24時間以上経過しているため、現在値は不明です。")
        } else if !isFresh {
            footerNotes.append("数値はいずれも観測時のもので、その後の使用は反映されていません。")
        }

        return (
            AccountCardModel(
                id: id,
                title: title,
                shortTitle: shortTitle,
                plan: nil,
                timestampText: timestampText,
                rows: rows,
                footerNotes: footerNotes,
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
        guard let h = Int(parts[0]), h >= 1 && h <= 12 else { return nil }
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

    // Matches collector schedule (:05, :15, :25, :35, :45, :55); schedule widget refresh 1 minute later.
    private static func nextCollectionRefreshDate(after now: Date) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = displayTimeZone
        let base = cal.dateComponents([.year, .month, .day, .hour], from: now)
        let minuteSlots = [6, 16, 26, 36, 46, 56]
        var candidates: [Date] = []
        for hourOffset in 0...1 {
            for m in minuteSlots {
                var c = base
                c.minute = m
                c.second = 0
                if let d = cal.date(from: c),
                   let shifted = cal.date(byAdding: .hour, value: hourOffset, to: d),
                   shifted > now {
                    candidates.append(shifted)
                }
            }
        }
        return candidates.min()
    }
}
