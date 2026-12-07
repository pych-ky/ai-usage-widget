// WidgetKit extension: timeline provider and the medium, large and extra large layouts.
import WidgetKit
import SwiftUI

struct UsageEntry: TimelineEntry {
    let date: Date
    let snapshot: UsageSnapshot
}

struct UsageTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: Date(), snapshot: UsageLoader.load())
    }

    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        let now = Date()
        completion(UsageEntry(date: now, snapshot: UsageLoader.load(now: now)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        let now = Date()
        let snapshot = UsageLoader.load(now: now)
        let entry = UsageEntry(date: now, snapshot: snapshot)
        completion(Timeline(entries: [entry], policy: .after(snapshot.nextSuggestedRefresh)))
    }
}

struct AIUsageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: UsageEntry

    var body: some View {
        Group {
            if let notice = entry.snapshot.notice {
                Text(notice)
                    .font(.system(size: 13))
                    .foregroundStyle(UsagePalette.textMuted)
            } else {
                switch family {
                case .systemExtraLarge:
                    extraLargeBody
                case .systemLarge:
                    largeBody
                default:
                    mediumBody
                }
            }
        }
        .preferredColorScheme(.dark)
        .containerBackground(UsagePalette.canvas, for: .widget)
    }

    // MARK: Extra Large (~704x344): balanced 2-column dashboard for configured accounts

    private var extraLargeBody: some View {
        let (leftCards, rightCards) = splitColumns(entry.snapshot.cards)
        let compact = max(leftCards.count, rightCards.count) >= 3

        return VStack(alignment: .leading, spacing: compact ? 6.5 : 8) {
            HStack(alignment: .center) {
                Text("AI利用枠")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(UsagePalette.textPrimary)
                Spacer()
                UsageLegendView()
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: compact ? 6.5 : 8.5) {
                    ForEach(leftCards) { card in
                        AccountCardView(card: card, compact: compact)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: compact ? 6.5 : 8.5) {
                    ForEach(rightCards) { card in
                        AccountCardView(card: card, compact: compact)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, compact ? 10 : 12)
    }

    // MARK: Large (~344x344): airy native-style sectioned list with clear hierarchy

    private var largeBody: some View {
        let cards = entry.snapshot.cards
        let commonFetched = dominantFetchedTimestamp(in: cards)
        let totalRows = cards.reduce(0) { $0 + max($1.rows.count, 1) }
        let dense = cards.count > 5 || totalRows > 10

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("AI利用枠")
                    .font(.system(size: dense ? 12 : 13, weight: .semibold))
                    .foregroundStyle(UsagePalette.textPrimary)
                Spacer()
                if let commonFetched {
                    Text(commonFetched)
                        .font(.system(size: dense ? 10 : 10.5))
                        .foregroundStyle(UsagePalette.textMuted)
                        .monospacedDigit()
                }
            }
            .padding(.bottom, dense ? 3 : 5)

            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                if index > 0 {
                    Rectangle()
                        .fill(UsagePalette.divider)
                        .frame(height: 1)
                        .padding(.vertical, dense ? 2 : 3.5)
                }
                largeSection(card, hideTimestampIfMatches: commonFetched, dense: dense)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, dense ? 14 : 15)
        .padding(.vertical, dense ? 8 : 10)
    }

    // MARK: Medium (~344x164): one key row per service

    private var mediumBody: some View {
        let cards = entry.snapshot.cards
        let compact = cards.count > 5

        return VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            ForEach(cards) { card in
                mediumSummaryRow(card, compact: compact)
            }
        }
        .padding(.horizontal, compact ? 14 : 16)
        .padding(.vertical, compact ? 9 : 14)
    }

    // MARK: Section & compact helpers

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

    private func dominantFetchedTimestamp(in cards: [AccountCardModel]) -> String? {
        let fetched = cards.map(\.timestampText).filter { $0.hasSuffix("取得") }
        guard !fetched.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for ts in fetched { counts[ts, default: 0] += 1 }
        return counts.max(by: { $0.value < $1.value })?.key
    }

    // Renders one account section of the large widget; dense tightens spacing for long content.
    private func largeSection(_ card: AccountCardModel, hideTimestampIfMatches common: String?, dense: Bool) -> some View {
        let showTimestamp = !card.timestampText.isEmpty && card.timestampText != common

        return VStack(alignment: .leading, spacing: dense ? 1.5 : 2.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(card.title)
                    .font(.system(size: dense ? 11.5 : 12.5, weight: .medium))
                    .foregroundStyle(UsagePalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                if showTimestamp {
                    Text(card.timestampText)
                        .font(.system(size: dense ? 10 : 10.5))
                        .foregroundStyle(UsagePalette.textMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            if let err = card.errorMessage {
                Text(err)
                    .font(.system(size: dense ? 10.5 : 11.5))
                    .foregroundStyle(UsagePalette.amber)
                    .lineLimit(1)
            } else if let notice = card.notice {
                Text(notice)
                    .font(.system(size: dense ? 10.5 : 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .lineLimit(1)
            } else {
                VStack(alignment: .leading, spacing: dense ? 1.5 : 2) {
                    ForEach(card.rows) { row in
                        HStack(spacing: dense ? 7 : 8) {
                            Text(row.label)
                                .font(.system(size: dense ? 11 : 12))
                                .foregroundStyle(UsagePalette.textSecondary)
                                .frame(width: dense ? 80 : 84, alignment: .leading)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            QuotaBarView(percent: row.percent, kind: row.barKind, height: dense ? 5 : 5.5)
                            Text(row.percentText)
                                .font(.system(size: dense ? 11.5 : 12.5, weight: .semibold))
                                .foregroundStyle(percentColor(for: row.barKind))
                                .monospacedDigit()
                                .frame(width: dense ? 40 : 44, alignment: .trailing)
                                .lineLimit(1)
                            Text(shortReset(row.resetText))
                                .font(.system(size: dense ? 10 : 10.5))
                                .foregroundStyle(UsagePalette.textMuted)
                                .monospacedDigit()
                                .frame(width: dense ? 68 : 72, alignment: .trailing)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // Renders one account as a single headline row in the medium widget.
    private func mediumSummaryRow(_ card: AccountCardModel, compact: Bool) -> some View {
        let primary = pickHeadlineRow(card)
        return HStack(spacing: compact ? 7 : 8) {
            Text(card.shortTitle)
                .font(.system(size: compact ? 12 : 13, weight: .medium))
                .foregroundStyle(UsagePalette.textPrimary)
                .frame(width: compact ? 98 : 92, alignment: .leading)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            if let row = primary {
                QuotaBarView(percent: row.percent, kind: row.barKind, height: compact ? 5.5 : 6)
                Text(row.percentText)
                    .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
                    .foregroundStyle(percentColor(for: row.barKind))
                    .monospacedDigit()
                    .frame(width: compact ? 42 : 46, alignment: .trailing)
                    .lineLimit(1)
                Text(shortReset(row.resetText))
                    .font(.system(size: compact ? 11 : 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .monospacedDigit()
                    .frame(width: compact ? 70 : 74, alignment: .trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else if let notice = card.notice {
                Spacer(minLength: 0)
                Text(notice)
                    .font(.system(size: compact ? 11 : 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            } else {
                QuotaBarView(percent: nil, kind: .unknown, height: compact ? 5.5 : 6)
                Text("未取得")
                    .font(.system(size: compact ? 11 : 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .frame(width: compact ? 120 : 128, alignment: .trailing)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func pickHeadlineRow(_ card: AccountCardModel) -> QuotaRowModel? {
        guard !card.rows.isEmpty else { return nil }
        let numericRows = card.rows.compactMap { row -> (QuotaRowModel, Double)? in
            guard let pct = row.percent else { return nil }
            return (row, pct)
        }
        return numericRows.min(by: { $0.1 < $1.1 })?.0 ?? card.rows.first
    }

    private func shortReset(_ text: String) -> String {
        if text.hasPrefix("リセット ") {
            return String(text.dropFirst("リセット ".count))
        }
        if text.hasPrefix("resets ") {
            return String(text.dropFirst("resets ".count))
        }
        return text.replacingOccurrences(of: " にリセット済み", with: " 済")
    }

    private func percentColor(for kind: BarKind) -> Color {
        switch kind {
        case .normal: return UsagePalette.textPrimary
        case .low: return UsagePalette.amber
        case .stale: return UsagePalette.textPrimary.opacity(0.85)
        case .unknown: return UsagePalette.textMuted
        }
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
        .supportedFamilies([.systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}
