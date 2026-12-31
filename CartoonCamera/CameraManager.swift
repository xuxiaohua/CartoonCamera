import AVFoundation
import Vision
import SwiftUI

/// 相机采集：视频帧 → 人像分割 → 卡通渲染；音频帧 → 录像器
final class CameraManager: NSObject, ObservableObject {

    static let shared = CameraManager()

    @Published var authorized = false
    @Published var denied = false

    let session = AVCaptureSession()

    private let videoQueue = DispatchQueue(label: "cartooncam.video")
    private let audioQueue = DispatchQueue(label: "cartooncam.audio")
    let lock = NSLock()
    private var processor: CartoonProcessor?
    var latestProcessed: CVPixelBuffer?
    private var started = false

    // 调试计数：采集帧数 / 渲染成功帧数
    private(set) var framesIn = 0
    private(set) var framesOut = 0

    /// 调试状态文本（定位黑屏断点用，修复后移除）
    var debugStatus: String {
        lock.lock()
        let fin = framesIn, fout = framesOut, hasLatest = (latestProcessed != nil)
        lock.unlock()
        return "采集:\(fin) 渲染:\(fout) 有帧:\(hasLatest ? 1 : 0) 处理器:\(processor != nil ? 1 : 0) 会话:\(session.isRunning ? 1 : 0)"
    }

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
        if let connection = videoOutput.connection(with: .video),
           connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }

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

    /// Vision 人像分割蒙版 + 人脸框（归一化，原点左下，已扩展包含头发/下巴）
    private func segment(_ pixelBuffer: CVPixelBuffer) -> (CVPixelBuffer?, SIMD4<Float>) {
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
        guard let face = (faceReq.results as? [VNFaceObservation])?.first else {
            // 没检测到脸：全部按实景处理
            return (mask, SIMD4<Float>(0, 0, 0, 0))
        }
        let b = face.boundingBox
        let w = min(b.width * 1.8, 1.0)
        let h = min(b.height * 1.5, 1.0)
        let xMin = max(b.midX - w / 2, 0)
        let xMax = min(b.midX + w / 2, 1)
        let yMin = max(b.midY - h / 2 - b.height * 0.05, 0)
        let yMax = min(b.midY + h / 2 + b.height * 0.35, 1)
        return (mask, SIMD4<Float>(Float(xMin), Float(yMin), Float(xMax), Float(yMax)))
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

        lock.lock()
        framesIn += 1
        lock.unlock()

        let (mask, headRect) = segment(pb)
        guard let rendered = processor?.render(pb, mask: mask, headRect: headRect) else { return }

        lock.lock()
        latestProcessed = rendered
        framesOut += 1
        lock.unlock()

        Recorder.shared.appendVideo(
            rendered,
            at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
