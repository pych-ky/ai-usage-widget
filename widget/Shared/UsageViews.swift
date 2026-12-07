// Shared SwiftUI views for usage cards: palette, progress bars, legend and rows.
import SwiftUI

// MARK: - Theme palette

enum UsagePalette {
    static let canvas = Color(red: 0.055, green: 0.067, blue: 0.090)           // #0e1117
    static let cardBackground = Color.white.opacity(0.045)
    static let cardBorder = Color.white.opacity(0.08)
    static let divider = Color.white.opacity(0.09)
    static let trackBackground = Color.white.opacity(0.10)

    static let teal = Color(red: 0.20, green: 0.84, blue: 0.67)                // #33d6ab
    static let amber = Color(red: 0.96, green: 0.62, blue: 0.04)               // #f59e0b
    static let staleFill = Color(red: 0.20, green: 0.84, blue: 0.67).opacity(0.24)
    static let staleStroke = Color(red: 0.20, green: 0.84, blue: 0.67).opacity(0.55)
    static let stripeColor = Color.white.opacity(0.14)

    static let textPrimary = Color(white: 0.96)
    static let textSecondary = Color(white: 0.72)
    static let textMuted = Color(white: 0.52)
}

// MARK: - Progress bar

struct QuotaBarView: View {
    let percent: Double?
    let kind: BarKind
    let height: CGFloat

    var body: some View {
        GeometryReader { geo in
            let radius = height / 2
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: radius)
                    .fill(UsagePalette.trackBackground)

                switch kind {
                case .normal:
                    fillBar(width: barWidth(total: geo.size.width), radius: radius)
                        .fill(UsagePalette.teal)
                case .low:
                    fillBar(width: barWidth(total: geo.size.width), radius: radius)
                        .fill(UsagePalette.amber)
                case .stale:
                    let w = barWidth(total: geo.size.width)
                    if w > 0 {
                        ZStack {
                            RoundedRectangle(cornerRadius: radius)
                                .fill(UsagePalette.staleFill)
                            RoundedRectangle(cornerRadius: radius)
                                .strokeBorder(
                                    UsagePalette.staleStroke,
                                    style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                                )
                        }
                        .frame(width: w, height: height)
                    }
                case .unknown:
                    DiagonalStripesView()
                        .clipShape(RoundedRectangle(cornerRadius: radius))
                }
            }
        }
        .frame(height: height)
    }

    private func barWidth(total: CGFloat) -> CGFloat {
        guard let pct = percent, pct > 0 else { return 0 }
        return max(height, total * CGFloat(min(max(pct, 0), 100) / 100.0))
    }

    private func fillBar(width: CGFloat, radius: CGFloat) -> some Shape {
        BarFillShape(width: width, cornerRadius: radius)
    }
}

private struct BarFillShape: Shape {
    let width: CGFloat
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        guard width > 0 else { return Path() }
        let barRect = CGRect(x: 0, y: 0, width: min(width, rect.width), height: rect.height)
        return Path(roundedRect: barRect, cornerRadius: cornerRadius)
    }
}

struct DiagonalStripesView: View {
    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 7
            var path = Path()
            var x: CGFloat = -size.height
            while x < size.width + size.height {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += step
            }
            context.stroke(path, with: .color(UsagePalette.stripeColor), lineWidth: 2)
        }
    }
}

// MARK: - Legend

struct UsageLegendView: View {
    var body: some View {
        HStack(spacing: 12) {
            legendItem(label: "残量", kind: .normal)
            legendItem(label: "残り50%未満", kind: .low)
            legendItem(label: "古い観測値", kind: .stale)
            legendItem(label: "未取得・不明", kind: .unknown)
        }
    }

    private func legendItem(label: String, kind: BarKind) -> some View {
        HStack(spacing: 5) {
            QuotaBarView(percent: 100, kind: kind, height: 6)
                .frame(width: 16)
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(UsagePalette.textSecondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Account card

struct AccountCardView: View {
    let card: AccountCardModel
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5.5 : 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(headerTitle)
                    .font(.system(size: compact ? 13.5 : 14.5, weight: .semibold))
                    .foregroundStyle(UsagePalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                Text(card.timestampText)
                    .font(.system(size: compact ? 11 : 11.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if let err = card.errorMessage {
                Text(err)
                    .font(.system(size: compact ? 11.5 : 12.5))
                    .foregroundStyle(UsagePalette.amber)
            } else if let notice = card.notice {
                Text(notice)
                    .font(.system(size: compact ? 11.5 : 12.5))
                    .foregroundStyle(UsagePalette.textMuted)
            } else {
                VStack(alignment: .leading, spacing: compact ? 4.5 : 6) {
                    ForEach(card.rows) { row in
                        QuotaRowView(row: row, compact: compact)
                    }
                }
            }

            if !card.footerNotes.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(card.footerNotes, id: \.self) { note in
                        Text(note)
                            .font(.system(size: compact ? 10 : 10.5))
                            .foregroundStyle(UsagePalette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, compact ? 6.5 : 8.5)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(UsagePalette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(UsagePalette.cardBorder, lineWidth: 1)
                )
        )
    }

    private var headerTitle: String {
        if let plan = card.plan, !plan.isEmpty {
            return "\(card.title)（\(plan)）"
        }
        return card.title
    }
}

struct QuotaRowView: View {
    let row: QuotaRowModel
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 1.5 : 2) {
            HStack(alignment: .center, spacing: 8) {
                Text(row.label)
                    .font(.system(size: compact ? 12.5 : 13))
                    .foregroundStyle(UsagePalette.textSecondary)
                    .frame(width: compact ? 86 : 92, alignment: .leading)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                QuotaBarView(percent: row.percent, kind: row.barKind, height: compact ? 6 : 6.5)

                Text(row.percentText)
                    .font(.system(size: compact ? 13 : 14, weight: .semibold))
                    .foregroundStyle(percentColor)
                    .monospacedDigit()
                    .frame(width: compact ? 45 : 48, alignment: .trailing)
                    .lineLimit(1)

                Text(compactResetText)
                    .font(.system(size: compact ? 11.5 : 12))
                    .foregroundStyle(UsagePalette.textMuted)
                    .monospacedDigit()
                    .frame(width: compact ? 78 : 82, alignment: .trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            if let note = row.subNote {
                Text(note)
                    .font(.system(size: compact ? 10 : 11))
                    .foregroundStyle(UsagePalette.textMuted)
                    .padding(.leading, compact ? 94 : 100)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var compactResetText: String {
        if row.resetText.hasPrefix("リセット ") {
            return String(row.resetText.dropFirst("リセット ".count))
        }
        if row.resetText.hasPrefix("resets ") {
            return String(row.resetText.dropFirst("resets ".count))
        }
        return row.resetText.replacingOccurrences(of: " にリセット済み", with: " 済")
    }

    private var percentColor: Color {
        switch row.barKind {
        case .normal: return UsagePalette.textPrimary
        case .low: return UsagePalette.amber
        case .stale: return UsagePalette.textPrimary.opacity(0.85)
        case .unknown: return UsagePalette.textMuted
        }
    }
}
