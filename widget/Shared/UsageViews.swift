// Shared SwiftUI views for usage cards, progress bars and account summaries.
import SwiftUI

enum UsagePalette {
    static let canvas = LinearGradient(
        colors: [Color(red: 0.075, green: 0.11, blue: 0.16), Color(red: 0.045, green: 0.06, blue: 0.09)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let cardBackground = Color.white.opacity(0.055)
    static let cardBorder = Color.white.opacity(0.09)
    static let divider = Color.white.opacity(0.11)
    static let trackBackground = Color.white.opacity(0.12)
    static let teal = Color(red: 0.30, green: 0.88, blue: 0.75)
    static let amber = Color(red: 1, green: 0.76, blue: 0.34)
    static let coral = Color(red: 1, green: 0.49, blue: 0.48)
    static let textPrimary = Color(white: 0.97)
    static let textSecondary = Color(red: 0.81, green: 0.85, blue: 0.91)
    static let textMuted = Color(red: 0.64, green: 0.70, blue: 0.78)
}

extension QuotaRowModel {
    var tint: Color {
        switch barKind {
        case .normal: return UsagePalette.teal
        case .low: return percent == 0 ? UsagePalette.coral : UsagePalette.amber
        case .stale, .unknown: return UsagePalette.textMuted
        }
    }

    var valueDescription: String {
        let value = percent == nil ? percentText : "残り\(percentText)"
        return barKind == .stale ? "前回の値、\(value)" : value
    }

    var compactLabel: String {
        switch label {
        case "週次・全モデル": return "週次・全体"
        case "Gemini 5時間": return "5時間枠"
        case "Gemini週次": return "週次枠"
        default:
            guard label.contains(" ") else { return label }
            return label.replacingOccurrences(of: "時間枠", with: "h")
                .replacingOccurrences(of: "週次枠", with: "週次")
        }
    }
}

struct QuotaBarView: View {
    let row: QuotaRowModel

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height
            let fill = min(width, max(height, width * (row.percent ?? 0) / 100))
            ZStack(alignment: .leading) {
                Capsule().fill(UsagePalette.trackBackground)
                if let percent = row.percent, percent > 0 {
                    if row.barKind == .stale {
                        Capsule().strokeBorder(row.tint, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            .frame(width: fill)
                    } else {
                        Capsule().fill(row.tint).frame(width: fill)
                    }
                } else if row.barKind == .unknown {
                    Canvas { context, size in
                        var path = Path()
                        for x in stride(from: -size.height, to: size.width, by: 6) {
                            path.move(to: CGPoint(x: x, y: size.height))
                            path.addLine(to: CGPoint(x: x + size.height, y: 0))
                        }
                        context.stroke(path, with: .color(row.tint.opacity(0.5)), lineWidth: 2)
                    }
                    .clipShape(Capsule())
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct QuotaValue: View {
    let row: QuotaRowModel

    var body: some View {
        Group {
            if row.barKind == .stale {
                Text("\(Image(systemName: "clock")) \(row.percentText)")
            } else {
                Text(row.percentText)
            }
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .foregroundStyle(row.barKind == .normal ? UsagePalette.textPrimary : row.tint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.valueDescription)
    }
}

struct UsageLegendView: View {
    var body: some View {
        HStack(spacing: 13) {
            legend("残り50%以上", color: UsagePalette.teal)
            legend("50%未満", color: UsagePalette.amber)
            legend("残りなし", color: UsagePalette.coral)
            Label("前回の値", systemImage: "clock")
        }
        .font(.system(size: 11))
        .foregroundStyle(UsagePalette.textSecondary)
        .lineLimit(1)
    }

    // Pair a quota indicator color with its label.
    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title)
        }
    }
}

enum CardStyle {
    case list, compact, detail

    // Select the measurement for the current display style.
    func size(_ list: CGFloat, _ compact: CGFloat, _ detail: CGFloat) -> CGFloat {
        switch self {
        case .list: return list
        case .compact: return compact
        case .detail: return detail
        }
    }
}

struct AccountCardView: View {
    let card: AccountCardModel
    let style: CardStyle

    private var list: Bool { style == .list }
    private var detail: Bool { style == .detail }

    var body: some View {
        VStack(alignment: .leading, spacing: style.size(1, 5, 10)) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(card.title)
                    .font(.system(size: style.size(12, 13.5, 16), weight: .semibold))
                    .foregroundStyle(UsagePalette.textPrimary)
                    .lineLimit(detail ? nil : 1)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(1)
                if !list, let plan = card.plan, !plan.isEmpty {
                    Text(plan)
                        .font(.system(size: detail ? 12 : 11, weight: .medium))
                        .foregroundStyle(UsagePalette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if card.errorMessage == nil {
                    Text(card.timestampText)
                        .font(.system(size: style.size(10, 10.5, 12)))
                        .monospacedDigit()
                        .foregroundStyle(UsagePalette.textMuted)
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            if let message = card.errorMessage ?? card.notice {
                Text(message)
                    .font(.system(size: style.size(11, 12, 13)))
                    .foregroundStyle(card.errorMessage == nil ? UsagePalette.textMuted : UsagePalette.amber)
                    .lineLimit(detail ? nil : 2)
            } else {
                ForEach(card.rows) { row in
                    quotaRow(row)
                }
            }

            if !list {
                ForEach(card.footerNotes, id: \.self) { note in
                    Text(note)
                        .font(.system(size: detail ? 12 : 10.5))
                        .foregroundStyle(UsagePalette.textMuted)
                }
            }
        }
        .padding(.horizontal, style.size(0, 12, 18))
        .padding(.vertical, style.size(0, 8, 15))
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if !list {
                RoundedRectangle(cornerRadius: 13)
                    .fill(UsagePalette.cardBackground)
                    .strokeBorder(UsagePalette.cardBorder, lineWidth: 1)
            }
        }
    }

    // Display the value, bar and reset information for one window.
    private func quotaRow(_ row: QuotaRowModel) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: list ? 6 : 8) {
                Text(row.label)
                    .font(.system(size: style.size(11, 12, 13)))
                    .foregroundStyle(UsagePalette.textSecondary)
                    .lineLimit(detail ? nil : 1)
                    .minimumScaleFactor(0.8)
                    .frame(width: style.size(84, 90, 124), alignment: .leading)
                QuotaBarView(row: row)
                    .frame(height: style.size(5, 6, 8))
                QuotaValue(row: row)
                    .font(.system(size: style.size(12, 13, 15), weight: .semibold))
                    .frame(width: style.size(51, 54, 76), alignment: .trailing)
                let reset = detail ? row.resetText + (row.timeLeft.map { "（あと\($0)）" } ?? "") : row.resetText
                Text(reset)
                    .font(.system(size: style.size(10.5, 11, 12)))
                    .foregroundStyle(UsagePalette.textMuted)
                    .monospacedDigit()
                    .lineLimit(detail ? nil : 1)
                    .minimumScaleFactor(0.8)
                    .frame(width: style.size(75, 82, 188), alignment: .trailing)
                    .accessibilityLabel("リセット \(reset)")
            }
            if !list, let note = row.subNote {
                Text(note)
                    .font(.system(size: detail ? 12 : 10.5))
                    .foregroundStyle(UsagePalette.textMuted)
                    .padding(.leading, detail ? 132 : 98)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
