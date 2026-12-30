import Metal
import CoreVideo

/// 把相机帧 + 人像蒙版渲染成"人像卡通、背景原样"的处理帧
final class CartoonProcessor {

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let pipeline: MTLComputePipelineState
    private let sampler: MTLSamplerState

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(
            kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else { return nil }
        self.textureCache = cache

        guard let lib = device.makeDefaultLibrary(),
              let fn = lib.makeFunction(name: "cartoonKernel"),
              let ps = try? device.makeComputePipelineState(function: fn) else { return nil }
        self.pipeline = ps

        let d = MTLSamplerDescriptor()
        d.minFilter = .linear
        d.magFilter = .linear
        self.sampler = device.makeSamplerState(descriptor: d)!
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

    func render(_ input: CVPixelBuffer, mask: CVPixelBuffer?) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(input)
        let h = CVPixelBufferGetHeight(input)

        var out: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &out) == kCVReturnSuccess,
              let outBuffer = out,
              let inTex = texture(from: input),
              let outTex = texture(from: outBuffer),
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }

        let maskTex = mask.flatMap { texture(from: $0) }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(maskTex, index: 1)
        encoder.setTexture(outTex, index: 2)
        encoder.setSamplerState(sampler, index: 0)
        encoder.dispatchThreads(
            MTLSize(width: w, height: h, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return outBuffer
    }
}
