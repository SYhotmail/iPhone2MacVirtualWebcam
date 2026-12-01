//
//  StreamScreen.swift
//  FrontCameraContinuation
//

import SwiftUI

/// Front-camera preview with Start/Stop streaming to the paired Mac. Mirrors the Android sender's stream screen.
struct StreamScreen: View {
    let viewModel: ContentViewModel
    let mac: PairedMac

    @State private var isConfirmingForget = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                CameraPreview(pipController: viewModel.pipController,
                              frameProvider: viewModel.cameraStreamer)
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .background(.fill.tertiary)
                    .clipShape(.rect(cornerRadius: 16))
                    .accessibilityLabel("Camera preview")

                Text("Mac: \(mac.serviceName)")
                    .font(.headline)

                Text(viewModel.statusLine)
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button(action: viewModel.toggleStreaming) {
                        Text(viewModel.isStreamingRequested ? "Stop" : "Start")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button(action: confirmForget) {
                        Text("Forget Mac")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(OutlinedButtonStyle())
                    .confirmationDialog(
                        "Forget \(mac.serviceName)?",
                        isPresented: $isConfirmingForget,
                        titleVisibility: .visible
                    ) {
                        Button("Forget Mac", role: .destructive, action: viewModel.unpair)
                    } message: {
                        Text("You'll need to scan a new code from the Mac app to stream again.")
                    }
                }
                .controlSize(.large)
                .buttonBorderShape(.capsule)
            }
            .padding(16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear(perform: viewModel.prepareCamera)
    }

    private func confirmForget() {
        isConfirmingForget = true
    }
}
