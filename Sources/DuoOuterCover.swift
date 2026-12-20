import SwiftUI
import AVFoundation

/// A capture session is required by iOS to activate a camera-capture scene
/// accessory. There is no preview, recording, sample-buffer delegate, storage,
/// or transmission. The session is stopped when folded, inactive, or disabled.
private final class CoverCaptureSession: ObservableObject, @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.techrelay.missal.outer-cover")
    private let session = AVCaptureSession()
    private var configured = false

    func start() {
        queue.async { [self] in
            if !configured {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                      let input = try? AVCaptureDeviceInput(device: device) else { return }
                session.beginConfiguration()
                session.sessionPreset = .low
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                if session.canAddInput(input) && session.canAddOutput(output) {
                    session.addInput(input)
                    session.addOutput(output)
                    configured = true
                }
                session.commitConfiguration()
            }
            if configured && !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }
}

@available(iOS 27.1, *)
struct DuoOuterCoverModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("outerCoverEnabled") private var enabled = true
    @StateObject private var capture = CoverCaptureSession()
    @State private var hingeOpen = false

    private var shouldRun: Bool {
        enabled && hingeOpen && horizontalSizeClass == .regular &&
        verticalSizeClass == .regular && scenePhase == .active
    }

    func body(content: Content) -> some View {
        content
            .onHingeChange { _, context in
                hingeOpen = context.hinge.map { $0.status != .closed } ?? false
            }
            .sceneAccessory {
                CameraCaptureAccessory(isEnabled: $enabled) {
                    MissalCoverArtwork(tapToOpen: false)
                        .ignoresSafeArea()
                        .preferredColorScheme(.light)
                }
            }
            .task(id: shouldRun) {
                guard shouldRun else { capture.stop(); return }
                let granted: Bool
                switch AVCaptureDevice.authorizationStatus(for: .video) {
                case .authorized: granted = true
                case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
                default: granted = false
                }
                guard granted, !Task.isCancelled else { return }
                capture.start()
            }
            .onDisappear { capture.stop() }
    }
}

struct MissalCoverArtwork: View {
    let tapToOpen: Bool
    private let gold = Color(red: 0.80, green: 0.63, blue: 0.34)

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(red: 0.30, green: 0.12, blue: 0.10))
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(gold, lineWidth: 2)
                .padding(22)
            VStack(spacing: 25) {
                Image(systemName: "cross").font(.system(size: 45, weight: .ultraLight))
                Text("SUNDAY MISSAL")
                    .font(.system(size: 37, weight: .medium, design: .serif))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text("2026–2027").font(.system(size: 25, design: .serif))
                if tapToOpen {
                    Text("TAP TO OPEN").font(.caption).tracking(2)
                }
            }
            .foregroundStyle(gold)
            .padding(30)
        }
        .background(Color(red: 0.30, green: 0.12, blue: 0.10))
    }
}
