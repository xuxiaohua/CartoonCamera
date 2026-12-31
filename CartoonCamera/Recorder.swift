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
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cartoon_\(Int(Date().timeIntervalSince1970))_\(Int.random(in: 0...9999)).mov")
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
                        // 立刻回查相册：确认资产真的入库了
                        let opts = PHFetchOptions()
                        opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
                        let count = PHAsset.fetchAssets(with: opts).count
                        self.savedMessage = "已保存✓ 视频\(self.videoFrames)帧 \(sizeMB) 相册视频共\(count)条"
                    } else {
                        self.savedMessage = "保存到相册失败"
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
