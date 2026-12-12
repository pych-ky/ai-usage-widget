// Display usage accounts and handle background widget reloads.
import SwiftUI
import WidgetKit

@main
enum AIUsageHost {
    // Choose between a background timeline reload and the dashboard.
    @MainActor static func main() {
        // Scheduled collection must never open a window or take focus.
        if CommandLine.arguments.contains("--reload-widget") {
            WidgetCenter.shared.reloadAllTimelines()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            return
        }
        AIUsageApp.main()
    }
}

private struct AIUsageApp: App {
    var body: some Scene {
        Window("AI利用枠", id: "usage") {
            UsageDashboard()
        }
        .defaultSize(width: 620, height: 720)
    }
}

@MainActor
final class DashboardModel: ObservableObject {
    @Published var snapshot = UsageLoader.load()
    @Published var refreshing = false
    @Published var failure: String?
    @Published var filter = AccountFilter.all

    // Run the collector and reload the dashboard snapshot.
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        failure = nil
        failure = await collectUsage(in: UsageLoader.defaultDataDirectory())
        snapshot = UsageLoader.load()
        refreshing = false
    }
}

struct UsageDashboard: View {
    @StateObject private var model = DashboardModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .font(.system(size: 30))
                    .foregroundStyle(UsagePalette.teal)
                VStack(alignment: .leading, spacing: 3) {
                    Text("AI利用枠")
                        .font(.title2.bold())
                    if !model.snapshot.updatedText.isEmpty {
                        Text(model.snapshot.updatedText)
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(UsagePalette.textMuted)
                    }
                }
                Spacer()
                if model.refreshing {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label(model.refreshing ? "更新中" : "今すぐ更新", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r")
                .disabled(model.refreshing)
                .controlSize(.large)
            }
            .padding(20)

            if let failure = model.failure {
                Text(failure)
                    .foregroundStyle(UsagePalette.amber)
                    .padding([.horizontal, .bottom])
            }
            if let notice = model.snapshot.notice {
                Text(notice)
                    .foregroundStyle(UsagePalette.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                accountList
            }
        }
        .frame(minWidth: 540, minHeight: 360)
        .foregroundStyle(UsagePalette.textPrimary)
        .background(UsagePalette.canvas)
        .preferredColorScheme(.dark)
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { now in
            model.snapshot = UsageLoader.load(now: now)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.snapshot = UsageLoader.load()
        }
    }

    private var accountList: some View {
        let cards = model.snapshot.cards
        let accounts = cards.filter(model.filter.includes)
        return VStack(spacing: 14) {
            Picker("表示するアカウント", selection: $model.filter) {
                ForEach(AccountFilter.allCases, id: \.self) { option in
                    Text("\(option.rawValue)  \(cards.filter(option.includes).count)")
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)

            ScrollView {
                VStack(spacing: 10) {
                    if accounts.isEmpty {
                        Text("該当するアカウントはありません")
                            .foregroundStyle(UsagePalette.textSecondary)
                            .padding(.top, 32)
                    }
                    ForEach(accounts) { card in
                        AccountCardView(card: card, style: .detail)
                    }
                }
                .padding(.horizontal, 20)
            }
            .id(model.filter)
            UsageLegendView()
                .padding(.bottom, 14)
        }
    }
}

enum AccountFilter: String, CaseIterable {
    case all = "すべて"
    case low = "残り50%未満"
    case pending = "更新待ち・取得失敗"

    // Match an account against the selected display filter.
    func includes(_ card: AccountCardModel) -> Bool {
        switch self {
        case .all: return true
        case .low: return card.rows.contains { $0.barKind == .low }
        case .pending: return card.errorMessage != nil || card.rows.contains { $0.barKind == .stale }
        }
    }
}

// Use the installed collector's batch lock when a scheduled run is already in progress.
func collectUsage(in directory: URL) async -> String? {
    let script = directory.appendingPathComponent("collect.py")
    let config = directory.appendingPathComponent("config.json")
    guard FileManager.default.isReadableFile(atPath: script.path),
          FileManager.default.isReadableFile(atPath: config.path) else {
        return "収集用の collect.py と config.json をインストールしてください。"
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["AI_USAGE_DATA_DIR=\(directory.path)", "python3", script.path, "--config", config.path, "--wait"]
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    return await withCheckedContinuation { continuation in
        process.terminationHandler = { task in
            continuation.resume(returning: task.terminationStatus == 0 ? nil : "更新できませんでした。Python 3 と設定を確認してください。")
        }
        do {
            try process.run()
        } catch {
            continuation.resume(returning: "収集を開始できませんでした。")
        }
    }
}
