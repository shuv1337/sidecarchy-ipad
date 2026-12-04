import CoreVideo
import Metal
import XCTest
@testable import Sidecarchy

final class ColorimetryRendererTests: XCTestCase {
    private func assertRGB(_ v: SIMD3<Float>, _ r: Float, _ g: Float, _ b: Float, accuracy: Float = 0.01, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(v.x, r, accuracy: accuracy, "R", file: file, line: line)
        XCTAssertEqual(v.y, g, accuracy: accuracy, "G", file: file, line: line)
        XCTAssertEqual(v.z, b, accuracy: accuracy, "B", file: file, line: line)
    }

    func testDefaultsToBT601LimitedRange() {
        let untagged = YCbCrColorimetry(matrixTag: nil, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(untagged, .default)
        XCTAssertEqual(untagged.matrix, .bt601)
        XCTAssertFalse(untagged.fullRange)
        XCTAssertEqual(YCbCrColorimetry(matrixTag: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), .default)
    }

    func testHonorsBT709AndFullRangeTags() {
        let bt709 = YCbCrColorimetry(matrixTag: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(bt709, YCbCrColorimetry(matrix: .bt709, fullRange: false))
        let full = YCbCrColorimetry(matrixTag: nil, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertEqual(full, YCbCrColorimetry(matrix: .bt601, fullRange: true))
        XCTAssertEqual(YCbCrColorimetry(matrixTag: kCVImageBufferYCbCrMatrix_ITU_R_2020 as String, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange).matrix, .bt2020)
    }

    func testReferenceColors() {
        let limited601 = YCbCrColorimetry.default
        assertRGB(limited601.rgb(y: 16, cb: 128, cr: 128), 0, 0, 0)
        assertRGB(limited601.rgb(y: 235, cb: 128, cr: 128), 1, 1, 1)
        // BT.601 limited 100% red ≈ (81, 90, 240).
        assertRGB(limited601.rgb(y: 81, cb: 90, cr: 240), 1, 0, 0, accuracy: 0.02)
        // BT.709 limited 100% red ≈ (63, 102, 240).
        assertRGB(YCbCrColorimetry(matrix: .bt709, fullRange: false).rgb(y: 63, cb: 102, cr: 240), 1, 0, 0, accuracy: 0.02)
        let full = YCbCrColorimetry(matrix: .bt601, fullRange: true)
        assertRGB(full.rgb(y: 0, cb: 128, cr: 128), 0, 0, 0)
        assertRGB(full.rgb(y: 255, cb: 128, cr: 128), 1, 1, 1)
        // The same code values decode differently under 601 vs 709 (matrix actually switches).
        XCTAssertGreaterThan(abs(limited601.rgb(y: 81, cb: 90, cr: 240).y - YCbCrColorimetry(matrix: .bt709, fullRange: false).rgb(y: 81, cb: 90, cr: 240).y), 0.05)
    }

    func testReadsMatrixAttachmentFromPixelBuffer() throws {
        let pb = try H264TestStream.makeNV12(width: 16, height: 16)
        XCTAssertEqual(YCbCrColorimetry(pixelBuffer: pb), .default)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        XCTAssertEqual(YCbCrColorimetry(pixelBuffer: pb).matrix, .bt709)
    }

    // MARK: GPU path (zero-copy texture cache + shader)

    private func render(y: UInt8, cb: UInt8, cr: UInt8, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, matrixTag: CFString? = nil) throws -> SIMD3<Float> {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let renderer = try XCTUnwrap(YCbCrRenderer(device: device), "renderer must build from the bundled Shaders.metal")
        let size = 32
        let pb = try H264TestStream.makeNV12(width: size, height: size, format: format)
        CVPixelBufferLockBaseAddress(pb, [])
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        for i in 0..<(CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * size) { yp[i] = y }
        let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * size / 2, by: 2) {
            cp[i] = cb
            cp[i + 1] = cr
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        if let matrixTag { CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, matrixTag, .shouldPropagate) }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let cb = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        try renderer.encode(pb, into: target, viewport: MTLViewport(originX: 0, originY: 0, width: Double(size), height: Double(size), znear: 0, zfar: 1), commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertNil(cb.error)
        var bgra = [UInt8](repeating: 0, count: 4)
        target.getBytes(&bgra, bytesPerRow: size * 4, from: MTLRegionMake2D(size / 2, size / 2, 1, 1), mipmapLevel: 0)
        return SIMD3(Float(bgra[2]), Float(bgra[1]), Float(bgra[0])) / 255
    }

    func testGPURendersBT601LimitedWhiteBlackRed() throws {
        assertRGB(try render(y: 235, cb: 128, cr: 128), 1, 1, 1, accuracy: 0.02)
        assertRGB(try render(y: 16, cb: 128, cr: 128), 0, 0, 0, accuracy: 0.02)
        assertRGB(try render(y: 81, cb: 90, cr: 240), 1, 0, 0, accuracy: 0.03)
    }

    func testGPUMatchesCPUReferenceForTaggedAndFullRangeBuffers() throws {
        let tagged = try render(y: 120, cb: 100, cr: 170, matrixTag: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let ref709 = YCbCrColorimetry(matrix: .bt709, fullRange: false).rgb(y: 120, cb: 100, cr: 170)
        assertRGB(tagged, ref709.x, ref709.y, ref709.z, accuracy: 0.02)

        let full = try render(y: 120, cb: 100, cr: 170, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let refFull = YCbCrColorimetry(matrix: .bt601, fullRange: true).rgb(y: 120, cb: 100, cr: 170)
        assertRGB(full, refFull.x, refFull.y, refFull.z, accuracy: 0.02)
    }

    func testRejectsNonBiPlanarBuffers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let renderer = try XCTUnwrap(YCbCrRenderer(device: device))
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 8, height: 8, mipmapped: false)
        desc.usage = .renderTarget
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let cb = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        XCTAssertThrowsError(try renderer.encode(try XCTUnwrap(pb), into: target, viewport: MTLViewport(originX: 0, originY: 0, width: 8, height: 8, znear: 0, zfar: 1), commandBuffer: cb)) {
            XCTAssertEqual($0 as? YCbCrRenderer.RenderError, .unsupportedPixelFormat(kCVPixelFormatType_32BGRA))
        }
    }
}
