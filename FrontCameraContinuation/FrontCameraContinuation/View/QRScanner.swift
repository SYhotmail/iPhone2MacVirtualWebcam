//
//  QRScanner.swift
//  FrontCameraContinuation
//

import SwiftUI
import Transport
import Vision
import VisionKit
import os

/// Camera viewfinder that reports the first valid Cam2Mac pairing code it sees.
struct QRScanner: UIViewControllerRepresentable {
    let onInvitation: (PairingInvitation) -> Void
    /// Called when a QR code that isn't a Cam2Mac pairing code comes into view.
    let onOtherCode: () -> Void

    static var isScannerAvailable: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {
        context.coordinator.onInvitation = onInvitation
        context.coordinator.onOtherCode = onOtherCode
        guard !uiViewController.isScanning else { return }
        // Scanning can only start once the scanner is on screen.
        DispatchQueue.main.async {
            do {
                try uiViewController.startScanning()
            } catch {
                pairingLogger.error("QR scanner failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onInvitation: onInvitation, onOtherCode: onOtherCode)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onInvitation: (PairingInvitation) -> Void
        var onOtherCode: () -> Void
        private var didFind = false

        init(onInvitation: @escaping (PairingInvitation) -> Void, onOtherCode: @escaping () -> Void) {
            self.onInvitation = onInvitation
            self.onOtherCode = onOtherCode
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !didFind else { return }
            var sawOtherCode = false
            for case let .barcode(barcode) in addedItems {
                guard let value = barcode.payloadStringValue else {
                    continue
                }
                guard let url = URL(string: value), let invitation = PairingInvitation(url: url) else {
                    sawOtherCode = true
                    continue
                }
                didFind = true
                pairingLogger.info("Scanned pairing code for \(invitation.serviceName, privacy: .public)")
                onInvitation(invitation)
                return
            }
            if sawOtherCode {
                onOtherCode()
            }
        }
    }
}
