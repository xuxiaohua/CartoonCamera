import AVFoundation
import Vision
import SwiftUI
import QuartzCore

/// 相机采集：视频帧 → 人像分割 + 人脸检测 → 头像替换渲染；音频帧 → 录像器
final class CameraManager: NSObject, ObservableObject {

    static let shared = CameraManager()

    @Published var authorized = false
    @Published var denied = false
    @Published var usingFront = false

    let session = AVCaptureSession()

    private let videoQueue = DispatchQueue(label: "cartooncam.video")
    private let audioQueue = DispatchQueue(label: "cartooncam.audio")
    let lock = NSLock()
    private var processor: CartoonProcessor?
    var latestProcessed: CVPixelBuffer?
    private var started = false
    private var videoOutput: AVCaptureVideoDataOutput?

    /// 多人头像追踪：按人脸位置匹配，保证每个人头像稳定且互不相同
    private struct AvatarTrack {
        var center: CGPoint    // 归一化坐标（y 向上）
        var index: Int         // 分配的头像序号
        var lastSeen: Double   // 最后出现时间（秒）
    }
    private var tracks: [AvatarTrack] = []
    private let tracksLock = NSLock()

    func start() {
        guard !started else { return }
        started = true

        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoOK in
            guard let self else { return }
            AVCaptureDevice.requestAccess(for: .audio) { audioOK in
                DispatchQueue.main.async {
                    if videoOK {
                        self.authorized = true
                        self.configureAndRun()
                    } else {
                        self.denied = true
                    }
                }
                if !audioOK { /* 无麦克风也能录，只是无声 */ }
            }
        }
    }

    /// 随机换头像（清空追踪 → 所有人下一帧重新随机分配不同头像）
    func randomizeAvatar() {
        tracksLock.lock()
        tracks = []
        tracksLock.unlock()
    }

    /// 前/后摄像头切换
    func switchCamera() {
        let newPos: AVCaptureDevice.Position = usingFront ? .back : .front
        guard let oldInput = session.inputs.first(where: {
            ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.video) == true
        }) as? AVCaptureDeviceInput else { return }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: newPos),
              let newInput = try? AVCaptureDeviceInput(device: device) else { return }

        session.beginConfiguration()
        // 必须先移除旧视频输入，再检查/添加新输入（会话同一时间只挂一个视频输入）
        session.removeInput(oldInput)
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            usingFront = (newPos == .front)
        } else {
            // 失败回滚，保证不黑屏
            session.addInput(oldInput)
        }
        session.commitConfiguration()
        configureConnection()
    }

    /// 新连接的方向与镜像设置（切换摄像头后连接对象会重建，必须重新配置）
    private func configureConnection() {
        guard let connection = videoOutput?.connection(with: .video) else { return }
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = usingFront
        }
    }

    private func configureAndRun() {
        processor = CartoonProcessor()
        session.sessionPreset = .hd1280x720

        session.beginConfiguration()

        guard
            let videoDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
            session.canAddInput(videoInput)
        else { session.commitConfiguration(); return }
        session.addInput(videoInput)

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }
        self.videoOutput = videoOutput
        if let connection = videoOutput.connection(with: .video),
           connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        configureConnection()

        if let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            session.addInput(audioInput)
        }

        let audioOutput = AVCaptureAudioDataOutput()
        audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
        if session.canAddOutput(audioOutput) {
            session.addOutput(audioOutput)
        }

        session.commitConfiguration()

        videoQueue.async { [weak self] in
            try? AVAudioSession.sharedInstance().setCategory(
                .playAndRecord, mode: .videoRecording)
            self?.session.startRunning()
        }
    }

    /// Vision 人像分割蒙版 + 多人脸框（每人分配稳定且不同的头像）
    private func segment(_ pixelBuffer: CVPixelBuffer) -> (CVPixelBuffer?, [AvatarParams]) {
        let seg = VNGeneratePersonSegmentationRequest()
        // 枚举原始值: 0=fast, 1=medium, 2=accurate（避免 SDK 枚举名变更导致编译失败）
        if let level = VNGeneratePersonSegmentationRequest.QualityLevel(rawValue: 1) {
            seg.qualityLevel = level
        }
        seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let faceReq = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        try? handler.perform([seg, faceReq])

        let mask = (seg.results as? [VNPixelBufferObservation])?.first?.pixelBuffer

        let w = Float(CVPixelBufferGetWidth(pixelBuffer))
        let h = Float(CVPixelBufferGetHeight(pixelBuffer))
        let faces = ((faceReq.results as? [VNFaceObservation]) ?? []).prefix(8)
        guard !faces.isEmpty else {
            return (mask, [])
        }

        let now = CACurrentMediaTime()
        tracksLock.lock()
        var assigned = Set<Int>()
        var usedIndex = Set<Int>(tracks.map(\.index))
        var result: [AvatarParams] = []

        for face in faces {
            let b = face.boundingBox
            let c = CGPoint(x: b.midX, y: b.midY)

            // 按位置匹配上一帧的追踪（同一人保持同一头像）
            var best = -1
            var bestDist = 0.15
            for (i, t) in tracks.enumerated() where !assigned.contains(i) {
                let d = hypot(t.center.x - c.x, t.center.y - c.y)
                if d < bestDist { best = i; bestDist = d }
            }

            let avatarIdx: Int
            if best >= 0 {
                assigned.insert(best)
                avatarIdx = tracks[best].index
            } else {
                // 新面孔：分配一个当前没人用的随机头像
                let free = Array(0..<24).filter { !usedIndex.contains($0) }
                avatarIdx = free.isEmpty ? Int.random(in: 0..<24)
                                         : free.randomElement()!
                usedIndex.insert(avatarIdx)
            }

            // 检测框扩展：横 1.8 / 竖 1.5，上移包住头发，略含下巴
            let bw = min(b.width * 1.8, 1.0)
            let bh = min(b.height * 1.5, 1.0)
            let xMin = max(b.midX - bw / 2, 0)
            let xMax = min(b.midX + bw / 2, 1)
            let yMin = max(b.midY - bh / 2 - b.height * 0.05, 0)
            let yMax = min(b.midY + bh / 2 + b.height * 0.35, 1)

            // 归一化（y 向上）→ 像素（y 向下）
            let cx = Float((xMin + xMax) / 2) * w
            let cy = (1 - Float((yMin + yMax) / 2)) * h
            var p = AvatarParams()
            p.center = SIMD2<Float>(cx, cy)
            p.axes = SIMD2<Float>(Float(xMax - xMin) / 2 * w,
                                  Float(yMax - yMin) / 2 * h * 0.95)
            // Vision roll（视觉逆时针）。若真机上旋转方向相反，把符号取反即可
            p.roll = -(face.roll?.floatValue ?? 0)
            p.avatarIndex = Float(avatarIdx)
            result.append(p)
        }

        // 更新追踪列表：本帧检测到的（新位置）+ 短暂丢失的（0.4s 内保留，防检测抖动换头像）
        var newTracks: [AvatarTrack] = []
        for p in result {
            let c = CGPoint(x: CGFloat(p.center.x / w), y: CGFloat(1 - p.center.y / h))
            newTracks.append(AvatarTrack(center: c, index: Int(p.avatarIndex),
                                         lastSeen: now))
        }
        for (i, t) in tracks.enumerated() where !assigned.contains(i) && now - t.lastSeen < 0.4 {
            newTracks.append(AvatarTrack(center: t.center, index: t.index, lastSeen: t.lastSeen))
        }
        tracks = newTracks
        tracksLock.unlock()

        return (mask, result)
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate,
                         AVCaptureAudioDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            Recorder.shared.appendAudio(sampleBuffer)
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let (mask, heads) = segment(pb)
        guard let rendered = processor?.render(pb, mask: mask, heads: heads) else { return }

        lock.lock()
        latestProcessed = rendered
        lock.unlock()

        Recorder.shared.appendVideo(
            rendered,
            at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
