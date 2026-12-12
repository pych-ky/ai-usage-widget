// WidgetKit extension: timeline provider and adaptive quota layouts.
import WidgetKit
import SwiftUI

struct UsageEntry: TimelineEntry {
    static let loadingNotice = "AI利用枠を読み込み中…"

    let date: Date
    let snapshot: UsageSnapshot
}

struct UsageTimelineProvider: TimelineProvider {
    // Return the placeholder immediately without reading saved usage.
    func placeholder(in context: Context) -> UsageEntry {
        let now = Date()
        let snapshot = UsageSnapshot(cards: [], nextSuggestedRefresh: now, notice: UsageEntry.loadingNotice)
        return UsageEntry(date: now, snapshot: snapshot)
    }

    // Supply a preview of the current usage.
    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        let now = Date()
        completion(UsageEntry(date: now, snapshot: UsageLoader.load(now: now)))
    }

    // Send the current timeline to WidgetKit.
    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        completion(timeline(from: UsageLoader.defaultDataDirectory(), now: Date()))
    }

    // Render only the current dashboard, regardless of how many quotas expire separately.
    func timeline(from directory: URL, now: Date) -> Timeline<UsageEntry> {
        var loader = UsageLoader(from: directory, now: now)
        let snapshot = loader.snapshot()
        let entry = UsageEntry(date: now, snapshot: snapshot)
        // Request a fresh view at expiry even when the collector is paused.
        let refresh = min(snapshot.nextSuggestedRefresh, loader.expirations.min() ?? .distantFuture)
        return Timeline(entries: [entry], policy: .after(refresh))
    }
}

