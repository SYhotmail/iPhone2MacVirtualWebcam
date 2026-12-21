//
//  ContentView.swift
//  Cam2Mac
//
//  Created by Siarhei Yakushevich on 16/04/2026.
//

import SwiftUI

struct ConnectView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var viewModel: ConnectViewModel
    @State private var isStreamURLRevealed = false
    @AppStorage("macRecordingSectionExpanded") private var isRecordingExpanded = false

    private var palette: ConnectViewPalette {
        ConnectViewPalette(colorScheme: colorScheme)
    }
    
    private var backgroundGradient: some View {
        LinearGradient(
            colors: palette.backgroundGradient,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
    
    var body: some View {
        GeometryReader { proxy in
            let availableWidth = max(proxy.size.width - (ConnectViewLayout.outerPadding * 2), ConnectViewLayout.minimumWindowSize.width)
            let availableHeight = max(proxy.size.height - (ConnectViewLayout.outerPadding * 2), ConnectViewLayout.minimumWindowSize.height)
            let sidebarWidth = ConnectViewLayout.sidebarWidth(for: availableWidth)
            let previewHeight = ConnectViewLayout.previewHeight(for: availableHeight)
            
            ZStack(alignment: .top) {
                backgroundGradient
                    .ignoresSafeArea()
                Circle()
                    .fill(.white.opacity(colorScheme == .dark ? 0.08 : 0.26))
                    .frame(width: ConnectViewLayout.heroOrbSize, height: ConnectViewLayout.heroOrbSize)
                    .blur(radius: ConnectViewLayout.heroOrbBlur)
                    .offset(ConnectViewLayout.heroOrbOffset)

                Circle()
                    .fill(Color.cyan.opacity(colorScheme == .dark ? 0.16 : 0.22))
                    .frame(width: ConnectViewLayout.accentOrbSize, height: ConnectViewLayout.accentOrbSize)
                    .blur(radius: ConnectViewLayout.accentOrbBlur)
                    .offset(ConnectViewLayout.accentOrbOffset)

                ScrollView(.vertical, showsIndicators: false) {
                    content(sidebarWidth: sidebarWidth, previewHeight: previewHeight)
                        .padding(ConnectViewLayout.outerPadding)
                        .frame(maxWidth: .infinity,
                               minHeight: proxy.size.height,
                               alignment: .top)
                }
            }
        }
        .task {
            viewModel.refreshNetworkAddresses()
            viewModel.checkAutoStart()
        }
        .sheet(item: $viewModel.pairingInvitation) { invitation in
            PairingQRView(invitation: invitation, onCancel: viewModel.endPairing)
        }
        .frame(minWidth: ConnectViewLayout.minimumWindowSize.width,
               minHeight: ConnectViewLayout.minimumWindowSize.height)
        .frame(maxWidth: .infinity,
               maxHeight: .infinity)
    }

    private func content(sidebarWidth: CGFloat, previewHeight: CGFloat) -> some View {
        VStack(spacing: ConnectViewLayout.sectionSpacing) {
            headerCard

            HStack(alignment: .top, spacing: ConnectViewLayout.columnSpacing) {
                VStack(spacing: ConnectViewLayout.sectionSpacing) {
                    controlCard
                        .onAppear {
                            self.viewModel.scheduleDetectProperties()
                        }
                    if viewModel.isPreviewVisible {
                        statusCard
                    }
                }
                .frame(width: sidebarWidth)

                rightColumn(previewHeight: previewHeight)
                    .frame(minWidth: viewModel.isPreviewVisible ? ConnectViewLayout.previewMinWidth : ConnectViewLayout.collapsedPreviewMinWidth)
            }
        }
    }

    @ViewBuilder
    private func rightColumn(previewHeight: CGFloat) -> some View {
        if viewModel.isPreviewVisible {
            previewCard(height: previewHeight)
        } else {
            VStack(spacing: ConnectViewLayout.sectionSpacing) {
                collapsedPreviewCard
                statusCard
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
                    .transition(.opacity)
            }
        }
    }

    private var headerCard: some View {
        HStack(alignment: .top, spacing: ConnectViewLayout.headerSpacing) {
            VStack(alignment: .leading, spacing: ConnectViewLayout.textStackSpacing) {
                Text("Cam2Mac Receiver")
                    .font(.title.weight(.bold))
                    .fontDesign(.rounded)
                    .foregroundStyle(palette.primaryText)

                Text("Start the Mac receiver, then preview and publish the iPhone feed as a virtual camera.")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: ConnectViewLayout.textStackSpacing) {
                    infoPill(
                        title: viewModel.listenerTopTitle,
                        systemImage: viewModel.listenerTopSystemImage,
                        accent: viewModel.isRunning ? palette.successColor : palette.cautionColor
                    )

                    infoPill(
                        title: viewModel.primaryAddressText,
                        systemImage: "network",
                        accent: palette.primaryText.opacity(0.7)
                    )
                }
            }

            Spacer(minLength: 20)

            HStack(spacing: ConnectViewLayout.actionSpacing) {
                previewVisibilityButton
                overallStatusCard
                    .frame(width: ConnectViewLayout.statusCardWidth)
            }
        }
        .padding(ConnectViewLayout.outerPadding)
        .background(palette.panelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.headerCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConnectViewLayout.headerCornerRadius, style: .continuous)
                .stroke(palette.panelBorder, lineWidth: 1)
        }
    }

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.headerSpacing) {
            Text("Receiver")
                .font(.title2.weight(.bold))
                .foregroundStyle(palette.primaryText)

            VStack(alignment: .leading, spacing: ConnectViewLayout.actionSpacing) {
                Text("Start Listening")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)

                Text(viewModel.receiverKeepRunningTitle)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)

                actionButton(
                    title: viewModel.isRunning ? "Stop Receiver" : "Start Receiver",
                    subtitle: viewModel.isRunning ? "Stop accepting incoming frames from the iPhone." : "Open the listener so the iPhone can connect.",
                    systemImage: viewModel.isRunning ? "stop.fill" : "play.fill",
                    gradient: viewModel.isRunning ? palette.destructiveGradient : palette.activeGradient,
                    action: viewModel.toggleServer
                )

                Toggle(isOn: $viewModel.autoStartReceiver) {
                    Text("Start receiver on app launch")
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                }
                .toggleStyle(.checkbox)
            }

            Divider()
                .overlay(palette.panelBorder)

            VStack(alignment: .leading, spacing: ConnectViewLayout.actionSpacing) {
                Text("Virtual Camera")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)

                Text("Install or remove the camera extension from here.")
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)

                HStack(spacing: ConnectViewLayout.actionSpacing) {
                    secondaryActionButton(
                        title: "Install Camera",
                        systemImage: "arrow.down.circle.fill",
                        action: viewModel.installCamera
                    )
                    .allowsHitTesting(viewModel.detectedProperties)
                    .opacity(viewModel.detectedProperties ? 1 : 0.3)
                    
                    secondaryActionButton(
                        title: "Remove Camera",
                        systemImage: "trash.circle.fill",
                        action: viewModel.uninstallCamera
                    )
                    .allowsHitTesting(viewModel.detectedProperties)
                    .opacity(viewModel.detectedProperties ? 1 : 0.3)
                }
            }

            Divider()
                .overlay(palette.panelBorder)

            VStack(alignment: .leading, spacing: ConnectViewLayout.actionSpacing) {
                Text("Background Effect")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)

                Text("Use the Mac GPU to blur or replace the background while keeping the speaker in focus.")
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)

                Picker("Video Effect", selection: $viewModel.videoEffectOption) {
                    ForEach(VideoEffectOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)

                if viewModel.videoEffectOption == .backgroundImage {
                    HStack(spacing: ConnectViewLayout.actionSpacing) {
                        if let image = viewModel.backgroundImage {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(palette.panelBorder, lineWidth: 1)
                                }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Button {
                                viewModel.selectBackgroundImage()
                            } label: {
                                Label(viewModel.backgroundImage == nil ? "Select Image" : "Change Image", systemImage: "photo")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(palette.primaryText)
                            }
                            .buttonStyle(.plain)

                            if viewModel.backgroundImage != nil {
                                Button {
                                    viewModel.clearBackgroundImage()
                                } label: {
                                    Label("Remove", systemImage: "xmark.circle")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(palette.secondaryText)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }

            Divider()
                .overlay(palette.panelBorder)

            recordingSection

            if let text = viewModel.installerNeedsApplicationsMoveTextMessage {
                Label(text, systemImage: "arrow.up.right.square")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.cautionColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(palette.secondaryPanelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.infoBannerCornerRadius, style: .continuous))
            }

            connectionHint
        }
        .padding(ConnectViewLayout.cardPadding)
        .background(palette.panelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous)
                .stroke(palette.panelBorder, lineWidth: 1)
        }
    }

    private var recordingSection: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.actionSpacing) {
            Button {
                withAnimation(.snappy) { isRecordingExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .rotationEffect(.degrees(isRecordingExpanded ? 90 : 0))
                    Text("Recording & Streaming")
                        .font(.headline.weight(.semibold))
                    Spacer()
                    if !isRecordingExpanded {
                        Text(enabledOutputsSummary)
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                }
                .foregroundStyle(palette.primaryText)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isRecordingExpanded ? "Expanded" : "Collapsed")
            .help(isRecordingExpanded ? "Hide recording and streaming options" : "Show recording and streaming options")

            if isRecordingExpanded {
                recordingOptions
            }

            if let summary = recordingSummary {
                Label(summary, systemImage: "record.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.successColor)
            }

            if let error = viewModel.recordingStatus.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(palette.cautionColor)
            }
        }
    }

    /// Which outputs are on, shown next to the collapsed header.
    private var enabledOutputsSummary: String {
        var outputs = [String]()
        if viewModel.saveToFile { outputs.append("File") }
        if viewModel.serveHLS { outputs.append("HLS") }
        if viewModel.streamWithFFmpeg { outputs.append("FFmpeg") }
        return outputs.isEmpty ? "Off" : outputs.joined(separator: " · ")
    }

    private var recordingOptions: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.actionSpacing) {
            Text("Changes apply from the next phone connection.")
                .font(.footnote)
                .foregroundStyle(palette.secondaryText)

            HStack {
                Toggle(isOn: $viewModel.saveToFile) {
                    Text("Save to file (with effects)")
                        .font(.footnote)
                        .foregroundStyle(palette.primaryText)
                }
                .toggleStyle(.checkbox)

                Spacer()

                Button("Show in Finder", systemImage: "folder", action: viewModel.revealRecordings)
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.secondaryText)
            }

            Toggle(isOn: $viewModel.serveHLS) {
                Text("Local network stream (HLS)")
                    .font(.footnote)
                    .foregroundStyle(palette.primaryText)
            }
            .toggleStyle(.checkbox)

            if viewModel.serveHLS {
                HStack(spacing: 6) {
                    Text(viewModel.hlsURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(palette.secondaryText)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button("Copy", systemImage: "doc.on.doc", action: viewModel.copyHLSURL)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.secondaryText)
                        .help("Copy the stream address")
                }
                .padding(.leading, 20)
            }

            ffmpegSection
        }
    }

    /// "Recording — <file> · HLS on" while a phone streams with an output on.
    private var ffmpegSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $viewModel.streamWithFFmpeg) {
                Text("Stream with FFmpeg (RTMP, RTP, SRT, UDP)")
                    .font(.footnote)
                    .foregroundStyle(palette.primaryText)
            }
            .toggleStyle(.checkbox)
            .disabled(viewModel.ffmpegCapabilities == nil && !viewModel.streamWithFFmpeg)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("FFmpeg: \(viewModel.ffmpegDescription)")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                    Spacer()

                    Button("Check Again", systemImage: "arrow.clockwise") {
                        viewModel.checkFFmpeg(refresh: true)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.secondaryText)
                    .help("Check FFmpeg again")
                }

                HStack(spacing: 6) {
                    Group {
                        if isStreamURLRevealed {
                            TextField("rtmp://server/app/stream-key", text: $viewModel.streamURL)
                        } else {
                            SecureField("rtmp://server/app/stream-key", text: $viewModel.streamURL)
                        }
                    }
                    .font(.caption.monospaced())
                    .textFieldStyle(.roundedBorder)

                    Button(isStreamURLRevealed ? "Hide" : "Show",
                           systemImage: isStreamURLRevealed ? "eye.slash" : "eye") {
                        isStreamURLRevealed.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.secondaryText)
                    .help(isStreamURLRevealed ? "Hide the URL" : "Show the URL")
                }

                if !viewModel.streamURL.isEmpty && !viewModel.isStreamURLValid {
                    Text("Use an rtmp, rtmps, rtp, srt or udp URL with a host.")
                        .font(.caption)
                        .foregroundStyle(palette.cautionColor)
                } else if !viewModel.ffmpegMissing.isEmpty {
                    Text("This FFmpeg lacks \(viewModel.ffmpegMissing.joined(separator: ", ")).")
                        .font(.caption)
                        .foregroundStyle(palette.cautionColor)
                }
            }
            .padding(.leading, 20)

            switch viewModel.recordingStatus.ffmpeg {
            case .unavailable(let reason):
                Label("FFmpeg didn't start: \(reason)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(palette.cautionColor)
            case .failed(let reason):
                Label("FFmpeg stopped: \(reason)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(palette.cautionColor)
            case .streaming, nil:
                EmptyView()
            }
        }
    }

    private var recordingSummary: String? {
        let status = viewModel.recordingStatus
        var parts = [String]()
        if let fileURL = status.fileURL {
            parts.append("Recording — \(fileURL.lastPathComponent)")
        }
        if status.isServingHLS {
            parts.append("HLS on")
        }
        if case .streaming(let destination) = status.ffmpeg {
            parts.append("FFmpeg → \(destination)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.contentSpacing) {
            HStack {
                Text("Connection Status")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.primaryText)

                Spacer()

                Text(viewModel.connectionReady ? "Live" : "Standby")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(viewModel.connectionReady ? palette.successColor : palette.secondaryText)
            }

            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: ConnectViewLayout.actionSpacing),
                GridItem(.flexible(), spacing: ConnectViewLayout.actionSpacing)
            ], spacing: ConnectViewLayout.actionSpacing) {
                statusItem(
                    title: "Listener",
                    value: viewModel.listenerStatus,
                    systemImage: "dot.radiowaves.left.and.right",
                    tint: listenerTint
                )

                statusItem(
                    title: "Connection",
                    value: viewModel.connectionStatus,
                    systemImage: "cable.connector",
                    tint: connectionTint
                )

                statusItem(
                    title: "Virtual Camera",
                    value: viewModel.installer.status ?? "",
                    systemImage: "camera.badge.ellipsis",
                    tint: installerTint
                )

                statusItem(
                    title: "Stream",
                    value: viewModel.streamSummary,
                    systemImage: "video.badge.waveform",
                    tint: viewModel.connectionReady ? palette.successColor : palette.cautionColor
                )
            }

            microphoneMeter
        }
        .padding(ConnectViewLayout.cardPadding)
        .background(palette.panelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous)
                .stroke(palette.panelBorder, lineWidth: 1)
        }
    }

    private func previewCard(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.contentSpacing) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Live Preview")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(palette.primaryText)

                    Text(viewModel.previewSubtitle)
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                }

                Spacer()

                HStack(spacing: ConnectViewLayout.actionSpacing) {
                    infoPill(
                        title: viewModel.connectionReady ? "Receiving Feed" : "Awaiting Stream",
                        systemImage: viewModel.connectionReady ? "dot.circle.and.hand.point.up.left.fill" : "hourglass",
                        accent: viewModel.connectionReady ? palette.successColor : palette.cautionColor
                    )

                    iconActionButton(systemImage: "eye.slash", title: "Hide Preview") {
                        viewModel.hidePreview()
                    }
                }
            }

            ZStack {
                VideoPreview(frameProvider: viewModel.manager)
                    .clipShape(RoundedRectangle(cornerRadius: ConnectViewLayout.previewCornerRadius, style: .continuous))

                RoundedRectangle(cornerRadius: ConnectViewLayout.previewCornerRadius, style: .continuous)
                    .fill(.black.opacity(viewModel.connectionReady ? 0.08 : 0.38))

                if !viewModel.connectionReady {
                    VStack(spacing: ConnectViewLayout.emptyStateSpacing) {
                        Image(systemName: viewModel.isRunning ? "iphone.gen3.radiowaves.left.and.right" : "play.square.stack")
                            .font(.largeTitle.weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))

                        Text(viewModel.isRunning ? "Waiting for iPhone stream" : "Start the receiver to begin")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)

                        Text(viewModel.receiverTitle)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(maxWidth: ConnectViewLayout.previewTextMaxWidth)
                    }
                    .padding(32)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay {
                RoundedRectangle(cornerRadius: ConnectViewLayout.previewCornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.14), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.18), radius: 30, y: 18)
        }
        .padding(ConnectViewLayout.cardPadding)
        .frame(maxWidth: .infinity)
        .background(palette.panelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous)
                .stroke(palette.panelBorder, lineWidth: 1)
        }
    }
    
    private func showPreview() {
        viewModel.showPreview()
    }

    private var collapsedPreviewCard: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.contentSpacing) {
            HStack {
                Text("Preview Hidden")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(palette.primaryText)

                Spacer()

                iconActionButton(systemImage: "eye", title: "Show Preview") {
                    showPreview()
                }
            }

            Text("Use this compact mode to keep the main controls and connection status visible. Open the preview only when you need to verify the incoming image.")
                .font(.footnote)
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                showPreview()
            } label: {
                Label("Show Preview", systemImage: "play.rectangle.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .background(palette.secondaryPanelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.infoBannerCornerRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: ConnectViewLayout.infoBannerCornerRadius, style: .continuous)
                            .stroke(palette.panelBorder, lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
        }
        .padding(ConnectViewLayout.cardPadding)
        .frame(maxWidth: .infinity, minHeight: ConnectViewLayout.collapsedPreviewHeight, alignment: .topLeading)
        .background(palette.panelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConnectViewLayout.cardCornerRadius, style: .continuous)
                .stroke(palette.panelBorder, lineWidth: 1)
        }
    }

    private var overallStatusCard: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.textStackSpacing) {
            Label(viewModel.overallStatusTitle, systemImage: viewModel.overallStatusIcon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.primaryText)

            Text(viewModel.overallStatusMessage)
                .font(.footnote)
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ConnectViewLayout.compactCardPadding)
        .background(palette.secondaryPanelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.nestedCardCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConnectViewLayout.nestedCardCornerRadius, style: .continuous)
                .stroke(overallStatusTint.opacity(0.32), lineWidth: 1)
        }
    }

    private var connectionHint: some View {
        VStack(alignment: .leading, spacing: ConnectViewLayout.textStackSpacing) {
            HStack {
                Label("Paired iPhones", systemImage: "iphone.gen3")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)

                Spacer()

                Button("Pair iPhone…", action: viewModel.beginPairing)
                    .buttonStyle(.plain)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
            }

            if viewModel.pairedClients.isEmpty {
                Text("No iPhone paired yet. Tap Pair iPhone… and scan the code with the iPhone app.")
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
            } else {
                ForEach(viewModel.pairedClients) { client in
                    HStack {
                        Text(client.name)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(palette.primaryText)
                        Spacer()
                        Button("Remove") {
                            viewModel.removePairedClient(client)
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.secondaryText)
                        .accessibilityLabel("Remove \(client.name)")
                    }
                }
            }

            Text("iPhones find this Mac as **\(viewModel.receiverName)** on the same Wi-Fi, or nearby over peer-to-peer Wi-Fi. Manual address: \(viewModel.addressText)")
                .font(.footnote)
                .foregroundStyle(palette.secondaryText)
                .textSelection(.enabled)

            Text("Need a reminder? Open `Help > Quick Setup` from the menu bar.")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(palette.primaryText.opacity(0.8))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ConnectViewLayout.inputPadding)
        .background(palette.secondaryPanelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.compactControlCornerRadius, style: .continuous))
    }

    private var listenerReady: Bool {
        viewModel.listenerReady
    }

    private var overallStatusTint: Color {
        if viewModel.connectionReady {
            return palette.successColor
        }

        if listenerReady || viewModel.installerHealthy {
            return palette.cautionColor
        }

        return Color.red.opacity(0.8)
    }

    private var previewVisibilityButton: some View {
        iconActionButton(
            systemImage: viewModel.isPreviewVisible ? "eye.slash" : "eye",
            title: viewModel.isPreviewVisible ? "Hide Preview" : "Show Preview"
        ) {
            viewModel.togglePreview()
        }
    }

    private var listenerTint: Color {
        listenerReady ? palette.successColor : palette.cautionColor
    }

    private var connectionTint: Color {
        viewModel.connectionReady ? palette.successColor : palette.cautionColor
    }

    private var installerTint: Color {
        viewModel.installerHealthy ? palette.successColor : (viewModel.installerNeedsApplicationsMove ? palette.cautionColor : palette.primaryText.opacity(0.72))
    }

    private func infoPill(title: String, systemImage: String, accent: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.primaryText)
            .padding(.horizontal, ConnectViewLayout.badgeHorizontalPadding)
            .padding(.vertical, ConnectViewLayout.badgeVerticalPadding)
            .background(palette.secondaryPanelBackground, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(accent.opacity(0.28), lineWidth: 1)
            }
    }

    private func actionButton(title: String,
                              subtitle: String,
                              systemImage: String,
                              gradient: [Color],
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: systemImage)
                    .font(.subheadline.weight(.semibold))

                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                LinearGradient(colors: gradient, startPoint: .leading, endPoint: .trailing),
                in: RoundedRectangle(cornerRadius: ConnectViewLayout.controlCornerRadius, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func secondaryActionButton(title: String,
                                       systemImage: String,
                                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(palette.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(palette.secondaryPanelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.infoBannerCornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: ConnectViewLayout.infoBannerCornerRadius, style: .continuous)
                        .stroke(palette.panelBorder, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private func iconActionButton(systemImage: String,
                                  title: String,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.primaryText)
                .frame(width: ConnectViewLayout.previewToggleButtonSize, height: ConnectViewLayout.previewToggleButtonSize)
                .background(palette.secondaryPanelBackground, in: Circle())
                .overlay {
                    Circle()
                        .stroke(palette.panelBorder, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .help(title)
    }

    /// The phone microphone's level on a -60...0 dBFS scale.
    private var microphoneMeter: some View {
        let level = viewModel.microphoneLevel
        let fraction = level.map { CGFloat(max(0, min(1, (20 * log10(max($0, 1e-6)) + 60) / 60))) } ?? 0
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: level == nil ? "mic.slash" : "mic.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryText)
                .frame(width: 16)

            Text("Phone Microphone")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryText)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.secondaryText.opacity(0.18))
                    Capsule()
                        .fill(fraction > 0.95 ? palette.cautionColor : palette.successColor)
                        .frame(width: proxy.size.width * fraction)
                }
            }
            .frame(height: 6)
            .animation(.linear(duration: 0.1), value: fraction)

            Text(level == nil ? "No audio" : "Receiving")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(palette.primaryText)
                .fixedSize()

            Image(systemName: viewModel.isMicrophoneDriverInstalled ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(viewModel.isMicrophoneDriverInstalled ? palette.successColor : palette.cautionColor)
                .help(viewModel.isMicrophoneDriverInstalled
                      ? "Other apps can record the phone from the \"Cam2Mac Microphone\" input."
                      : "Install the Cam2Mac Microphone to use the phone in other apps: run sh scripts/install_cam2mac_audio_driver.sh from the project folder (asks for an administrator password).")
        }
        .padding(.horizontal, ConnectViewLayout.inputPadding)
        .padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Phone microphone")
        .accessibilityValue((level == nil ? "No audio" : "\(Int(fraction * 100)) percent")
                            + (viewModel.isMicrophoneDriverInstalled ? ", Cam2Mac Microphone installed" : ", Cam2Mac Microphone not installed"))
    }

    private func statusItem(title: String,
                            value: String,
                            systemImage: String,
                            tint: Color) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryText)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)

                Text(value)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            Circle()
                .fill(tint)
                .frame(width: ConnectViewLayout.statusDotSize, height: ConnectViewLayout.statusDotSize)
        }
        .frame(maxWidth: .infinity, minHeight: ConnectViewLayout.statusItemMinHeight, alignment: .leading)
        .padding(.horizontal, ConnectViewLayout.inputPadding)
        .padding(.vertical, 10)
        .background(palette.secondaryPanelBackground, in: RoundedRectangle(cornerRadius: ConnectViewLayout.controlCornerRadius, style: .continuous))
    }
}

#Preview {
    ConnectView(viewModel: try! ConnectViewModel())
}
