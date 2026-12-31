import MetalKit
import CoreVideo

/// 全屏预览：把最新处理帧画到屏幕
final class PreviewView: MTKView {

    private let previewDevice: MTLDevice
    private let previewQueue: MTLCommandQueue
    private let copyPipeline: MTLComputePipelineState
    private let sampler: MTLSamplerState
    private let textureCache: CVMetalTextureCache

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        let d = MTLCreateSystemDefaultDevice()!
        previewDevice = d
        previewQueue = d.makeCommandQueue()!

        let lib = d.makeDefaultLibrary()!
        let fn = lib.makeFunction(name: "coverCopyKernel")!
        copyPipeline = try! d.makeComputePipelineState(function: fn)

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sampler = d.makeSamplerState(descriptor: sd)!

        var cache: CVMetalTextureCache?
        _ = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, d, nil, &cache)
        textureCache = cache!

        super.init(frame: frameRect, device: d)

        self.isPaused = false
        self.enableSetNeedsDisplay = false
        self.framebufferOnly = false   // 需要往 drawable 写像素
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        self.delegate = self
        self.autoResizeDrawable = true
    }

    required init(coder: NSCoder) {
        fatalError("不支持")
    }

    private func texture(from pixelBuffer: CVPixelBuffer) -> MTLTexture? {
        var tex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            CVPixelBufferGetWidth(pixelBuffer),
            CVPixelBufferGetHeight(pixelBuffer),
            0,
            &tex)
        guard status == kCVReturnSuccess else { return nil }
        return tex.flatMap { CVMetalTextureGetTexture($0) }
    }
}

extension PreviewView: MTKViewDelegate {

    // 调试计数：draw调用 / 源纹理成功 / 目标纹理成功 / 走了清屏分支
    static var dbgDraw = 0
    static var dbgSrcOK = 0
    static var dbgDstOK = 0
    static var dbgClear = 0
    static var dbgLastStatus = -1

    static var debugString: String {
        "绘制:\(dbgDraw) 源纹理:\(dbgSrcOK) 目标:\(dbgDstOK) 清屏:\(dbgClear) 状态:\(dbgLastStatus)"
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        PreviewView.dbgDraw += 1
        CameraManager.shared.lock.lock()
        let latest = CameraManager.shared.latestProcessed
        CameraManager.shared.lock.unlock()

        guard let drawable = currentDrawable,
              let commandBuffer = previewQueue.makeCommandBuffer(),
              currentRenderPassDescriptor != nil else {
            PreviewView.dbgLastStatus = 1
            return
        }
        guard let latest, let src = texture(from: latest) else {
            // 还没有第一帧时清屏（encoder 必须正确 endEncoding，否则 commit 会触发断言）
            PreviewView.dbgClear += 1
            PreviewView.dbgLastStatus = 2
            if let rpd = currentRenderPassDescriptor,
               let rEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                rEncoder.endEncoding()
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }
        PreviewView.dbgSrcOK += 1
        guard let dst = currentRenderPassDescriptor?.colorAttachments[0].texture,
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            PreviewView.dbgLastStatus = 3
            return
        }
        PreviewView.dbgDstOK += 1

        encoder.setComputePipelineState(copyPipeline)
        encoder.setTexture(src, index: 0)
        encoder.setTexture(dst, index: 1)
        encoder.setSamplerState(sampler, index: 0)
        encoder.dispatchThreads(
            MTLSize(width: dst.width, height: dst.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