struct AIUsageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.redactionReasons) private var redactionReasons
    let entry: UsageEntry

    private var cards: [AccountCardModel] { entry.snapshot.cards }

    var body: some View {
        Group {
            if redactionReasons.contains(.placeholder) {
                noticeView(UsageEntry.loadingNotice).unredacted()
            } else if let notice = entry.snapshot.notice {
                noticeView(notice)
            } else {
                switch family {
                case .systemExtraLarge:
                    extraLargeBody
                case .systemLarge:
                    largeBody
                case .systemMedium where cards.count == 1:
                    largeBody
                default:
                    summary(small: family == .systemSmall)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                }
            }
        }
        .preferredColorScheme(.dark)
        .containerBackground(UsagePalette.canvas, for: .widget)
    }

    // Show a loading message or notice in place of the account cards.
    private func noticeView(_ notice: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.50percent")
                .font(.title2)
                .foregroundStyle(UsagePalette.teal)
            Text(notice)
                .font(.system(size: 13))
                .foregroundStyle(UsagePalette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(12)
    }

    // Display the widget title and update status.
    private func heading(small: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "gauge.with.dots.needle.50percent")
                .foregroundStyle(UsagePalette.teal)
            Text("AI利用枠")
                .foregroundStyle(UsagePalette.textPrimary)
            Spacer(minLength: 0)
            if small {
                Text("残り")
                    .font(.system(size: 10))
                    .foregroundStyle(UsagePalette.textMuted)
            } else {
                Text(entry.snapshot.updatedText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .monospacedDigit()
            }
        }
        .font(.system(size: small ? 11.5 : 13, weight: .semibold))
        .lineLimit(1)
    }

    private var extraLargeBody: some View {
        let (left, right) = splitColumns(cards)
        return VStack(spacing: 9) {
            HStack(spacing: 22) {
                heading()
                UsageLegendView()
            }
            HStack(alignment: .top, spacing: 10) {
                column(left)
                if !right.isEmpty {
                    column(right)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
    }

    // Arrange account cards in one column.
    private func column(_ accounts: [AccountCardModel]) -> some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 8) {
                ForEach(accounts) { card in
                    AccountCardView(card: card, style: .compact)
                }
                Spacer(minLength: 0)
            }
            sections(accounts)
            summaryRows(accounts, small: false, capacity: 11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var largeBody: some View {
        VStack(spacing: 4) {
            heading()
            column(cards)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // Separate account cards in the list layout.
    private func sections(_ accounts: [AccountCardModel]) -> some View {
        VStack(spacing: 0) {
            ForEach(accounts) { card in
                if card.id != accounts.first?.id {
                    Rectangle().fill(UsagePalette.divider)
                        .frame(height: 1)
                        .padding(.vertical, 1)
                }
                AccountCardView(card: card, style: .list)
            }
            Spacer(minLength: 0)
        }
    }

    // Build the compact account overview.
    private func summary(small: Bool) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                heading(small: small)
                if !small {
                    Text("残り")
                        .frame(width: 43, alignment: .trailing)
                    Text("リセット")
                        .frame(width: 69, alignment: .trailing)
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(UsagePalette.textMuted)
            if small, cards.count == 1, let card = cards.first {
                singleAccount(card)
            } else {
                summaryRows(cards, small: small, capacity: 6)
            }
        }
    }

    // Display the leading quota for one account.
    private func singleAccount(_ card: AccountCardModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(card.shortTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(UsagePalette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if let row = card.headline {
                HStack(alignment: .firstTextBaseline) {
                    QuotaValue(row: row)
                        .font(.system(size: 27, weight: .bold, design: .rounded))
                    Spacer(minLength: 0)
                    Text(row.compactLabel)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                QuotaBarView(row: row).frame(height: 7)
                Text(row.barKind == .stale ? card.timestampText : "リセット \(row.resetText)")
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.top, 4)
            } else {
                Text(card.errorMessage ?? card.notice ?? "未取得")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(UsagePalette.textSecondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // Fit account summaries into the available rows.
    private func summaryRows(_ accounts: [AccountCardModel], small: Bool, capacity: Int) -> some View {
        let count = accounts.count > capacity ? capacity - 1 : accounts.count
        return VStack(spacing: 0) {
            ForEach(accounts.prefix(count)) { card in
                summaryRow(card, small: small)
                    .frame(maxHeight: .infinity)
            }
            if accounts.count > count {
                Text("ほか \(accounts.count - count) 件をアプリで表示")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(UsagePalette.teal)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    // Show an account's remaining quota and reset time.
    private func summaryRow(_ card: AccountCardModel, small: Bool) -> some View {
        let row = card.headline
        return HStack(spacing: small ? 4 : 6) {
            Text(card.shortTitle)
                .font(.system(size: small ? 11 : 12, weight: .medium))
                .foregroundStyle(UsagePalette.textPrimary)
                .frame(minWidth: 72, maxWidth: small ? 90 : 94, alignment: .leading)
            if let row, row.barKind != .stale {
                if !small {
                    Text(row.compactLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(UsagePalette.textSecondary)
                        .frame(width: 53, alignment: .leading)
                    QuotaBarView(row: row).frame(minWidth: 30, maxHeight: 5.5)
                }
                QuotaValue(row: row)
                    .font(.system(size: small ? 11.5 : 13, weight: .semibold))
                    .frame(width: small ? 38 : 43, alignment: .trailing)
                if !small {
                    Text(row.resetText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(UsagePalette.textMuted)
                        .monospacedDigit()
                        .frame(width: 69, alignment: .trailing)
                        .accessibilityLabel("リセット \(row.resetText)")
                }
            } else {
                Spacer(minLength: 0)
                if row?.barKind == .stale {
                    Label(small ? "更新待ち" : "更新待ち  \(card.timestampText)", systemImage: "clock")
                        .foregroundStyle(UsagePalette.textMuted)
                } else if let notice = card.notice {
                    Text(small ? "枠なし" : notice)
                        .foregroundStyle(UsagePalette.textMuted)
                } else {
                    Text(small ? "未取得" : card.errorMessage ?? "未取得")
                        .foregroundStyle(UsagePalette.amber)
                }
            }
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .accessibilityElement(children: .combine)
    }

    // Splits cards into two columns with roughly equal estimated heights.
    private func splitColumns(_ cards: [AccountCardModel]) -> ([AccountCardModel], [AccountCardModel]) {
        guard cards.count > 1 else { return (cards, []) }
        let weights = cards.map { card in
            let noteCount = card.rows.filter { $0.subNote != nil }.count + card.footerNotes.count
            return max(card.rows.count, 1) + noteCount + 1
        }
        let total = weights.reduce(0, +)
        var bestSplit = 1
        var bestDiff = Int.max
        var leftWeight = 0
        for split in 1..<cards.count {
            leftWeight += weights[split - 1]
            let diff = abs(leftWeight - (total - leftWeight))
            if diff < bestDiff {
                bestDiff = diff
                bestSplit = split
            }
        }
        return (Array(cards[..<bestSplit]), Array(cards[bestSplit...]))
    }
}

@main
struct AIUsageWidget: Widget {
    let kind = "AIUsageWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: UsageTimelineProvider()) { entry in
            AIUsageWidgetView(entry: entry)
        }
        .configurationDisplayName("AI利用枠")
        .description("AI利用枠の残量とリセット時刻を表示します。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}
