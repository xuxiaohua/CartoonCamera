import SwiftUI

@main
struct CartoonCameraApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @ObservedObject private var camera = CameraManager.shared
    @ObservedObject private var recorder = Recorder.shared
    @State private var toast = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.authorized {
                PreviewRepresentable()
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Text(camera.denied
                         ? "相机权限被拒绝\n请到 设置 → 卡通摄像机 打开相机权限"
                         : "正在请求相机权限…")
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .font(.body)
                }
            }

            VStack {
                Spacer()

                // 调试状态条（定位黑屏用，修复后移除）
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(camera.debugStatus + "\n" + PreviewView.debugString)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.yellow)
                        .multilineTextAlignment(.center)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .background(Color.black.opacity(0.5))
                }

                if !toast.isEmpty {
                    Text(toast)
                        .font(.footnote)
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 16)
                }

                // 录制按钮
                Button {
                    if recorder.isActive {
                        recorder.stop()
                    } else {
                        recorder.start()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .stroke(recorder.isActive ? Color.red : Color.white,
                                    lineWidth: 5)
                            .frame(width: 76, height: 76)
                        if recorder.isActive {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.red)
                                .frame(width: 30, height: 30)
                        } else {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 58, height: 58)
                        }
                    }
                }
                .disabled(!camera.authorized)
                .padding(.bottom, 48)
            }
        }
        .onAppear { camera.start() }
        .onChange(of: recorder.savedMessage) { newValue in
            guard let newValue, !newValue.isEmpty else { return }
            toast = newValue
            // 几秒后自动隐藏提示
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if toast == newValue { toast = "" }
            }
        }
        .statusBarHidden()
    }
}

struct PreviewRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> PreviewView {
        PreviewView(frame: .zero, device: nil)
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
