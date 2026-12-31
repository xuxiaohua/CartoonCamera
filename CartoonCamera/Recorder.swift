import AVFoundation
import Photos
import Foundation

/// 录像器：把处理后的视频帧 + 音频写入 MOV，结束后保存到系统相册
final class Recorder: ObservableObject {

    static let shared = Recorder()

    @Published var isActive = false
    @Published var savedMessage: String?

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var sessionStart: CMTime?
    private var url: URL?
    private let lock = NSLock()
    // 调试：本次录制成功写入的视频帧数
    private(set) var videoFrames = 0

    func start() {
        lock.lock()
        url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Videos", isDirectory: true)
            .appendingPathComponent("卡通录像_\(Int(Date().timeIntervalSince1970)).mov")
        try? FileManager.default.createDirectory(
            at: url!.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = nil
        videoInput = nil
        audioInput = nil
        sessionStart = nil
        videoFrames = 0
        lock.unlock()

        DispatchQueue.main.async {
            self.isActive = true
            self.savedMessage = nil
        }
    }

    func appendVideo(_ pixelBuffer: CVPixelBuffer, at time: CMTime) {
        lock.lock()
        guard isActive else { lock.unlock(); return }

        // 拿到第一帧后才知道真实分辨率，延迟创建 writer
        if writer == nil {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard let u = url,
                  let w = try? AVAssetWriter(outputURL: u, fileType: .mov) else {
                lock.unlock(); return
            }

            let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height
            ])
            vIn.expectsMediaDataInRealTime = true

            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 44100
            ])
            aIn.expectsMediaDataInRealTime = true

            w.add(vIn)
            w.add(aIn)
            writer = w
            videoInput = vIn
            audioInput = aIn
        }

        guard let writer, let videoInput else { lock.unlock(); return }

        if sessionStart == nil {
            writer.startWriting()
            writer.startSession(atSourceTime: time)
            sessionStart = time
        }

        if videoInput.isReadyForMoreMediaData,
           let sb = makeSampleBuffer(from: pixelBuffer, time: time) {
            videoInput.append(sb)
            videoFrames += 1
        }
        lock.unlock()
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        guard isActive, let writer, let audioInput, let start = sessionStart else {
            lock.unlock(); return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if pts >= start, audioInput.isReadyForMoreMediaData {
            audioInput.append(sampleBuffer)
        }
        lock.unlock()
    }

    func stop() {
        lock.lock()
        guard isActive, let writer, let videoInput, let audioInput, let u = url else {
            isActive = false
            lock.unlock()
            DispatchQueue.main.async { self.isActive = false }
            return
        }
        isActive = false
        videoInput.markAsFinished()
        audioInput.markAsFinished()
        lock.unlock()

        DispatchQueue.main.async { self.isActive = false }

        writer.finishWriting {
            guard writer.status == .completed else {
                DispatchQueue.main.async {
                    self.savedMessage = "录制失败，请重试"
                }
                return
            }
            self.saveToPhotos(url: u)
        }
    }

    private func saveToPhotos(url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.savedMessage = "没有相册权限，视频已保留：\(url.lastPathComponent)"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, _ in
                DispatchQueue.main.async {
                    if ok {
                        let sizeMB = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Double).map { String(format: "%.2fMB", $0 / 1048576) } ?? "未知大小"
                        self.savedMessage = "已保存相册✓ \(sizeMB) 备份在文件App"
                    } else {
                        self.savedMessage = "保存到相册失败，视频备份在文件App-Videos"
                    }
                }
            }
        }
    }

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer,
                                  time: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format) == noErr,
            let format else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: time,
            decodeTimeStamp: CMTime.invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }
}
