import SwiftUI
import Transport

/// Shows the pairing screen until a Mac is paired, then the stream screen.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    let viewModel: ContentViewModel

    var body: some View {
        Group {
            if let mac = viewModel.streamingMac {
                StreamScreen(viewModel: viewModel, mac: mac)
            } else {
                PairScreen(rejectionReason: viewModel.rejectionReason,
                           onInvitation: viewModel.confirmPairing)
                    .onAppear(perform: viewModel.releaseCamera)
            }
        }
        .alert(
            "Pair with \(viewModel.invitationToConfirm?.serviceName ?? "Mac")?",
            isPresented: Binding(
                get: { viewModel.invitationToConfirm != nil },
                set: { if !$0 { viewModel.cancelPairingConfirmation() } }
            ),
            presenting: viewModel.invitationToConfirm
        ) { invitation in
            Button("Pair") {
                viewModel.confirmPairing(invitation)
            }
            Button("Cancel", role: .cancel, action: viewModel.cancelPairingConfirmation)
        } message: { _ in
            Text("This iPhone will send its camera feed to this Mac. Only pair with a Mac you own.")
        }
        .onOpenURL(perform: viewModel.handlePairingURL)
        .onChange(of: scenePhase) { _, newValue in
            viewModel.handleScenePhase(newValue)
        }
        .onAppear(perform: viewModel.checkAutoStart)
    }
}

#Preview {
    ContentView(viewModel: try! ContentViewModel())
}
