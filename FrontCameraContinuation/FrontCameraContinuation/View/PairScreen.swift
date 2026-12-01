//
//  PairScreen.swift
//  FrontCameraContinuation
//

import SwiftUI
import Transport
import os

let pairingLogger = Logger(subsystem: "by.sy.FrontCameraContinuation", category: "pairing")

/// Scans the pairing QR code the Mac app shows. Mirrors the Android sender's pairing screen.
struct PairScreen: View {
    /// Why the Mac refused the last pairing attempt, if it did.
    let rejectionReason: String?
    let onInvitation: (PairingInvitation) -> Void

    @State private var scannedOtherCode = false

    private var message: String {
        if scannedOtherCode {
            return "That is not a Cam2Mac pairing code."
        }
        return rejectionReason ?? "Point the camera at the pairing code in the Cam2Mac app on your Mac."
    }

    var body: some View {
        // Centered like the Android screen; scrolls only when large text doesn't fit.
        ViewThatFits(in: .vertical) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ScrollView {
                content
            }
        }
    }

    private var content: some View {
        VStack(spacing: 16) {
            Text("Pair with your Mac")
                .font(.title2)
                .accessibilityAddTraits(.isHeader)

            PairingViewfinder(onInvitation: onInvitation, onOtherCode: showOtherCodeMessage)
                .aspectRatio(3 / 4, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 16))

            Text(message)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }

    private func showOtherCodeMessage() {
        scannedOtherCode = true
    }
}

#Preview {
    PairScreen(rejectionReason: nil, onInvitation: { _ in })
}
