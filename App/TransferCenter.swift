import SwiftUI
import UIKit
import OSLog

// Reference-counted idle-timer keeper so long transfers, speed tests, scans and archive work don't dim or lock the phone.
@MainActor
final class ScreenWakeLock: ObservableObject {
    static let shared = ScreenWakeLock()
    nonisolated static let enabledKey = "keepScreenAwake.v1"

    private let defaults: UserDefaults
    private let applyIdleTimer: (Bool) -> Void
    private var tokens = Set<UUID>()

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Self.enabledKey)
            sync()
        }
    }

    var isKeepingAwake: Bool { enabled && !tokens.isEmpty }
    var activeCount: Int { tokens.count }

    init(defaults: UserDefaults = .standard,
         applyIdleTimer: ((Bool) -> Void)? = nil) {
        self.defaults = defaults
        self.applyIdleTimer = applyIdleTimer ?? { UIApplication.shared.isIdleTimerDisabled = $0 }
        if defaults.object(forKey: Self.enabledKey) == nil {
            self.enabled = true
        } else {
            self.enabled = defaults.bool(forKey: Self.enabledKey)
        }
    }

    @discardableResult
    func acquire() -> UUID {
        let token = UUID()
        tokens.insert(token)
        sync()
        return token
    }

    func release(_ token: UUID) {
        guard tokens.remove(token) != nil else { return }
        sync()
    }

    private func sync() {
        applyIdleTimer(isKeepingAwake)
    }
}

// Rolling, monotonic byte-rate measurement. A pause or stalled callback invalidates the ETA.
struct TransferRate {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var lastAdvance: TimeInterval?
    private var lastBytes: Int64 = 0
    private var started: TimeInterval?
    private(set) var bytesPerSecond: Double?
    private(set) var stalled = false

    mutating func reset(bytes: Int64, now: TimeInterval) {
        samples = [(now, bytes)]
        lastBytes = bytes
        lastAdvance = nil
        started = now
        bytesPerSecond = nil
        stalled = false
    }

    mutating func observe(bytes: Int64, now: TimeInterval) {
        if started == nil || bytes < lastBytes || now < (samples.last?.time ?? now) {
            reset(bytes: bytes, now: now)
            return
        }
        if bytes > lastBytes {
            if stalled {
                reset(bytes: bytes, now: now)
                return
            }
            lastAdvance = now
        }
        lastBytes = bytes
        if now - (lastAdvance ?? started ?? now) >= 3 {
            stalled = true
            bytesPerSecond = nil
            samples = [(now, bytes)]
            return
        }
        stalled = false
        samples.append((now, bytes))
        // Keep a short rolling window, plus the sample immediately before its boundary.
        while samples.count > 2 && samples[1].time <= now - 5 { samples.removeFirst() }
        guard let first = samples.first, now - first.time >= 0.75, bytes > first.bytes else {
            bytesPerSecond = nil
            return
        }
        bytesPerSecond = Double(bytes - first.bytes) / (now - first.time)
    }

    func remaining(bytes: Int64, total: Int64?) -> TimeInterval? {
        guard let total, total > bytes, let rate = bytesPerSecond, rate.isFinite, rate > 0 else { return nil }
        return Double(total - bytes) / rate
    }

    static func speedText(_ rate: Double) -> String {
        String(format: "%.2f MB/s", rate / 1_000_000)
    }

    static func etaText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 365 * 24 * 3600 else { return "ETA unavailable" }
        let n = Int(ceil(seconds))
        if n >= 3600 { return String(format: "%d h %02d min", n / 3600, (n % 3600) / 60) }
        if n >= 60 { return String(format: "%d min %02d s", n / 60, n % 60) }
        return "\(n) s"
    }
}

// Runs a copy or move in the background: progress, Cancel, and the question asked when a name already exists.
// Coalesce meter updates instead of allowing slow telemetry requests to queue up.
// Never let a disconnected desktop interrupt or delay a file transfer.
@MainActor
private final class CompanionProgressReporter {
    private let id = UUID().uuidString
    private let peers: [(WebDAVSession, String)]
    private var pending: [URLQueryItem]?
    private var sending = false
    private var lastSent: TimeInterval = 0

    init(origin: Location, homes: [String: Location], destination: Location) {
        var found: [(WebDAVSession, String)] = []
        func add(_ location: Location, direction: String) {
            guard case let .webdav(session, _) = location, session.supportsTransferStatus else { return }
            if let i = found.firstIndex(where: { $0.0 === session }) {
                if found[i].1 != direction { found[i].1 = "PC to PC" }
            } else { found.append((session, direction)) }
        }
        add(destination, direction: "iPhone to PC")
        add(origin, direction: "PC to iPhone")
        for home in homes.values { add(home, direction: "PC to iPhone") }
        peers = found
    }

