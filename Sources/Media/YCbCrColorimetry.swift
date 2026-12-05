import CoreVideo
import Foundation
import simd

/// YCbCr → RGB conversion parameters chosen per decoded pixel buffer.
///
/// Default is BT.601 limited ("video") range (WIRE-PROTOCOL.md §3); explicit
/// `kCVImageBufferYCbCrMatrixKey` tags (from the stream's VUI) switch to BT.709 / BT.2020, and a
/// full-range pixel format (`420f`) switches the range.
struct YCbCrColorimetry: Equatable, Sendable {
    enum Matrix: String, Sendable {
        case bt601, bt709, bt2020

        /// (Kr, Kb) luma coefficients.
        var coefficients: (kr: Float, kb: Float) {
            switch self {
            case .bt601: return (0.299, 0.114)
            case .bt709: return (0.2126, 0.0722)
            case .bt2020: return (0.2627, 0.0593)
            }
        }
    }

    var matrix: Matrix
    var fullRange: Bool

    static let `default` = YCbCrColorimetry(matrix: .bt601, fullRange: false)

    init(matrix: Matrix, fullRange: Bool) {
        self.matrix = matrix
        self.fullRange = fullRange
    }

    /// From the CoreVideo matrix tag (nil when untagged) and the buffer's pixel format.
    init(matrixTag: String?, pixelFormat: OSType) {
        if matrixTag == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
            matrix = .bt709
        } else if matrixTag == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
            matrix = .bt2020
        } else {
            matrix = .bt601
        }
        fullRange = Self.fullRangeFormats.contains(pixelFormat)
    }

    init(pixelBuffer: CVPixelBuffer) {
        let tag = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        self.init(matrixTag: tag, pixelFormat: CVPixelBufferGetPixelFormatType(pixelBuffer))
    }

    static let fullRangeFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ]

    /// Affine transform `rgb = M · (y, cb, cr, 1)` for normalized 8-bit texture samples.
    var transform: simd_float4x4 {
        let (kr, kb) = matrix.coefficients
        let kg = 1 - kr - kb
        // Expand to Y in [0, 1] and Cb/Cr in [-0.5, 0.5].
        let sy: Float, oy: Float, sc: Float
        if fullRange {
            sy = 1; oy = 0; sc = 1
        } else {
            sy = 255.0 / 219.0; oy = -16.0 / 219.0; sc = 255.0 / 224.0
        }
        let oc = -sc * 128.0 / 255.0
        let rCr = 2 * (1 - kr)
        let gCb = -2 * kb * (1 - kb) / kg
        let gCr = -2 * kr * (1 - kr) / kg
        let bCb = 2 * (1 - kb)
        return simd_float4x4(rows: [
            SIMD4(sy, 0, rCr * sc, oy + rCr * oc),
            SIMD4(sy, gCb * sc, gCr * sc, oy + (gCb + gCr) * oc),
            SIMD4(sy, bCb * sc, 0, oy + bCb * oc),
            SIMD4(0, 0, 0, 1),
        ])
    }

    /// CPU reference of the shader math for 8-bit code values (used by tests).
    func rgb(y: UInt8, cb: UInt8, cr: UInt8) -> SIMD3<Float> {
        let v = transform * SIMD4(Float(y) / 255, Float(cb) / 255, Float(cr) / 255, 1)
        return simd_clamp(SIMD3(v.x, v.y, v.z), SIMD3(repeating: 0), SIMD3(repeating: 1))
    }
}
