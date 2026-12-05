import AVFoundation
import SwiftUI
import VisionKit

struct CodeScannerSheet: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        NavigationStack {
            Group {
                if !DataScannerViewController.isSupported {
                    ContentUnavailableView("This iPhone can't scan codes", systemImage: "camera",
                                           description: Text("Cancel, then use Paste code instead."))
                } else {
                    switch access {
                    case .authorized where DataScannerViewController.isAvailable:
                        Scanner(onCode: onCode)
                            .ignoresSafeArea()
                            .accessibilityLabel("Camera viewfinder. Point it at the code on your Mac.")
                    case .notDetermined:
                        ProgressView()
                            .task {
                                _ = await AVCaptureDevice.requestAccess(for: .video)
                                access = AVCaptureDevice.authorizationStatus(for: .video)
                            }
                    case .denied:
                        ContentUnavailableView {
                            Label("Camera access is off", systemImage: "camera.badge.ellipsis")
                        } description: {
                            Text("Turn it on in Settings, or cancel and paste the code instead.")
                        } actions: {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    default:
                        // Restricted (Screen Time or a profile), or the camera is in use elsewhere.
                        ContentUnavailableView("Camera unavailable", systemImage: "camera",
                                               description: Text("Cancel, then use Paste code instead."))
                    }
                }
            }
            .navigationTitle("Scan the code on your Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            access = AVCaptureDevice.authorizationStatus(for: .video)
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
        if !controller.isScanning { try? controller.startScanning() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var found = false

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in items {
                guard !found, let text = barcode.payloadStringValue, text.hasPrefix("healthpane://pair/") else { continue }
                found = true
                scanner.stopScanning()
                onCode(text)
            }
        }
    }
}