    func submit(name: String, index: Int, count: Int, bytes: Int64, total: Int64?, speed: Double?, state: String, force: Bool = false) {
        guard !peers.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSent >= 0.6 else { return }
        lastSent = now
        let values: [(String, String)] = [
            ("id", id), ("name", String(name.prefix(512))), ("index", String(index)), ("count", String(count)),
            ("bytes", String(max(0, bytes))), ("total", total.map { String(max(0, $0)) } ?? ""),
            ("speed", String(max(0, min(speed ?? 0, 1e12)))), ("state", state)
        ]
        pending = values.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard !sending else { return }
        sending = true
        Task {
            while let next = pending {
                pending = nil
                let targets = peers
                await withTaskGroup(of: Void.self) { group in
                    for (session, direction) in targets {
                        let query = next + [URLQueryItem(name: "direction", value: direction)]
                        group.addTask { await session.publishTransferStatus(query) }
                    }
                }
            }
            sending = false
        }
    }
}

@MainActor
final class TransferCenter: ObservableObject {
    private let logger = Logger(subsystem: "NewExplorer", category: "Transfer")
    enum CancelOrigin: String { case user, system }
    struct Prompt: Identifiable {
        let id = UUID()
        let name: String
        let place: String
        let more: Bool
    }
    struct Report {
        // Items handled (done or skipped) before the transfer ended; the rest weren't finished.
        var finished = 0
        var done = 0
        var skipped = 0
        var cancelled = false
        var stopped = false
        var failure: String?
        var bytes: Int64 = 0
        var elapsed: TimeInterval = 0

        var averageBytesPerSecond: Double? {
            guard bytes > 0, elapsed >= 0.25 else { return nil }
            return Double(bytes) / elapsed
        }
    }
    @Published private(set) var running = false
    @Published private(set) var title = ""
    @Published private(set) var detail = ""
    @Published private(set) var fraction: Double?
    @Published private(set) var timing = ""
    @Published private(set) var prompt: Prompt? { didSet { asking = prompt != nil } }
    // Drives the question. Closing it without a choice stops; a tapped choice clears the prompt first,
    // so the check below finds nothing left to answer.
    @Published var asking = false {
        didSet {
            guard !asking, let id = prompt?.id else { return }
            Task { [weak self] in
                if let self, self.prompt?.id == id { self.choose(.stop, forAll: false) }
            }
        }
    }
    private var answer: CheckedContinuation<ConflictChoice, Never>?
    private var always: ConflictChoice?
    private var meter = TransferMeter()
    private var promptStartedAt: TimeInterval?
    private var pausedDuration: TimeInterval = 0

    struct Waiting: Identifiable {
        let id = UUID()
        let title: String
        let begin: () -> Void
        let removed: () -> Void
    }
    @Published private(set) var waiting: [Waiting] = []
    private var idleActions: [@MainActor () -> Void] = []

