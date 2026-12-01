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
            switch family {
            case .systemExtraLarge:
                extraLargeBody
            case .systemLarge:
                largeBody
            default:
                mediumBody
            }
        }
        .preferredColorScheme(.dark)
        .containerBackground(UsagePalette.canvas, for: .widget)
    }

    // MARK: Extra Large (~704x344): balanced 2-column dashboard for configured accounts

    private var extraLargeBody: some View {
        let (leftCards, rightCards) = splitColumns(entry.snapshot.cards)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text("AI利用枠")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(UsagePalette.textPrimary)
                Spacer()
                UsageLegendView()
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 8.5) {
                    ForEach(leftCards) { card in
                        AccountCardView(card: card)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 8.5) {
                    ForEach(rightCards) { card in
                        AccountCardView(card: card)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: Large (~344x344): airy native-style sectioned list with clear hierarchy

    private var largeBody: some View {
        let cards = entry.snapshot.cards
        let commonFetched = dominantFetchedTimestamp(in: cards)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("AI利用枠")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(UsagePalette.textPrimary)
                Spacer()
                if let commonFetched {
                    Text(commonFetched)
                        .font(.system(size: 11))
                        .foregroundStyle(UsagePalette.textMuted)
                        .monospacedDigit()
                }
            }
            .padding(.bottom, 8)

            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                if index > 0 {
                    Rectangle()
                        .fill(UsagePalette.divider)
                        .frame(height: 1)
                        .padding(.vertical, 6)
                }
                largeSection(card, hideTimestampIfMatches: commonFetched)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    // MARK: Medium (~344x164): one key row per service

    private var mediumBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(entry.snapshot.cards.prefix(5)) { card in
                mediumSummaryRow(card)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: Section & compact helpers

    private func splitColumns(_ cards: [AccountCardModel]) -> ([AccountCardModel], [AccountCardModel]) {
        guard cards.count > 1 else { return (cards, []) }
        let weights = cards.map { max($0.rows.count, 1) + 1 }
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

    private func largeSection(_ card: AccountCardModel, hideTimestampIfMatches common: String?) -> some View {
        let showTimestamp = !card.timestampText.isEmpty && card.timestampText != common

        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(card.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(UsagePalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if showTimestamp {
                    Text(card.timestampText)
                        .font(.system(size: 11))
                        .foregroundStyle(UsagePalette.textMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            if let err = card.errorMessage {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(UsagePalette.amber)
                    .lineLimit(1)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(card.rows) { row in
                        HStack(spacing: 8) {
                            Text(row.label)
                                .font(.system(size: 12.5))
                                .foregroundStyle(UsagePalette.textSecondary)
                                .frame(width: 86, alignment: .leading)
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                            QuotaBarView(percent: row.percent, kind: row.barKind, height: 6)
                            Text(row.percentText)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(percentColor(for: row.barKind))
                                .monospacedDigit()
                                .frame(width: 47, alignment: .trailing)
                                .lineLimit(1)
                            Text(shortReset(row.resetText))
                                .font(.system(size: 11))
                                .foregroundStyle(UsagePalette.textMuted)
                                .monospacedDigit()
                                .frame(width: 72, alignment: .trailing)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func mediumSummaryRow(_ card: AccountCardModel) -> some View {
        let primary = pickHeadlineRow(card)
        return HStack(spacing: 8) {
            Text(card.shortTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(UsagePalette.textPrimary)
                .frame(width: 92, alignment: .leading)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            if let row = primary {
                QuotaBarView(percent: row.percent, kind: row.barKind, height: 6)
                Text(row.percentText)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(percentColor(for: row.barKind))
                    .monospacedDigit()
                    .frame(width: 46, alignment: .trailing)
                    .lineLimit(1)
                Text(shortReset(row.resetText))
                    .font(.system(size: 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .monospacedDigit()
                    .frame(width: 74, alignment: .trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else {
                QuotaBarView(percent: nil, kind: .unknown, height: 6)
                Text("未取得")
                    .font(.system(size: 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .frame(width: 128, alignment: .trailing)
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
