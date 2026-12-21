import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var cameraEngine = CameraEngine()
    @StateObject private var lutLoader = CubeLUTLoader()
    @StateObject private var metalRenderer = MetalCameraRenderer()
    @StateObject private var videoRecorder = VideoRecorder()
    @StateObject private var orientationObserver = OrientationObserver()

    @State private var activeControlTab: CameraControlTab?
    @State private var showLUTSheet = false
    @State private var showLUTImporter = false

    @State private var focusReticlePoint: CGPoint?
    @State private var focusReticleToken = UUID()

    @State private var toastMessage: String?
    @State private var toastIsError = false
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
                    .background(Color.black)

                viewfinderSection

                bottomThumbZone
                    .background(Color.black)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            cameraEngine.frameConsumer = metalRenderer
            metalRenderer.logFrameConsumer = videoRecorder
            metalRenderer.audioFrameConsumer = videoRecorder
            metalRenderer.setLUT(lutLoader.selectedLUT)
            metalRenderer.isLUTEnabled = lutLoader.isLUTEnabled
            cameraEngine.requestPermissionsAndStart()
        }
        .onDisappear {
            if videoRecorder.isRecording {
                videoRecorder.stopRecording()
            }
            cameraEngine.stopSession()
            metalRenderer.releaseCachedFrame()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            metalRenderer.releaseCachedFrame()
        }
        .onChange(of: cameraEngine.isNativeAppleLogActive) { isNative in
            metalRenderer.setInputIsNativeAppleLog(isNative)
        }
        .onChange(of: lutLoader.selectedLUT) { newLUT in
            metalRenderer.setLUT(newLUT)
        }
        .onChange(of: lutLoader.isLUTEnabled) { enabled in
            metalRenderer.isLUTEnabled = enabled
        }
        .onChange(of: videoRecorder.lastSavedMessage) { message in
            if let message {
                showToast(message, isError: false)
            }
        }
        .onChange(of: videoRecorder.errorMessage) { error in
            if let error {
                showToast(error, isError: true)
            }
        }
        .onChange(of: cameraEngine.errorMessage) { error in
            if let error {
                showToast(error, isError: true)
            }
        }
        .onChange(of: lutLoader.lastError) { error in
            if let error {
                showToast(error, isError: true)
            }
        }
        .sheet(isPresented: $showLUTSheet) {
            LUTSheetView(lutLoader: lutLoader) {
                showLUTImporter = true
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .fileImporter(
            isPresented: $showLUTImporter,
            allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                if let imported = lutLoader.importCubeFile(from: url) {
                    showToast("LUT importado: \(imported.name)", isError: false)
                }
            }
        }
    }

    // MARK: - Top Bar (Single Line, Minimalist)

    private var topBar: some View {
        HStack(spacing: 10) {
            // Format selector (4K/1080p · 24/30)
            Menu {
                ForEach(VideoResolution.allCases) { res in
                    ForEach(VideoFrameRate.allCases) { fps in
                        let isCurrent = cameraEngine.resolution == res && cameraEngine.frameRate == fps
                        Button {
                            Haptics.tick()
                            cameraEngine.setFormat(resolution: res, frameRate: fps)
                        } label: {
                            HStack {
                                Text("\(res.shortLabel) · \(fps.shortLabel) fps")
                                if isCurrent {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(cameraEngine.formatBadgeLabel)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .opacity(0.65)
                }
                .foregroundColor(videoRecorder.isRecording ? .white.opacity(0.45) : .white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .disabled(videoRecorder.isRecording)

            Spacer()

            // LOG profile toggle badge
            Button {
                Haptics.tap()
                metalRenderer.isLogEnabled.toggle()
            } label: {
                Text("LOG")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(metalRenderer.isLogEnabled ? .black : .white.opacity(0.65))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(metalRenderer.isLogEnabled ? LogCamTheme.amber : Color.white.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .disabled(videoRecorder.isRecording)

            // Quick LUT sheet button
            Button {
                Haptics.tap()
                showLUTSheet = true
            } label: {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(lutLoader.isLUTEnabled ? LogCamTheme.amber : .white.opacity(0.8))
                    .frame(width: 32, height: 30)
                    .background(lutLoader.isLUTEnabled ? LogCamTheme.amber.opacity(0.16) : Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .rotationEffect(orientationObserver.iconAngle)
            }

            // Monitoring menu (Histogram & Zebras)
            Menu {
                Toggle(isOn: Binding(
                    get: { metalRenderer.isHistogramEnabled },
                    set: {
                        Haptics.tick()
                        metalRenderer.isHistogramEnabled = $0
                    }
                )) {
                    Label("Histograma", systemImage: "chart.bar.xaxis")
                }

                Toggle(isOn: Binding(
                    get: { metalRenderer.isZebrasEnabled },
                    set: {
                        Haptics.tick()
                        metalRenderer.isZebrasEnabled = $0
                    }
                )) {
                    Label("Cebras (Altas luces)", systemImage: "lines.measurement.horizontal")
                }
            } label: {
                let isActive = metalRenderer.isHistogramEnabled || metalRenderer.isZebrasEnabled
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(isActive ? LogCamTheme.amber : .white.opacity(0.8))
                    .frame(width: 32, height: 30)
                    .background(isActive ? LogCamTheme.amber.opacity(0.16) : Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .rotationEffect(orientationObserver.iconAngle)
            }
        }
    }

    // MARK: - Viewfinder (Maximum Clear Space)

    private var viewfinderSection: some View {
        GeometryReader { geometry in
            ZStack {
                MetalPreviewView(renderer: metalRenderer)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture(coordinateSpace: .local)
                            .onEnded { value in
                                handleTapToFocus(at: value.location, in: geometry.size)
                            }
                    )

                // Touch-to-Focus reticle
                if let point = focusReticlePoint {
                    FocusReticleView(
                        point: point,
                        isLocked: cameraEngine.focusModeState != .auto
                    )
                    .transition(.opacity.combined(with: .scale(scale: 1.15)))
                }

                // Corner overlays (Histogram / Recording timer / Toast)
                VStack {
                    HStack(alignment: .top) {
                        if metalRenderer.isHistogramEnabled {
                            HistogramView(bins: metalRenderer.histogramBins)
                                .transition(.opacity)
                        }

                        Spacer()

                        if videoRecorder.isRecording {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 7, height: 7)
                                Text(videoRecorder.formattedDuration)
                                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                                    .foregroundColor(.white)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.65))
                            .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)

                    Spacer()

                    if cameraEngine.permissionDenied {
                        permissionBanner
                            .padding(.bottom, 16)
                    } else if let toastMessage {
                        Text(toastMessage)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(toastIsError ? .orange : .white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.75))
                            .overlay(
                                Capsule()
                                    .stroke(toastIsError ? Color.orange.opacity(0.5) : LogCamTheme.hairline, lineWidth: 0.8)
                            )
                            .clipShape(Capsule())
                            .padding(.horizontal, 20)
                            .padding(.bottom, 14)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(videoRecorder.isRecording ? 0.0 : 0.06), lineWidth: 0.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.red.opacity(videoRecorder.isRecording ? 0.55 : 0.0), lineWidth: 1.5)
                    .animation(.easeInOut(duration: 0.2), value: videoRecorder.isRecording)
            )
        }
        .padding(.horizontal, 4)
    }

    private var permissionBanner: some View {
        VStack(spacing: 8) {
            Text("Permiso de cámara requerido")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
            Button("Abrir Ajustes") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .font(.system(size: 12, weight: .bold, design: .monospaced))
            .foregroundColor(.black)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(LogCamTheme.amber)
            .clipShape(Capsule())
        }
        .padding(14)
        .background(Color.black.opacity(0.82))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Bottom Thumb Zone

    private var bottomThumbZone: some View {
        VStack(spacing: 12) {
            // Optional expandable horizontal slider drawer
            if let tab = activeControlTab {
                ManualControlPanel(
                    activeTab: tab,
                    cameraEngine: cameraEngine,
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            activeControlTab = nil
                        }
                    }
                )
                .padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Monospaced telemetry strip (tap any value to open its slider)
            HStack(spacing: 0) {
                readoutButton(
                    tab: .iso,
                    label: cameraEngine.isoLabel,
                    isHighlighted: cameraEngine.isExposureLocked
                )
                readoutButton(
                    tab: .shutter,
                    label: cameraEngine.shutterLabel,
                    isHighlighted: cameraEngine.isExposureLocked
                )
                readoutButton(
                    tab: .whiteBalance,
                    label: cameraEngine.kelvinLabel,
                    isHighlighted: cameraEngine.isWhiteBalanceLocked
                )
                readoutButton(
                    tab: .focus,
                    label: cameraEngine.focusModeState.rawValue,
                    isHighlighted: cameraEngine.focusModeState != .auto
                )
            }
            .padding(.horizontal, 12)
            .padding(.top, activeControlTab == nil ? 12 : 2)

            // Primary shutter row
            HStack {
                // Quick LUT ON/OFF toggle pill
                Button {
                    Haptics.tap()
                    lutLoader.isLUTEnabled.toggle()
                } label: {
                    VStack(spacing: 2) {
                        Text(lutLoader.isLUTEnabled ? "LUT ON" : "LUT OFF")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(lutLoader.isLUTEnabled ? LogCamTheme.amber : .white.opacity(0.55))
                        Text(lutLoader.selectedLUT?.name ?? "Log")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                    .frame(width: 82, height: 38)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .rotationEffect(orientationObserver.iconAngle)
                }

                Spacer()

                // Record button
                Button {
                    Haptics.recordToggle()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        if videoRecorder.isRecording {
                            videoRecorder.stopRecording()
                        } else {
                            videoRecorder.startRecording(
                                resolution: cameraEngine.resolution,
                                preferTenBit: cameraEngine.activePixelFormat == .tenBit,
                                isLogProfile: metalRenderer.isLogEnabled,
                                isNativeAppleLog: cameraEngine.isNativeAppleLogActive
                            )
                        }
                    }
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(videoRecorder.state == .finalizing ? 0.35 : 0.95), lineWidth: 3.5)
                            .frame(width: 72, height: 72)

                        RoundedRectangle(
                            cornerRadius: videoRecorder.isRecording ? 8 : 30,
                            style: .continuous
                        )
                        .fill(Color.red)
                        .frame(
                            width: videoRecorder.isRecording ? 28 : 58,
                            height: videoRecorder.isRecording ? 28 : 58
                        )
                    }
                }
                .disabled(videoRecorder.state == .finalizing || cameraEngine.permissionDenied)

                Spacer()

                // Subtle codec / bit-depth badge
                VStack(spacing: 2) {
                    Text(videoRecorder.activeCodecLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75))
                    Text(cameraEngine.isNativeAppleLogActive ? "NATIVE LOG" : cameraEngine.activeColorSpaceLabel)
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.4))
                }
                .frame(width: 82, height: 38)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .rotationEffect(orientationObserver.iconAngle)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 14)
        }
    }

    private func readoutButton(tab: CameraControlTab, label: String, isHighlighted: Bool) -> some View {
        let isActive = activeControlTab == tab
        return Button {
            Haptics.tick()
            withAnimation(.easeInOut(duration: 0.2)) {
                activeControlTab = isActive ? nil : tab
            }
        } label: {
            Text(label)
                .font(.system(size: 12, weight: isActive || isHighlighted ? .bold : .medium, design: .monospaced))
                .foregroundColor(
                    isActive ? .black : (isHighlighted ? LogCamTheme.amber : .white.opacity(0.85))
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                    isActive
                        ? LogCamTheme.amber
                        : (isHighlighted ? LogCamTheme.amber.opacity(0.14) : Color.clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - Actions

    private func handleTapToFocus(at location: CGPoint, in size: CGSize) {
        let devicePoint = metalRenderer.devicePoint(forViewPoint: location, in: size)
        cameraEngine.focus(atDevicePoint: devicePoint, lockAfterFocus: false)
        Haptics.tap()

        let token = UUID()
        focusReticleToken = token
        withAnimation(.easeOut(duration: 0.14)) {
            focusReticlePoint = location
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if focusReticleToken == token {
                withAnimation(.easeIn(duration: 0.25)) {
                    focusReticlePoint = nil
                }
            }
        }
    }

    private func showToast(_ message: String, isError: Bool) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
            toastIsError = isError
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.25)) {
                    toastMessage = nil
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
