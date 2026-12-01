import Foundation
import WidgetKit

// Minimal host executable required to embed AIUsageWidget.appex and trigger timeline reloads.
@main
enum AIUsageHost {
    static func main() {
        WidgetCenter.shared.reloadAllTimelines()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    }
}
