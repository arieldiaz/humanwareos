import HumanwareKit
import HumanwareShared
import SwiftUI
#if os(iOS)
import VisionKit
#endif

/// Gives this device its own capture credential by scanning the code shown on
/// the private domain, and shows which credential it holds. PROVISIONAL: it
/// follows the per-device credential proposal and changes with it.
public struct EnrollmentView: View {
    @Bindable var center: CaptureCenter
    @State private var pasted = ""
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    public init(center: CaptureCenter) { self.center = center }

    public var body: some View {
        NavigationStack {
            Form {
                if let device = center.enrolledDevice {
                    Section("This device") {
                        LabeledContent("Credential", value: device)
                        Button("Remove from this device", role: .destructive) {
                            do { try center.unenroll() } catch { problem = "The credential could not be removed." }
                        }
                    }
                }
                Section(center.enrolledDevice == nil ? "Enroll" : "Replace") {
                    Text("Open the enrollment page on the private domain and scan the code it shows.")
                    #if os(iOS)
                    if DataScannerViewController.isSupported {
                        CodeScanner { enroll($0) }.frame(height: 260).clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    #endif
                    TextField("Or paste the code", text: $pasted, axis: .vertical).lineLimit(1...3)
                    Button("Use pasted code") { enroll(pasted) }.disabled(pasted.isEmpty)
                }
                if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
            }
            .navigationTitle("Device")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func enroll(_ code: String) {
        do {
            try center.enroll(code: code)
            pasted = ""
            problem = nil
            dismiss()
        } catch EnrollmentPayload.Failure.wrongHost {
            problem = "That code is for a different capture address."
        } catch is EnrollmentPayload.Failure {
            problem = "That is not an enrollment code."
        } catch {
            problem = "The credential could not be saved."
        }
    }
}

#if os(iOS)
/// A live QR scanner that reports the first code it reads.
struct CodeScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var reported = false
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !reported, case .barcode(let code)? = items.first, let text = code.payloadStringValue else { return }
            reported = true
            scanner.stopScanning()
            found(text)
        }
    }
}
#endif
