import ActivityKit
import SwiftUI
import WidgetKit

@main
struct NewexplorerTransferActivityBundle: WidgetBundle {
    var body: some Widget {
        TransferActivityWidget()
    }
}

// The Lock Screen banner and the Dynamic Island for a running copy or move.
struct TransferActivityWidget: Widget {
    private static let accent = Color(red: 0.25, green: 0.72, blue: 0.70)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferActivityAttributes.self) { context in
            LockScreenView(state: context.state)
                .padding(16)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.symbol)
                        .font(.title2)
                        .foregroundStyle(Self.accent)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.percentText)
                        .font(.title3.monospacedDigit().weight(.semibold))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Bar(fraction: context.state.fraction, done: context.state.outcome != nil)
                        Text(line(context.state))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.symbol)
                    .foregroundStyle(Self.accent)
            } compactTrailing: {
                Text(context.state.percentText)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Self.accent)
            } minimal: {
                Image(systemName: context.state.symbol)
                    .foregroundStyle(Self.accent)
            }
            .keylineTint(Self.accent)
        }
    }

    private func line(_ state: TransferActivityAttributes.ContentState) -> String {
        if let outcome = state.outcome { return outcome }
        return [state.detail, state.timing].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private struct LockScreenView: View {
        let state: TransferActivityAttributes.ContentState

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: state.symbol)
                        .font(.title2)
                        .foregroundStyle(TransferActivityWidget.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NewExplorer")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.7))
                        Text(state.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(state.percentText)
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                }
                Bar(fraction: state.fraction, done: state.outcome != nil)
                Text(state.outcome ?? [state.detail, state.timing].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
        }
    }

    private struct Bar: View {
        let fraction: Double?
        let done: Bool

        var body: some View {
            if done {
                ProgressView(value: 1).tint(TransferActivityWidget.accent)
            } else if let fraction, fraction.isFinite {
                ProgressView(value: min(max(fraction, 0), 1)).tint(TransferActivityWidget.accent)
            } else {
                ProgressView().progressViewStyle(.linear).tint(TransferActivityWidget.accent)
            }
        }
    }
}
