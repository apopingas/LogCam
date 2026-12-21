import SwiftUI

struct ContentView: View {
    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 12) {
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

                Text("Apple Log · Metal LUT · 10-bit HEVC")
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundColor(.white.opacity(0.45))
            }
        }
        .statusBarHidden(true)
    }
}

#Preview {
    ContentView()
}