    /// Defer temporary source cleanup until the active transfer and its queue drain.
    func whenIdle(_ action: @escaping @MainActor () -> Void) {
        if running || !waiting.isEmpty { idleActions.append(action) }
        else { action() }
    }
    func removeWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let job = waiting.remove(at: index)
        job.removed()
    }

    private var items: [Entry] = []
    private var position = 0
    private var total: Int64?
    private var rate = TransferRate()
    private var verb = ""
    private var companionProgress: CompanionProgressReporter?

    // homes gives the folder of items found by a search inside subfolders; other items come from origin.
    func start(_ items: [Entry], from origin: Location, homes: [String: Location] = [:], to destination: Location, move: Bool,
               finished: @escaping @MainActor (Report) -> Void) {
        guard !items.isEmpty else { return }
        if running {
            let title = (move ? "Move " : "Copy ") + items[0].name + " → " + destination.title
            waiting.append(Waiting(title: title, begin: { [weak self] in
                self?.start(items, from: origin, homes: homes, to: destination, move: move, finished: finished)
            }, removed: {
                var report = Report()
                report.cancelled = true
                finished(report)
            }))
            return
        }
        running = true
        let wakeToken = ScreenWakeLock.shared.acquire()
        always = nil
        promptStartedAt = nil
        pausedDuration = 0
        meter = TransferMeter()
        self.items = items
        position = 0
        total = nil
        verb = move ? "Moving" : "Copying"
        title = "\(verb)…"
        detail = ""
        fraction = nil
        timing = "Calculating size…"
        rate = TransferRate()
        let meter = self.meter
        companionProgress = CompanionProgressReporter(origin: origin, homes: homes, destination: destination)
        companionProgress?.submit(name: items[0].name, index: 1, count: items.count, bytes: 0, total: nil, speed: nil, state: "preparing", force: true)
        // Keeps going outside the app; Stop in the system's progress view cancels like the Cancel button.
        BackgroundTransfer.shared.begin(title: title) { [weak self] in self?.cancel(origin: .system) }
        TransferLiveActivity.shared.begin(verb: verb, title: items.count == 1 ? "\(verb) \(items[0].name)" : "\(verb) \(items.count) items")
        Task {
            defer { ScreenWakeLock.shared.release(wakeToken) }
            var report = Report()
            var sizes: [Int64?] = []
            for item in items {
                if meter.isCancelled { break }
                sizes.append(await Transfer.plannedBytes([item], from: homes[item.id] ?? origin, meter: meter))
            }
            if sizes.count == items.count && sizes.allSatisfy({ $0 != nil }) {
                total = sizes.compactMap { $0 }.reduce(0, +)
            }
            let startedAt = ProcessInfo.processInfo.systemUptime
            rate.reset(bytes: meter.bytes, now: startedAt)
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.showProgress()
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            for (index, item) in items.enumerated() {
                if meter.isCancelled { report.cancelled = true; break }
                let before = meter.bytes
                position = index
                showProgress()
                let more = index < items.count - 1
                let place = destination.title
                let hooks = TransferHooks(meter: meter, resolve: { [weak self] name in
                    await self?.ask(name, place: place, more: more) ?? .stop
                })
                do {
                    if try await Transfer.run(item, from: homes[item.id] ?? origin, to: destination, move: move, hooks: hooks) { report.done += 1 }
                    else { report.skipped += 1 }
                    report.finished = index + 1
                    // Skipped items and metadata-only moves do not contribute transferred bytes.
                    // Remove their untransferred planned bytes from the remaining work.
                    if let planned = sizes[index], let known = total {
                        total = max(meter.bytes, known - planned + (meter.bytes - before))
                    }
                } catch is TransferStopped {
                    if meter.isCancelled { report.cancelled = true }
                    else { report.stopped = true }
                    break
                } catch {
                    if meter.isCancelled || error is CancellationError { report.cancelled = true }
                    else { report.failure = error.localizedDescription }
                    break
                }
                // A successful final item is already committed; a late Stop must not relabel it.
                if meter.isCancelled && report.finished < items.count {
                    report.cancelled = true
                    break
                }
            }
            ticker.cancel()
            endPromptPause()
            report.bytes = meter.transferredBytes
            report.elapsed = max(ProcessInfo.processInfo.systemUptime - startedAt - pausedDuration, 0)
            prompt = nil
            let terminal = report.cancelled || report.stopped ? "cancelled" : report.failure == nil ? "done" : "failed"
            companionProgress?.submit(name: items[min(position, items.count - 1)].name, index: position + 1, count: items.count, bytes: meter.bytes, total: total, speed: nil, state: terminal, force: true)
            companionProgress = nil
            running = false
            timing = ""
            finished(report)
            if !running && !waiting.isEmpty { waiting.removeFirst().begin() }
            if !running {
                BackgroundTransfer.shared.end(success: report.failure == nil && !report.cancelled && !report.stopped)
                TransferLiveActivity.shared.end(title: items.count == 1 ? items[0].name : "\(items.count) items",
                                                outcome: TransferLiveActivity.outcome(cancelled: report.cancelled || report.stopped,
                                                                                      failed: report.failure != nil))
                let actions = idleActions
                idleActions.removeAll()
                actions.forEach { $0() }
            }
        }
    }

    func cancel(origin: CancelOrigin = .user) {
        guard running else { return }
        logger.notice("Cancellation requested: \(origin.rawValue, privacy: .public)")
        if origin == .system {
            // Do not immediately start more background work after the OS stopped this job.
            let pending = waiting
            waiting.removeAll()
            for job in pending { job.removed() }
        }
        meter.cancel()
        choose(.stop, forAll: false)
    }

    func choose(_ choice: ConflictChoice, forAll: Bool) {
        if forAll { always = choice }
        endPromptPause()
        prompt = nil
        rate.reset(bytes: meter.bytes, now: ProcessInfo.processInfo.systemUptime)
        let waiting = answer
        answer = nil
        waiting?.resume(returning: choice)
    }

    private func endPromptPause() {
        if let pausedAt = promptStartedAt {
            pausedDuration += max(ProcessInfo.processInfo.systemUptime - pausedAt, 0)
            promptStartedAt = nil
        }
    }

    private func ask(_ name: String, place: String, more: Bool) async -> ConflictChoice {
        if let always { return always }
        if meter.isCancelled { return .stop }
        return await withCheckedContinuation { continuation in
            answer = continuation
            promptStartedAt = ProcessInfo.processInfo.systemUptime
            prompt = Prompt(name: name, place: place, more: more)
        }
    }

    private func showProgress() {
        guard running, !items.isEmpty else { return }
        let name = items[min(position, items.count - 1)].name
        title = items.count == 1 ? "\(verb) \(name)" : "\(verb) \(position + 1) of \(items.count) · \(name)"
        let bytes = meter.bytes
        let now = ProcessInfo.processInfo.systemUptime
        if prompt != nil {
            rate.reset(bytes: bytes, now: now)
            timing = "Waiting for your choice"
        } else if meter.isCancelled {
            timing = "Cancelling…"
        } else {
            rate.observe(bytes: bytes, now: now)
            if let total, total > 0, bytes >= total {
                timing = "Finishing…"
            } else if rate.stalled {
                timing = "Waiting for data…"
            } else if let speed = rate.bytesPerSecond {
                timing = TransferRate.speedText(speed)
                if let eta = rate.remaining(bytes: bytes, total: total) {
                    timing += " · " + TransferRate.etaText(eta) + " remaining"
                }
            } else {
                timing = "Measuring speed…"
            }
        }
        let size = { (value: Int64) in ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
        if let total, total > 0 {
            let part = min(Double(bytes) / Double(total), 1)
            fraction = part
            detail = "\(size(min(bytes, total))) of \(size(total)) · \(Int(part * 100))%"
        } else {
            fraction = items.count > 1 ? Double(position) / Double(items.count) : nil
            detail = bytes > 0 ? size(bytes) : ""
        }
        companionProgress?.submit(name: name, index: position + 1, count: items.count, bytes: bytes, total: total, speed: rate.bytesPerSecond, state: prompt != nil ? "paused" : "copying")
        BackgroundTransfer.shared.update(title: title, subtitle: [detail, timing].filter { !$0.isEmpty }.joined(separator: " · "),
                                         fraction: fraction)
        TransferLiveActivity.shared.update(title: title, detail: detail, timing: timing, fraction: fraction)
    }
}

