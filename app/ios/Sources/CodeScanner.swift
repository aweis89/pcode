import AVFoundation
import SwiftUI
import VisionKit

/// The camera, looking for the QR code that Pcode shows on a Mac.
struct CodeScanner: View {
    /// Given each code it sees, until one is taken by returning true.
    let onCode: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var isAllowed: Bool?
    @State private var isWrong = false

    /// Not in the simulator.
    static var isSupported: Bool { DataScannerViewController.isSupported }

    var body: some View {
        NavigationStack {
            Group {
                switch isAllowed {
                case true?:
                    CodeCamera { text in
                        if onCode(text) {
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            return true
                        }
                        isWrong = true
                        return false
                    }
                    .ignoresSafeArea()
                    .overlay(alignment: .bottom) {
                        Text(isWrong
                            ? "That isn't a code from Pcode, or the Pcode on that Mac needs an update."
                            : "On your Mac, open Pcode's Settings, then Phone, and click Show QR Code.")
                            .multilineTextAlignment(.center)
                            .padding()
                            .background(.regularMaterial, in: .rect(cornerRadius: 14))
                            .padding()
                    }
                case false?:
                    ContentUnavailableView {
                        Label("No Camera Access", systemImage: "camera")
                    } description: {
                        Text("Allow it in Settings, or point the Camera app at the code instead.")
                    } actions: {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                case nil: ProgressView()
                }
            }
            .navigationTitle("Scan the Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .task { isAllowed = await AVCaptureDevice.requestAccess(for: .video) }
    }
}

private struct CodeCamera: UIViewControllerRepresentable {
    let onCode: (String) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onCode = onCode
        // Refused before it is on screen; it is updated again once it is.
        if !scanner.isScanning, !context.coordinator.isDone { try? scanner.startScanning() }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (String) -> Bool
        private(set) var isDone = false

        init(onCode: @escaping (String) -> Bool) { self.onCode = onCode }

        func dataScanner(
            _ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]
        ) {
            for case .barcode(let code) in added {
                guard !isDone, let text = code.payloadStringValue else { continue }
                isDone = onCode(text)
                if isDone { scanner.stopScanning() }
            }
        }
    }
}
