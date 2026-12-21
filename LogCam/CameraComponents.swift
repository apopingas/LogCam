import SwiftUI
import UIKit

// MARK: - Accent Palette

enum LogCamTheme {
    static let amber = Color(red: 1.0, green: 0.78, blue: 0.0)
    static let surface = Color(white: 0.08)
    static let surfaceElevated = Color(white: 0.14)
    static let hairline = Color.white.opacity(0.14)
}

// MARK: - Haptic Feedback Helper

enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let selection = UISelectionFeedbackGenerator()

    static func tap() {
        light.impactOccurred(intensity: 0.7)
    }

    static func recordToggle() {
        medium.impactOccurred(intensity: 0.9)
    }

    static func tick() {
        selection.selectionChanged()
    }
}

// MARK: - Smooth Icon Orientation Observer (keeps viewfinder locked to portrait)

final class OrientationObserver: ObservableObject {
    @Published private(set) var iconAngle: Angle = .degrees(0)
    @Published private(set) var deviceOrientation: UIDeviceOrientation = .portrait

    private var observer: NSObjectProtocol?

    init() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        update(for: UIDevice.current.orientation)
        observer = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.update(for: UIDevice.current.orientation)
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private func update(for orientation: UIDeviceOrientation) {
        let angle: Double
        switch orientation {
        case .portrait:
            angle = 0
        case .landscapeLeft:
            angle = 90
        case .landscapeRight:
            angle = -90
        case .portraitUpsideDown:
            angle = 180
        default:
            return
        }
        deviceOrientation = orientation
        withAnimation(.easeInOut(duration: 0.25)) {
            iconAngle = .degrees(angle)
        }
    }
}

// MARK: - Active Manual Control Tab

enum CameraControlTab: String, Identifiable {
    case iso
    case shutter
    case whiteBalance
    case focus

    var id: String { rawValue }
}

// MARK: - Lightweight Luma Histogram View (drawn only when enabled)

struct HistogramView: View {
    let bins: [Float]

    var body: some View {
        Canvas { context, size in
            let count = bins.count
            guard count > 0 else { return }

            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))

            let stepX = size.width / CGFloat(max(1, count - 1))
            for i in 0..<count {
                let x = CGFloat(i) * stepX
                let h = CGFloat(min(max(bins[i], 0), 1)) * (size.height - 4)
                let y = size.height - h
                path.addLine(to: CGPoint(x: x, y: y))
            }

            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()

            context.fill(path, with: .color(.white.opacity(0.28)))

            var strokePath = Path()
            for i in 0..<count {
                let x = CGFloat(i) * stepX
                let h = CGFloat(min(max(bins[i], 0), 1)) * (size.height - 4)
                let y = size.height - h
                if i == 0 {
                    strokePath.move(to: CGPoint(x: x, y: y))
                } else {
                    strokePath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            context.stroke(strokePath, with: .color(LogCamTheme.amber.opacity(0.85)), lineWidth: 1.2)
        }
        .frame(width: 112, height: 48)
        .padding(6)
        .background(Color.black.opacity(0.55))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(LogCamTheme.hairline, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .allowsHitTesting(false)
    }
}

// MARK: - Touch-to-Focus Reticle View

struct FocusReticleView: View {
    let point: CGPoint
    let isLocked: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(isLocked ? LogCamTheme.amber : Color.white.opacity(0.9), lineWidth: 1.4)
                .frame(width: 68, height: 68)

            Circle()
                .fill(isLocked ? LogCamTheme.amber : Color.white)
                .frame(width: 4, height: 4)
        }
        .position(point)
        .allowsHitTesting(false)
    }
}

// MARK: - Minimalist Manual Control Drawer (Thumb Zone)

