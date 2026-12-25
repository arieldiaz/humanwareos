import HumanwareKit
import HumanwareShared
import SwiftUI
#if os(iOS)
import VisionKit
#endif

/// The Private network row of Settings: whether this phone is paired with the
/// private network, and with what name and host. It opens `PrivateNetworkView`.
struct PrivateNetworkLink: View {
    let center: CaptureCenter

    var body: some View {
        let state = PrivateNetworkState(center.pairedDevice)
        NavigationLink {
            PrivateNetworkView(center: center)
        } label: {
            LabeledContent {
                Text(state.summary)
            } label: {
                Text("Private network")
                if case .paired = state { Text(state.detail) }
            }
        }
    }
}

/// Pairs this phone with the private network by scanning the code on the
/// Devices page, or forgets the pairing. The pairing is only kept and shown
/// here: no capture uses it yet.
struct PrivateNetworkView: View {
    @Bindable var center: CaptureCenter
    @State private var scanning = false
    @State private var pasted = ""
    @State private var proposal: PairingProposal?
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        Form {
            if let paired = center.pairedDevice {
                Section {
                    LabeledContent("Name", value: paired.name)
                    LabeledContent("Private network", value: paired.pairedWith)
                    Button("Forget pairing", role: .destructive, action: forget)
                } footer: {
                    Text(PrivateNetworkState.forgetNote)
                }
            } else {
                Section {
                    Text("On the Devices page of your private network, choose Add a phone or tablet. Then tap Pair here and scan the code it shows.")
                    if scanning {
                        #if os(iOS)
                        CodeScanner(found: read).frame(height: 260).clipShape(RoundedRectangle(cornerRadius: 12))
                        #endif
                        Button("Stop scanning") { scanning = false }
                    } else if Self.canScan {
                        Button("Pair") { problem = nil; scanning = true }.disabled(working)
                    }
                    TextField(Self.canScan ? "Or paste the link" : "Paste the link", text: $pasted, axis: .vertical).lineLimit(1...3)
                    Button("Use pasted link") { read(pasted) }.disabled(pasted.isEmpty || working)
                }
            }
            if working { Section { ProgressView("Pairing…") } }
            if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
        }
        .navigationTitle("Private network")
        .alert(proposal?.title ?? "", isPresented: Binding(get: { proposal != nil }, set: { if !$0 { proposal = nil } }), presenting: proposal) { proposal in
            Button("Cancel", role: .cancel) {}
            Button("Pair") { pair(proposal) }
        } message: { proposal in
            Text(proposal.message)
        }
    }

    static var canScan: Bool {
        #if os(iOS)
        DataScannerViewController.isSupported
        #else
        false
        #endif
    }

    /// A scanned or pasted link: checked for this build's private host, then put to the owner. Nothing is sent until they confirm.
    private func read(_ text: String) {
        scanning = false
        do {
            proposal = try center.pairingProposal(for: text)
            problem = nil
        } catch {
            problem = center.pairingSentence(for: error)
        }
    }

    private func pair(_ proposal: PairingProposal) {
        working = true
        Task {
            defer { working = false }
            do {
                try await center.pair(proposal)
                pasted = ""
                problem = nil
            } catch {
                problem = center.pairingSentence(for: error)
            }
        }
    }

    private func forget() {
        do {
            try center.forgetPairing()
            problem = nil
        } catch {
            problem = "This phone could not remove the pairing."
        }
    }
}
