//
//  OutlinedButtonStyle.swift
//  FrontCameraContinuation
//

import SwiftUI

/// A capsule button with a tinted outline, sized to match `.borderedProminent` at `.large`.
struct OutlinedButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.tint)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .overlay {
                Capsule().strokeBorder(.tint, lineWidth: 1)
            }
            .contentShape(.capsule)
            .opacity(configuration.isPressed ? 0.6 : (isEnabled ? 1 : 0.4))
    }
}
