import SwiftUI

struct ContentView: View {
    @StateObject private var cameraEngine = CameraEngine()

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 14) {
                HStack(spacing: 8) {
                    Text("LOG")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(red: 1.0, green: 0.78, blue: 0.0))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    Text("LogCam")
                        .font(.system(size: 20, weight: .semibold, design: .default))
                        .foregroundColor(.white)
                }

                Text("\(cameraEngine.formatBadgeLabel) · \(cameraEngine.activePixelFormat.rawValue) · \(cameraEngine.activeColorSpaceLabel)")
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))

                HStack(spacing: 14) {
                    Text(cameraEngine.isoLabel)
                    Text(cameraEngine.shutterLabel)
                    Text(cameraEngine.kelvinLabel)
                    Text(cameraEngine.focusModeState.rawValue)
                }
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.45))

                if cameraEngine.permissionDenied {
                    Text("Permiso de cámara denegado")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.red.opacity(0.85))
                } else if let error = cameraEngine.errorMessage {
                    Text(error)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.orange.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
        }
        .statusBarHidden(true)
        .onAppear {
            cameraEngine.requestPermissionsAndStart()
        }
        .onDisappear {
            cameraEngine.stopSession()
        }
    }
}

#Preview {
    ContentView()
}
