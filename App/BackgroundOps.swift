import SwiftUI

// Runs long local operations (Extract, Create ZIP, Storage Review scan, OpenSCAD export)
// without blocking both panes, with a Cancel button and automatic ScreenWakeLock.
@MainActor
final class BackgroundOpCenter: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var title = ""
    @Published private(set) var cancelling = false

    private var activeTask: Task<Void, Never>?
    private var cancelAction: (() -> Void)?

    func start(title: String,
               onCancel: @escaping () -> Void = {},
               work: @escaping () async throws -> Void,
               onSuccess: @escaping @MainActor () -> Void = {},
               onFailure: @escaping @MainActor (String) -> Void = { _ in }) {
        guard !running else {
            onFailure("Wait for “\(self.title)” to finish or cancel it first.")
            return
        }
        self.title = title
        self.running = true
        self.cancelling = false
        self.cancelAction = onCancel
        let wake = ScreenWakeLock.shared.acquire()
        activeTask = Task { [weak self] in
            defer {
                ScreenWakeLock.shared.release(wake)
                if let self {
                    self.running = false
                    self.cancelling = false
                    self.title = ""
                    self.cancelAction = nil
                    self.activeTask = nil
                }
            }
            do {
                try await work()
                guard !Task.isCancelled else { return }
                onSuccess()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    onFailure(error.localizedDescription)
                }
            }
        }
    }

    func cancel() {
        guard running, !cancelling else { return }
        cancelling = true
        cancelAction?()
        activeTask?.cancel()
    }
}

struct BackgroundOpBar: View {
    @ObservedObject var center: BackgroundOpCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(center.cancelling ? "Cancelling \(center.title)…" : center.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Cancel", role: .destructive) { center.cancel() }
                    .disabled(center.cancelling)
                    .accessibilityIdentifier("background-op-cancel")
            }
            ProgressView().progressViewStyle(.linear)
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .seaglassSurface()
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("background-op-bar")
    }
}
