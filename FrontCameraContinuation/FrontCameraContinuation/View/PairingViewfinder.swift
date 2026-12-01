//
//  PairingViewfinder.swift
//  FrontCameraContinuation
//

import SwiftUI
import Transport

/// The pairing screen's QR viewfinder, or a hint when the device can't scan.
struct PairingViewfinder: View {
    let onInvitation: (PairingInvitation) -> Void
    let onOtherCode: () -> Void

    var body: some View {
        if QRScanner.isScannerAvailable {
            QRScanner(onInvitation: onInvitation, onOtherCode: onOtherCode)
                .accessibilityLabel("Camera viewfinder")
        } else {
            ContentUnavailableView(
                "Scanner Unavailable",
                systemImage: "qrcode.viewfinder",
                description: Text("Allow camera access in Settings, or scan the code with the Camera app and tap the Cam2Mac banner.")
            )
            .background(.fill.tertiary)
        }
    }
}
