import Metal
import MetalKit
import UIKit
import CoreVideo

/// 头部替换渲染参数（与 Shaders.metal 中 AvatarParams 严格对齐，40 字节）
struct AvatarParams {
    var center = SIMD2<Float>(0, 0)      // 头部椭圆中心（像素，y 向下）
    var axes = SIMD2<Float>(0, 0)        // 头部椭圆半轴（像素）
    var roll: Float = 0                  // 头部旋转角（弧度）
    var avatarIndex: Float = 0           // 头像序号 0~7
    var pad0 = SIMD2<Float>(0, 0)
    var pad1 = SIMD2<Float>(0, 0)
}

/// 把相机帧渲染成"头像贴图替换 + 背景实景"的处理帧
final class CartoonProcessor {

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let pipeline: MTLComputePipelineState
    private let sampler: MTLSamplerState
    private let avatarTexture: MTLTexture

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
              let fn = lib.makeFunction(name: "avatarKernel"),
              let ps = try? device.makeComputePipelineState(function: fn) else { return nil }
        self.pipeline = ps
        guard let avatarTex = Self.loadAvatarTexture(device: device) else { return nil }
        self.avatarTexture = avatarTex

        let d = MTLSamplerDescriptor()
        d.minFilter = .linear
        d.magFilter = .linear
        self.sampler = device.makeSamplerState(descriptor: d)!
    }

    /// 从 bundle 加载头像图集（4 列 x 2 行，8 个头像）
    private static func loadAvatarTexture(device: MTLDevice) -> MTLTexture? {
        guard let img = UIImage(named: "AvatarAtlas") ?? UIImage(named: "AvatarAtlas.png"),
              let cg = img.cgImage else { return nil }
        let w = cg.width, h = cg.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data,
                            width: w, height: h,
                            bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        data.withUnsafeBytes {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h),
                        mipmapLevel: 0,
                        withBytes: $0.baseAddress!,
                        bytesPerRow: w * 4)
        }
        return tex
    }

    private func texture(from pixelBuffer: CVPixelBuffer,
                         _ format: MTLPixelFormat = .bgra8Unorm) -> MTLTexture? {
        var tex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            format,
            CVPixelBufferGetWidth(pixelBuffer),
            CVPixelBufferGetHeight(pixelBuffer),
            0,
            &tex)
        guard status == kCVReturnSuccess else { return nil }
        return tex.flatMap { CVMetalTextureGetTexture($0) }
    }

    func render(_ input: CVPixelBuffer, mask: CVPixelBuffer?,
                heads: [AvatarParams]) -> CVPixelBuffer? {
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

        // Vision 人像蒙版是单通道(OneComponent8)格式，必须用 r8Unorm 创建纹理
        let maskTex = mask.flatMap { texture(from: $0, .r8Unorm) }

        // 多人：最多 8 个头部，各自带 avatarIndex
        let maxHeads = 8
        var list = Array(heads.prefix(maxHeads))
        var count = Int32(list.count)
        if list.isEmpty { list = [AvatarParams()] }
        let bytes = list.withUnsafeBufferPointer { Data(buffer: $0) }
        bytes.withUnsafeBytes {
            encoder.setBytes($0.baseAddress!,
                             length: MemoryLayout<AvatarParams>.stride * list.count,
                             index: 0)
        }
        encoder.setBytes(&count, length: MemoryLayout<Int32>.stride, index: 1)

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(maskTex, index: 1)
        encoder.setTexture(avatarTexture, index: 2)
        encoder.setTexture(outTex, index: 3)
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
