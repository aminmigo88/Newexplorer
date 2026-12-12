import AVFoundation
import SwiftUI
import UIKit

/// What the QR code on NewExplorer Companion's Home page holds:
/// `nxcompanion://pair?v=1&url=https://…&token=…&fp=<64 hex digits>&name=<PC name>`.
/// Scanning it fills in the PC's address, pairing token and certificate fingerprint, so nothing
/// has to be typed and no certificate question is asked.
struct CompanionPairingCode: Equatable {
    let url: String
    let token: String
    /// SHA-256 of the PC's certificate as `AA:BB:…`, the form the app pins.
    let fingerprint: String
    let pcName: String

    init?(scanned text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "nxcompanion", parts.host?.lowercased() == "pair" else { return nil }
        func value(_ key: String) -> String {
            parts.queryItems?.first { $0.name == key }?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let url = value("url")
        guard let target = URL(string: url), target.scheme?.lowercased() == "https",
              let host = target.host, !host.isEmpty else { return nil }
        let token = Self.normalizedToken(value("token"))
        guard !token.isEmpty else { return nil }
        let hex = value("fp").uppercased().filter(\.isHexDigit)
        guard hex.count == 64 else { return nil }
        var pairs: [String] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            pairs.append(String(hex[index..<next]))
            index = next
        }
        self.url = url
        self.token = token
        self.fingerprint = pairs.joined(separator: ":")
        self.pcName = String(value("name").prefix(64))
    }

    /// The token as the PC shows it (`K7JK-8BAZ-577T`), from however it was typed: lowercase,
    /// without dashes or with spaces. A token in another form is only trimmed.
    static func normalizedToken(_ typed: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = trimmed.uppercased().filter { $0 != "-" && $0 != " " }
        guard plain.count == 12, plain.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return trimmed }
        let chars = Array(plain)
        return [chars[0..<4], chars[4..<8], chars[8..<12]].map { String($0) }.joined(separator: "-")
    }
}

/// Connects to the PC from a scanned code and remembers it, as Connect to WebDAV / Companion does
/// with "Remember server" on.
enum CompanionPairing {
    @MainActor
    static func pair(_ code: CompanionPairingCode) async throws -> WebDAVSession {
        let auth = WebDAVAuth.token(code.token)
        let session = try await WebDAVSession.connect(
            url: code.url,
            auth: auth,
            pinnedCertSHA256: code.fingerprint,
            displayName: code.pcName.isEmpty ? nil : code.pcName
        )
        let saved = SavedWebDAVServers.shared
        // An older entry for the same PC address (such as plain HTTP before HTTPS) is replaced.
        let host = URL(string: session.baseURLString)?.host?.lowercased()
        for old in saved.all where old.isCompanion && old.urlString != session.baseURLString
            && URL(string: old.urlString)?.host?.lowercased() == host {
            saved.forget(old)
        }
        saved.remember(SavedWebDAVServer(
            urlString: session.baseURLString,
            authKind: auth.kind,
            username: auth.username,
            displayName: code.pcName.isEmpty ? session.displayName : code.pcName,
            pinnedCertSHA256: code.fingerprint,
            isCompanion: session.capabilities.isCompanion
        ), auth: auth)
        return session
    }
}

/// A full-screen camera sheet that reads the PC's pairing QR code.
struct CompanionQRScanSheet: View {
    let found: (CompanionPairingCode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let problem {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.fill").font(.largeTitle)
                        Text(problem).multilineTextAlignment(.center)
                        if problem == Self.cameraOffText, let settings = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { UIApplication.shared.open(settings) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(32)
                } else {
                    QRCameraView { text in
                        if let code = CompanionPairingCode(scanned: text) {
                            found(code)
                            dismiss()
                            return true
                        }
                        problem = "This QR code isn't from NewExplorer Companion. Scan the code on the Home page of NewExplorer Companion on your PC."
                        return false
                    } failed: { message in
                        problem = message
                    }
                    .ignoresSafeArea()
                    RoundedRectangle(cornerRadius: 24)
                        .strokeBorder(.white.opacity(0.9), lineWidth: 3)
                        .frame(width: 250, height: 250)
                        .allowsHitTesting(false)
                    VStack {
                        Spacer()
                        Text("Point the camera at the QR code on your PC's NewExplorer Companion Home page.")
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(16)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
                            .padding(24)
                    }
                }
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if problem != nil && problem != Self.cameraOffText && problem != Self.noCameraText {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Scan again") { problem = nil }
                    }
                }
            }
            .accessibilityIdentifier("companion-qr-scanner")
        }
    }

    static let cameraOffText = "NewExplorer can't use the camera. Turn on Camera for NewExplorer in Settings to scan the code."
    static let noCameraText = "This device has no camera that can scan the code. Type the address and pairing token instead."
}

/// The camera preview that reports QR codes. `onCode` returns true once a code was accepted,
/// which stops the camera.
private struct QRCameraView: UIViewControllerRepresentable {
    let onCode: (String) -> Bool
    let failed: (String) -> Void

    func makeUIViewController(context: Context) -> QRCameraController {
        let controller = QRCameraController()
        controller.onCode = onCode
        controller.failed = failed
        return controller
    }

    func updateUIViewController(_ controller: QRCameraController, context: Context) {}
}

private final class QRCameraController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Bool)?
    var failed: ((String) -> Void)?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "NewExplorer.QRCamera")
    private var preview: AVCaptureVideoPreviewLayer?
    private var lastRejected: String?
    private var done = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { self.configure() } else { self.failed?(CompanionQRScanSheet.cameraOffText) }
                }
            }
        default:
            failed?(CompanionQRScanSheet.cameraOffText)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let session = session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    private func configure() {
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input) else {
            failed?(CompanionQRScanSheet.noCameraText)
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            failed?(CompanionQRScanSheet.noCameraText)
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = output.availableMetadataObjectTypes.contains(.qr) ? [.qr] : []
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer
        let session = session
        sessionQueue.async { session.startRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !done else { return }
        for object in objects {
            guard let code = object as? AVMetadataMachineReadableCodeObject, code.type == .qr,
                  let text = code.stringValue, text != lastRejected else { continue }
            if onCode?(text) == true {
                done = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                let session = session
                sessionQueue.async { session.stopRunning() }
            } else {
                lastRejected = text
            }
            return
        }
    }
}
