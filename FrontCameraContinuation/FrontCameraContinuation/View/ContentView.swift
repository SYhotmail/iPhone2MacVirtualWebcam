import SwiftUI
import Transport

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var viewModel: ContentViewModel
    @FocusState private var focusedField: Field?
    @State private var isConfirmingUnpair = false
    @Namespace private var namespace
    let previewId = "preview"
    
    private enum Field {
        case host
        case port
    }

    private var palette: ViewPalette {
        ViewPalette(colorScheme: colorScheme)
    }

    var body: some View {
        ZStack {
            backgroundGradient
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 20) {
                    headerSection
                    if viewModel.isPreviewVisible {
                        previewSection
                            .matchedTransitionSource(id: previewId, in: namespace)
                            .transition(.slide.combined(with: .opacity))
                    } else if viewModel.shouldAttachPreviewLayer {
                        hiddenPreviewSource
                    }
                    controlsSection
                }
                .padding(20)
                .padding(.bottom, 28 - 20)
            }
        }
        .animation(viewModel.previewAnimation,
                   value: viewModel.isPreviewVisible)
        .fullScreenCover(isPresented: $viewModel.isScanningPairingCode,
                         onDismiss: viewModel.pairingScannerDidDismiss) {
            PairingScannerView(
                onFound: viewModel.handleScannedInvitation,
                onCancel: { viewModel.isScanningPairingCode = false }
            )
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
        .fullScreenCover(isPresented: $viewModel.showFullScreenPreview,
                         onDismiss:
            viewModel.handleFullScreenPreviewDismiss,
                        content: {
            cameraPreview
            // TODO: add buttons..
                .overlay(alignment: .topTrailing) {
                    Button {
                        toogleFullScreenPreview()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .resizable()
                            .scaledToFill()
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.34), in: Circle())
                            .padding(16)
                    }.accessibilityLabel("Close")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(edges: .horizontal.union(.bottom))
                .navigationTransition(.zoom(sourceID: previewId,
                                            in: namespace))
        })
        .onTapGesture {
            focusedField = nil
        }
        .onChange(of: scenePhase) { _, newValue in
            viewModel.handleScenePhase(newValue)
        }
        .onAppear {
            viewModel.checkAutoStart()
        }
    }
    
    private var microphoneTitle: String {
        if viewModel.isMicrophoneAccessDenied {
            return "Mic Off"
        }
        return viewModel.isMicrophoneMuted ? "Muted" : "Mic On"
    }

    private func toogleFullScreenPreview() {
        viewModel.showFullScreenPreview.toggle()
    }

    private var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: palette.backgroundGradient,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack {
                HStack(alignment: .top) {
                    Text("Send Camera to Mac")
                        .font(.title)
                        .fontWeight(.bold)
                        .fontDesign(.rounded)
                        .foregroundStyle(primaryTextColor)
                    
                    Spacer()
                    
                    
                    statusBadge
                }
                
                Text("Frame your shot on iPhone, then send the front camera feed straight to your Mac in one tap.")
                    .font(.subheadline)
                    .foregroundStyle(secondaryTextColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 10) {
#if os(iOS)
                    featureChip(title: "Camera", systemImage: "camera.fill")
#endif
                    
                    Button(viewModel.cameraPosition.title, systemImage: "arrow.triangle.2.circlepath") {
                        viewModel.toggleCameraPosition()
                    }
                    .padding(8)
                    .tint(primaryTextColor)
                    .background(fieldBackgroundColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(fieldBorderColor, lineWidth: 1)
                    }

                    Button(microphoneTitle, systemImage: viewModel.isMicrophoneMuted || viewModel.isMicrophoneAccessDenied ? "mic.slash.fill" : "mic.fill") {
                        viewModel.toggleMicrophone()
                    }
                    .padding(8)
                    .tint(primaryTextColor)
                    .background(fieldBackgroundColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(fieldBorderColor, lineWidth: 1)
                    }
                    .accessibilityHint(viewModel.isMicrophoneAccessDenied ? "Opens Settings to allow microphone access" : "Mutes or unmutes the microphone")
                }.layoutPriority(1)
                
                Spacer(minLength: 0)
                
                VStack(alignment: .center, spacing: 10) {
#if os(iOS)
                    featureChip(title: "Preview", systemImage: nil)
#endif
                    
                    Button {
                        viewModel.togglePreviewVisibility()
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(primaryTextColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(cardBackgroundColor, in: Capsule())
                            .overlay {
                                Capsule()
                                    .stroke(cardBorderColor, lineWidth: 1)
                            }
                    }
                    
                }
                Spacer(minLength: 0)
                
                VStack(alignment: .trailing, spacing: 10) {
#if os(iOS)
                    featureChip(title: "Resolution", systemImage: "viewfinder")
#endif
                    Picker("Resolution", systemImage: "viewfinder", selection: $viewModel.streamSize.animation()) {
                        ForEach(viewModel.supportedCameraStreamSizes()) { size in
                            Text(size.title)
                                .font(.footnote)
                                .fontWeight(.semibold)
                                .tag(size)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(primaryTextColor)
                    .background(fieldBackgroundColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(fieldBorderColor, lineWidth: 1)
                    }
                }.layoutPriority(1)
            }
        }
    }
    
    private var cameraPreview: some View {
        CameraPreview(pipController: viewModel.pipController,
                      frameProvider: viewModel.cameraStreamer)
    }

    private var previewSection: some View {
        cameraPreview
            .id(viewModel.cameraPreviewId)
            .overlay(alignment: .bottomLeading) {
                previewSummary
                    .padding(16)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                previewControls
                    .padding(16)
            }
            .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .stroke(.white.opacity(0.18), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        .frame(maxWidth: .infinity)
        .frame(height: 360)
    }

    private var hiddenPreviewSource: some View {
        cameraPreview
            .id(viewModel.cameraPreviewId)
            .frame(width: 1, height: 1)
            .opacity(0.001)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var previewSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(viewModel.statusTitle)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
            Text(viewModel.isStreamingText)
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.background.opacity(0.34), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var previewControls: some View {
        HStack(spacing: 10) {
            Button {
                toogleFullScreenPreview()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.34), in: Circle())
            }
            .accessibilityLabel("Full Screen Preview")

            Text(viewModel.statusTitle.uppercased())
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(previewStatusColor, in: Capsule())
        }
    }

    private var controlsSection: some View {
        VStack(spacing: 16) {
            pairedMacRow

            DisclosureGroup("Manual Address") {
                VStack(spacing: 14) {
                    settingField(
                        title: "Mac Address (optional)",
                        systemImage: "desktopcomputer",
                        prompt: "Found automatically",
                        text: $viewModel.manualHost
                    )
                    .focused($focusedField, equals: .host)
                    .textContentType(.URL)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)

                    settingField(
                        title: "Port",
                        systemImage: "network",
                        prompt: "9999",
                        text: $viewModel.port
                    )
                    .focused($focusedField, equals: .port)
                    .keyboardType(.numberPad)
                    .submitLabel(.done)
                }
                .padding(.top, 10)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(secondaryTextColor)

            Button(action: toggleStreaming) {
                HStack(spacing: 10) {
                    Image(systemName: viewModel.primaryActionSymbol)
                        .font(.headline)
                    Text(viewModel.primaryActionTitle)
                        .font(.headline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(
                    LinearGradient(
                        colors: viewModel.isStreaming
                            ? palette.stopActionColors
                            : (viewModel.isStreamingRequested ? palette.stopActionColors : palette.startActionColors),
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .shadow(color: .black.opacity(0.22), radius: 20, y: 10)
            }

            Toggle(isOn: $viewModel.autoStartStreaming) {
                Text("Start streaming on app launch")
                    .font(.footnote)
                    .foregroundStyle(secondaryTextColor)
            }
            .tint(palette.startActionColors.first)
        }
        .padding(20)
        .background(cardBackgroundColor, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(cardBorderColor, lineWidth: 1)
        }
    }

    private var pairedMacRow: some View {
        HStack(spacing: 12) {
            Image(systemName: viewModel.pairedMac == nil ? "link.badge.plus" : "desktopcomputer")
                .font(.headline)
                .foregroundStyle(primaryTextColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.pairedMac?.serviceName ?? "No Mac paired")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(primaryTextColor)
                Text(viewModel.pairedMac == nil ? "Scan the code from the Mac app" : "Found automatically nearby")
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
            }

            Spacer()

            if let pairedMac = viewModel.pairedMac {
                // Plain buttons instead of a Menu: the Menu froze the UI on device.
                Button {
                    viewModel.beginPairingScan()
                } label: {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Pair with Another Mac")

                Button(role: .destructive) {
                    isConfirmingUnpair = true
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Unpair")
                .confirmationDialog(
                    "Unpair from \(pairedMac.serviceName)?",
                    isPresented: $isConfirmingUnpair,
                    titleVisibility: .visible
                ) {
                    Button("Unpair", role: .destructive, action: viewModel.unpair)
                } message: {
                    Text("You'll need to scan a new code from the Mac app to stream again.")
                }
            } else {
                Button("Pair") {
                    viewModel.beginPairingScan()
                }
                .font(.subheadline.weight(.semibold))
            }
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
            Text(viewModel.statusTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primaryTextColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBackgroundColor, in: Capsule())
    }
    
    @ViewBuilder
    private func featureChipCore(title: String?,
                                 font: Font,
                                 systemImage: String?) -> some View {
        if let title, systemImage == nil {
            Text(title)
        } else if let systemImage, title == nil {
            Image(systemName: systemImage)
        } else if let title, let systemImage {
            Label(title, systemImage: systemImage)
        }
    }

    @ViewBuilder
    private func featureChip(title: String?,
                             font: Font = .footnote,
                             systemImage: String?) -> some View {
        featureChipCore(title: title,
                        font: font,
                        systemImage: systemImage)
            .font(font)
            .fontWeight(.semibold)
            .foregroundStyle(primaryTextColor)
    }

    private func settingField(title: String, systemImage: String, prompt: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(secondaryTextColor)

            TextField(prompt, text: text)
                .font(.body.weight(.medium))
                .foregroundStyle(primaryTextColor)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(fieldBackgroundColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(fieldBorderColor, lineWidth: 1)
                }
        }
    }

    private var primaryTextColor: Color {
        palette.primaryText
    }

    private var secondaryTextColor: Color {
        palette.secondaryText
    }

    private var cardBackgroundColor: Color {
        palette.cardBackground
    }

    private var cardBorderColor: Color {
        palette.cardBorder
    }

    private var fieldBackgroundColor: Color {
        palette.fieldBackground
    }

    private var fieldBorderColor: Color {
        palette.fieldBorder
    }

    private var statusColor: Color {
        switch viewModel.streamStatus {
        case .idle:
            return Color.yellow
        case .connecting:
            return Color.orange
        case .waitingForReceiver:
            return Color.orange
        case .streaming:
            return Color.green
        case .attentionNeeded, .pairingNeeded:
            return Color.red
        }
    }

    private var previewStatusColor: Color {
        switch viewModel.streamStatus {
        case .idle:
            return Color.black.opacity(0.45)
        case .connecting:
            return Color.orange.opacity(0.85)
        case .waitingForReceiver:
            return Color.orange.opacity(0.85)
        case .streaming:
            return Color.red
        case .attentionNeeded, .pairingNeeded:
            return Color.red.opacity(0.82)
        }
    }

    private func toggleStreaming() {
        focusedField = nil

        viewModel.toggleStreaming()
    }
}

#Preview {
    ContentView(viewModel: try! ContentViewModel())
}
