import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var cameraEngine = CameraEngine()
    @StateObject private var lutLoader = CubeLUTLoader()
    @StateObject private var metalRenderer = MetalCameraRenderer()
    @State private var showLUTImporter = false

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            MetalPreviewView(renderer: metalRenderer)
                .ignoresSafeArea()

            VStack {
                // Minimal top bar for Phase 3 verification
                HStack(spacing: 10) {
                    Text("\(cameraEngine.formatBadgeLabel) · \(cameraEngine.activePixelFormat.rawValue)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.9))

                    Spacer()

                    Button {
                        metalRenderer.isLogEnabled.toggle()
                    } label: {
                        Text("LOG")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(metalRenderer.isLogEnabled ? .black : .white.opacity(0.75))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                metalRenderer.isLogEnabled
                                    ? Color(red: 1.0, green: 0.78, blue: 0.0)
                                    : Color.white.opacity(0.18)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }

                    Button {
                        lutLoader.isLUTEnabled.toggle()
                        metalRenderer.isLUTEnabled = lutLoader.isLUTEnabled
                    } label: {
                        Text(lutLoader.isLUTEnabled ? "LUT ON" : "LUT OFF")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(lutLoader.isLUTEnabled ? .black : .white.opacity(0.75))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(lutLoader.isLUTEnabled ? Color.white : Color.white.opacity(0.18))
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }

                    Button {
                        showLUTImporter = true
                    } label: {
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(6)
                            .background(Color.white.opacity(0.18))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if cameraEngine.permissionDenied {
                    Text("Permiso de cámara denegado")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.red)
                        .padding(10)
                        .background(Color.black.opacity(0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if let error = cameraEngine.errorMessage ?? lutLoader.lastError {
                    Text(error)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                        .padding(10)
                        .background(Color.black.opacity(0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 24)
                }

                // Minimal bottom telemetry for Phase 3
                HStack(spacing: 16) {
                    Text(cameraEngine.isoLabel)
                    Text(cameraEngine.shutterLabel)
                    Text(cameraEngine.kelvinLabel)
                    Text(cameraEngine.focusModeState.rawValue)
                }
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.55))
                .clipShape(Capsule())
                .padding(.bottom, 20)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            cameraEngine.frameConsumer = metalRenderer
            metalRenderer.setLUT(lutLoader.selectedLUT)
            metalRenderer.isLUTEnabled = lutLoader.isLUTEnabled
            cameraEngine.requestPermissionsAndStart()
        }
        .onChange(of: cameraEngine.isNativeAppleLogActive) { isNative in
            metalRenderer.setInputIsNativeAppleLog(isNative)
        }
        .onChange(of: lutLoader.selectedLUT) { newLUT in
            metalRenderer.setLUT(newLUT)
        }
        .onDisappear {
            cameraEngine.stopSession()
        }
        .fileImporter(
            isPresented: $showLUTImporter,
            allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                lutLoader.importCubeFile(from: url)
            }
        }
    }
}

#Preview {
    ContentView()
}
