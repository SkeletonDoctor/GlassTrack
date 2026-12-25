import Foundation
import simd

/// The solved cameras and feature points, as shown in the 3D view.
struct SparseModel {
    struct Camera {
        var center: SIMD3<Float>
        var rotation: simd_float3x3   // camera -> world
        var name: String
        var meanError: Float? = nil   // mean reprojection error (px) of this frame's 3D points
        var observations: Int = 0     // number of tracked points seen in this frame
    }

    let id = UUID()              // tells the 3D view when the model has changed
    var cameras: [Camera] = []
    var points: [SIMD3<Float>] = []
    var colors: [SIMD3<Float>] = []

    /// Rotation that maps the average camera "up" to +Y (SceneKit's up axis).
    var alignment: simd_float3x3 {
        var up = SIMD3<Float>(0, 0, 0)
        for c in cameras { up += c.rotation * SIMD3(0, -1, 0) }
        guard simd_length(up) > 1e-6 else { return matrix_identity_float3x3 }
        let q = simd_quatf(from: simd_normalize(up), to: SIMD3(0, 1, 0))
        return simd_float3x3(q)
    }
}

/// Reads the number of registered images from a binary model (images.bin starts with a uint64 count).
func registeredImageCount(inBinaryModel dir: URL) -> Int {
    guard let h = try? FileHandle(forReadingFrom: dir.appendingPathComponent("images.bin")),
          let d = try? h.read(upToCount: 8), d.count == 8 else { return 0 }
    try? h.close()
    return Int(d.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
}
