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

                // 前/后摄像头切换（右上角）
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            camera.switchCamera()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundColor(.white)
                                .frame(width: 48, height: 48)
                                .background(Color.black.opacity(0.45), in: Circle())
                        }
                        .disabled(!camera.authorized)
                        .padding(.top, 8)
                        .padding(.trailing, 16)
                    }
                    Spacer()
                }

                VStack {
                Spacer()

                if !toast.isEmpty {
                    Text(toast)
                        .font(.footnote)
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 24)
                }

                HStack(spacing: 44) {
                    // 换头像按钮
                    Button {
                        camera.randomizeAvatar()
                        showToast("已随机换头像")
                    } label: {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 62, height: 62)
                            .background(Color.black.opacity(0.45), in: Circle())
                    }
                    .disabled(!camera.authorized)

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
                }
                .padding(.bottom, 48)
            }
        }
        .onAppear { camera.start() }
        .onChange(of: recorder.savedMessage) { newValue in
            guard let newValue, !newValue.isEmpty else { return }
            toast = newValue
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if toast == newValue { toast = "" }
            }
        }
        .statusBarHidden()
    }

    private func showToast(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if toast == text { toast = "" }
        }
    }
}

struct PreviewRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> PreviewView {
        PreviewView(frame: .zero, device: nil)
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