struct ManualControlPanel: View {
    let activeTab: CameraControlTab
    @ObservedObject var cameraEngine: CameraEngine
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            switch activeTab {
            case .iso:
                isoControls
            case .shutter:
                shutterControls
            case .whiteBalance:
                whiteBalanceControls
            case .focus:
                focusControls
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.76))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(LogCamTheme.hairline, lineWidth: 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 14)
    }

    // MARK: ISO

    private var isoControls: some View {
        VStack(spacing: 10) {
            headerRow(
                title: "ISO",
                value: "\(Int(cameraEngine.currentISO.rounded()))",
                isLocked: cameraEngine.isExposureLocked,
                lockAction: {
                    Haptics.tap()
                    cameraEngine.toggleExposureLock()
                }
            )

            Slider(
                value: Binding(
                    get: { Double(cameraEngine.currentISO) },
                    set: { cameraEngine.setISO(Float($0)) }
                ),
                in: Double(cameraEngine.minISO)...Double(max(cameraEngine.maxISO, cameraEngine.minISO + 1))
            )
            .tint(LogCamTheme.amber)
        }
    }

    // MARK: Shutter Speed

    private var shutterControls: some View {
        VStack(spacing: 10) {
            headerRow(
                title: "OBTURADOR",
                value: cameraEngine.shutterLabel,
                isLocked: cameraEngine.isExposureLocked,
                lockAction: {
                    Haptics.tap()
                    cameraEngine.toggleExposureLock()
                }
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ShutterPreset.allCases) { preset in
                        let isSelected = abs((1.0 / max(cameraEngine.currentShutterSeconds, 1e-6)) - preset.rawValue) < 1.5
                        Button {
                            Haptics.tick()
                            cameraEngine.setShutterPreset(preset)
                        } label: {
                            Text(preset.label)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(isSelected ? .black : .white.opacity(0.85))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(isSelected ? LogCamTheme.amber : Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    // MARK: White Balance (Kelvin)

    private var whiteBalanceControls: some View {
        VStack(spacing: 10) {
            headerRow(
                title: "BALANCE DE BLANCOS",
                value: cameraEngine.kelvinLabel,
                isLocked: cameraEngine.isWhiteBalanceLocked,
                lockAction: {
                    Haptics.tap()
                    cameraEngine.toggleWhiteBalanceLock()
                }
            )

            Slider(
                value: Binding(
                    get: { Double(cameraEngine.currentKelvin) },
                    set: { cameraEngine.setWhiteBalanceKelvin(Float($0)) }
                ),
                in: 2500...8000,
                step: 50
            )
            .tint(LogCamTheme.amber)

            HStack(spacing: 8) {
                ForEach([3200, 4300, 5600, 6500], id: \.self) { kelvin in
                    let isSelected = abs(Int(cameraEngine.currentKelvin.rounded()) - kelvin) < 100
                    Button {
                        Haptics.tick()
                        cameraEngine.setWhiteBalanceKelvin(Float(kelvin))
                    } label: {
                        Text("\(kelvin)K")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(isSelected ? .black : .white.opacity(0.8))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(isSelected ? LogCamTheme.amber : Color.white.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
        }
    }

    // MARK: Focus

    private var focusControls: some View {
        VStack(spacing: 10) {
            headerRow(
                title: "ENFOQUE",
                value: cameraEngine.focusModeState.rawValue,
                isLocked: cameraEngine.focusModeState != .auto,
                lockAction: {
                    Haptics.tap()
                    cameraEngine.toggleFocusLock()
                },
                lockedLabel: cameraEngine.focusModeState == .manual ? "MF" : "AF-L",
                unlockedLabel: "AF"
            )

            if cameraEngine.supportsManualFocus {
                HStack(spacing: 8) {
                    Image(systemName: "camera.macro")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.5))

                    Slider(
                        value: Binding(
                            get: { Double(cameraEngine.currentLensPosition) },
                            set: { cameraEngine.setManualFocus(lensPosition: Float($0)) }
                        ),
                        in: 0.0...1.0
                    )
                    .tint(LogCamTheme.amber)

                    Image(systemName: "mountain.2")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.5))
                }
            } else {
                Text("Enfoque manual no disponible en esta lente")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.white.opacity(0.5))
            }
        }
    }

    private func headerRow(
        title: String,
        value: String,
        isLocked: Bool,
        lockAction: @escaping () -> Void,
        lockedLabel: String = "MANUAL",
        unlockedLabel: String = "AUTO"
    ) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.55))

            Text(value)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(isLocked ? LogCamTheme.amber : .white)

            Spacer()

            Button(action: lockAction) {
                Text(isLocked ? lockedLabel : unlockedLabel)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(isLocked ? .black : .white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(isLocked ? LogCamTheme.amber : Color.white.opacity(0.15))
                    .clipShape(Capsule())
            }

            Button {
                Haptics.tap()
                onClose()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.6))
                    .padding(6)
            }
        }
    }
}

// MARK: - Compact LUT Picker Bottom Sheet

struct LUTSheetView: View {
    @ObservedObject var lutLoader: CubeLUTLoader
    let onImportTapped: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // Toggle bar: Live Preview LUT ON / OFF (never burned into recorded file)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Previsualización LUT")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.white)
                            Text("Solo en visor — la grabación queda en Log puro")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.white.opacity(0.45))
                        }
                        Spacer()
                        Toggle("", isOn: $lutLoader.isLUTEnabled)
                            .labelsHidden()
                            .tint(LogCamTheme.amber)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(LogCamTheme.surface)

                    List {
                        Section {
                            ForEach(lutLoader.availableLUTs) { item in
                                let isSelected = lutLoader.selectedLUT?.id == item.id
                                Button {
                                    Haptics.tick()
                                    lutLoader.selectedLUT = item
                                    lutLoader.isLUTEnabled = true
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .foregroundColor(isSelected ? LogCamTheme.amber : .white.opacity(0.35))
                                            .font(.system(size: 18))

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name)
                                                .font(.system(size: 14, weight: .medium))
                                                .foregroundColor(.white)
                                            Text("\(item.dimension)³ · \(item.isBuiltIn ? "Integrado" : "Importado")")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(.white.opacity(0.45))
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .listRowBackground(LogCamTheme.surface)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    if !item.isBuiltIn {
                                        Button(role: .destructive) {
                                            lutLoader.deleteLUT(item)
                                        } label: {
                                            Label("Eliminar", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("LUTS DISPONIBLES")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.45))
                        }

                        Section {
                            Button {
                                Haptics.tap()
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    onImportTapped()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundColor(LogCamTheme.amber)
                                    Text("Importar archivo .cube")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.white)
                                }
                            }
                            .listRowBackground(LogCamTheme.surface)
                        } footer: {
                            Text("También puedes copiar archivos .cube en Archivos → En mi iPhone → LogCam → LUTs.")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.white.opacity(0.4))
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("LUTs (.cube)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                        .foregroundColor(LogCamTheme.amber)
                        .fontWeight(.semibold)
                }
            }
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
    }
}
