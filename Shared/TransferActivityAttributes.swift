import ActivityKit
import Foundation

// What the Lock Screen and the Dynamic Island show while a copy or move runs.
// The app and the NewexplorerTransferActivity widget extension both compile this file.
struct TransferActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var detail: String
        var timing: String
        /// 0...1, or nil while the size isn't known yet.
        var fraction: Double?
        /// Set once the transfer ended: "Done", "Cancelled" or "Failed".
        var outcome: String?

        /// The percent shown in the compact Dynamic Island, or "…" while the size isn't known.
        var percentText: String {
            if let outcome { return outcome == "Done" ? "100%" : "–" }
            guard let fraction, fraction.isFinite else { return "…" }
            return "\(Int((min(max(fraction, 0), 1) * 100).rounded(.down)))%"
        }

        /// SF Symbol for the state: a moving arrow while it runs, then the outcome.
        var symbol: String {
            switch outcome {
            case "Done": return "checkmark.circle.fill"
            case "Cancelled": return "xmark.circle.fill"
            case "Failed": return "exclamationmark.triangle.fill"
            default: return "arrow.left.arrow.right.circle.fill"
            }
        }
    }

    /// "Copying" or "Moving".
    var verb: String
}