// The bar under the panes while a transfer runs.
struct TransferBar: View {
    @ObservedObject var center: TransferCenter
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(center.title).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !center.waiting.isEmpty {
                    Menu("Queued (\(center.waiting.count))") {
                        ForEach(center.waiting) { job in
                            Button("Remove " + job.title, role: .destructive) { center.removeWaiting(job.id) }
                        }
                    }
                }
                Button("Cancel", role: .destructive) { center.cancel() }.accessibilityIdentifier("transfer-cancel")
            }
            if let fraction = center.fraction {
                ProgressView(value: fraction).animation(.linear(duration: 0.25), value: fraction)
            } else { ProgressView().progressViewStyle(.linear) }
            if !center.detail.isEmpty { Text(center.detail).foregroundStyle(.secondary).monospacedDigit() }
            if !center.timing.isEmpty {
                Text(center.timing).foregroundStyle(.secondary).monospacedDigit()
                    .accessibilityIdentifier("transfer-timing")
            }
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .seaglassSurface()
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer-bar")
    }
}

// Asks once per name that already exists; the "all" choices answer the rest of the transfer.
struct ConflictQuestion: ViewModifier {
    @ObservedObject var center: TransferCenter
    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Name already exists",
            isPresented: $center.asking,
            titleVisibility: .visible, presenting: center.prompt
        ) { prompt in
            Button("Replace") { center.choose(.replace, forAll: false) }
            Button("Keep both") { center.choose(.keepBoth, forAll: false) }
            Button("Skip") { center.choose(.skip, forAll: false) }
            if prompt.more {
                Button("Replace all") { center.choose(.replace, forAll: true) }
                Button("Keep both for all") { center.choose(.keepBoth, forAll: true) }
                Button("Skip all") { center.choose(.skip, forAll: true) }
            }
            Button("Stop", role: .cancel) { center.choose(.stop, forAll: false) }
        } message: { prompt in
            Text("“\(prompt.name)” already exists in \(prompt.place). Replace overwrites it; Keep both adds a number to the new copy.")
        }
    }
}

extension View {
    func conflictQuestion(_ center: TransferCenter) -> some View { modifier(ConflictQuestion(center: center)) }
}
