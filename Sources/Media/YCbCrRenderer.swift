import CoreVideo
import Foundation
import Metal
import simd

/// Zero-copy NV12 → RGB renderer: wraps the decoder's IOSurface planes as Metal textures through a
/// `CVMetalTextureCache` (Y as `r8Unorm`, CbCr as `rg8Unorm`) and converts in the fragment shader.
final class YCbCrRenderer {
    enum RenderError: Error, Equatable {
        case unsupportedPixelFormat(OSType)
        case textureCache(CVReturn)
        case commandBuffer
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let colorPixelFormat: MTLPixelFormat
    private let pipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    /// Colorimetry of the most recent frame (exposed for diagnostics).
    private(set) var lastColorimetry: YCbCrColorimetry = .default
    /// The most recently committed command buffer (to drain GPU work before backgrounding).
    private(set) var lastCommittedCommandBuffer: MTLCommandBuffer?

    static let supportedFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    init?(device: MTLDevice, colorPixelFormat: MTLPixelFormat = .bgra8Unorm) {
        guard let queue = device.makeCommandQueue(),
              let library = try? device.makeDefaultLibrary(bundle: Bundle(for: YCbCrRenderer.self)),
              let vertex = library.makeFunction(name: "sidecarchy_quad_vertex"),
              let fragment = library.makeFunction(name: "sidecarchy_ycbcr_fragment")
        else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "Sidecarchy YCbCr"
        desc.vertexFunction = vertex
        desc.fragmentFunction = fragment
        desc.colorAttachments[0].pixelFormat = colorPixelFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        self.device = device
        commandQueue = queue
        self.colorPixelFormat = colorPixelFormat
        self.pipeline = pipeline
        textureCache = cache
    }

    /// Encodes a clear-to-black pass that draws `pixelBuffer` into `viewport` of `target`.
    ///
    /// Both `CVMetalTexture` wrappers and the `CVPixelBuffer` are retained by the command buffer's
    /// completion handler, so the IOSurface cannot be recycled by the decoder while the GPU reads it.
    func encode(
        _ pixelBuffer: CVPixelBuffer,
        into target: MTLTexture,
        viewport: MTLViewport,
        commandBuffer: MTLCommandBuffer
    ) throws {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard Self.supportedFormats.contains(format), CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else {
            throw RenderError.unsupportedPixelFormat(format)
        }
        let luma = try texture(pixelBuffer, plane: 0, format: .r8Unorm)
        let chroma = try texture(pixelBuffer, plane: 1, format: .rg8Unorm)
        guard let lumaTexture = CVMetalTextureGetTexture(luma), let chromaTexture = CVMetalTextureGetTexture(chroma) else {
            throw RenderError.textureCache(kCVReturnError)
        }
        let colorimetry = YCbCrColorimetry(pixelBuffer: pixelBuffer)
        lastColorimetry = colorimetry
        var transform = colorimetry.transform

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { throw RenderError.commandBuffer }
        encoder.label = "Sidecarchy video"
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(viewport)
        encoder.setFragmentTexture(lumaTexture, index: 0)
        encoder.setFragmentTexture(chromaTexture, index: 1)
        encoder.setFragmentBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let retained = RetainedFrameResources(textures: [luma, chroma], pixelBuffer: pixelBuffer)
        commandBuffer.addCompletedHandler { _ in
            retained.release()
        }
    }

    /// Encodes a plain black clear (no video yet).
    func encodeClear(into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
    }

    /// Commits `commandBuffer` and remembers it as the newest submitted GPU work.
    func commit(_ commandBuffer: MTLCommandBuffer) {
        commandBuffer.commit()
        lastCommittedCommandBuffer = commandBuffer
    }

    /// Blocks until the newest committed command buffer has been scheduled on the GPU (so no
    /// submission is still pending when the app enters the background), then waits at most
    /// `completionBudget` for it to finish. Command buffers on one queue execute in order, so
    /// this covers every earlier buffer too.
    func drainSubmittedWork(completionBudget: TimeInterval = 0.1) {
        guard let commandBuffer = lastCommittedCommandBuffer else { return }
        commandBuffer.waitUntilScheduled()
        let deadline = Date().addingTimeInterval(completionBudget)
        while commandBuffer.status.rawValue < MTLCommandBufferStatus.completed.rawValue, Date() < deadline {
            usleep(1000)
        }
    }

    func flushTextureCache() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    private func texture(_ pixelBuffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) throws -> CVMetalTexture {
        var out: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            format,
            CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
            CVPixelBufferGetHeightOfPlane(pixelBuffer, plane),
            plane,
            &out
        )
        guard status == kCVReturnSuccess, let out else { throw RenderError.textureCache(status) }
        return out
    }
}

/// Keeps a frame's texture wrappers and backing pixel buffer alive until GPU completion.
private final class RetainedFrameResources: @unchecked Sendable {
    private var textures: [CVMetalTexture]?
    private var pixelBuffer: CVPixelBuffer?

    init(textures: [CVMetalTexture], pixelBuffer: CVPixelBuffer) {
        self.textures = textures
        self.pixelBuffer = pixelBuffer
    }

    func release() {
        textures = nil
        pixelBuffer = nil
    }
}
