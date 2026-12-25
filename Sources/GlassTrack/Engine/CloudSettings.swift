import Foundation

/// What a job produces.
enum JobMode: String, CaseIterable, Identifiable, Codable {
    case track, cloud
    var id: String { rawValue }
    var title: String { self == .track ? "Camera track" : "Point cloud" }
    var symbol: String { self == .track ? "video" : "circle.grid.3x3.fill" }
}

enum CloudDetail: String, CaseIterable, Identifiable, Codable {
    case draft, standard, fine, maximum
    var id: String { rawValue }
    var title: String {
        switch self {
        case .draft: "Draft"
        case .standard: "Standard"
        case .fine: "Fine"
        case .maximum: "Maximum"
        }
    }
    var subtitle: String {
        switch self {
        case .draft: "Quick look at coverage"
        case .standard: "Good for most scenes"
        case .fine: "Small detail, about 3× slower"
        case .maximum: "Full HD depth, slowest"
        }
    }
    var symbol: String {
        switch self {
        case .draft: "hare"
        case .standard: "dial.medium"
        case .fine: "sparkles"
        case .maximum: "diamond"
        }
    }
    /// Longest edge of the depth maps.
    var maxEdge: Int {
        switch self {
        case .draft: 640
        case .standard: 960
        case .fine: 1440
        case .maximum: 1920
        }
    }
}

enum CloudPrecision: String, CaseIterable, Identifiable, Codable {
    case loose, normal, strict
    var id: String { rawValue }
    var title: String {
        switch self {
        case .loose: "Fuller"
        case .normal: "Balanced"
        case .strict: "Cleaner"
        }
    }
}

enum CloudReach: String, CaseIterable, Identifiable, Codable {
    case everything, scene, subject
    var id: String { rawValue }
    var title: String {
        switch self {
        case .everything: "Everything"
        case .scene: "Scene"
        case .subject: "Subject"
        }
    }
    /// Farthest depth kept, as a multiple of each frame's median depth.
    var farLimit: Float? {
        switch self {
        case .everything: nil
        case .scene: 3
        case .subject: 1.4
        }
    }
}

enum CloudCleanup: String, CaseIterable, Identifiable, Codable {
    case off, light, strong
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Off"
        case .light: "Light"
        case .strong: "Strong"
        }
    }
    var minNeighbours: Int {
        switch self {
        case .off: 0
        case .light: 10
        case .strong: 26
        }
    }
}

struct CloudSettings: Codable, Equatable {
    var detail: CloudDetail = .standard
    var maxPoints = 2_000_000
    var spacing = 1.0                 // multiple of the automatic point spacing
    var minViews = 3                  // frames that must agree on a point
    var neighbours = 8                // frames compared with each frame
    var precision: CloudPrecision = .normal
    var reach: CloudReach = .everything
    var cleanup: CloudCleanup = .light
    var trimFlat = true               // skip plain areas such as sky, and the rim they leave on edges
    var refine = true                 // second pass that checks depth maps against each other
    var yUp = false                   // exported files only; Blender scenes are always Z up
    var exportLAS = false
    var exportXYZ = false
    var mesh = false
    var meshDetail = 10               // Poisson octree depth

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CloudSettings()
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        detail = v(.detail, d.detail)
        maxPoints = v(.maxPoints, d.maxPoints)
        spacing = v(.spacing, d.spacing)
        minViews = v(.minViews, d.minViews)
        neighbours = v(.neighbours, d.neighbours)
        precision = v(.precision, d.precision)
        reach = v(.reach, d.reach)
        cleanup = v(.cleanup, d.cleanup)
        trimFlat = v(.trimFlat, d.trimFlat)
        refine = v(.refine, d.refine)
        yUp = v(.yUp, d.yUp)
        exportLAS = v(.exportLAS, d.exportLAS)
        exportXYZ = v(.exportXYZ, d.exportXYZ)
        mesh = v(.mesh, d.mesh)
        meshDetail = v(.meshDetail, d.meshDetail)
    }

    var engineOptions: DenseReconstructor.Options {
        var o = DenseReconstructor.Options()
        o.maxEdge = detail.maxEdge
        o.iterations = detail == .draft ? 4 : 5
        o.sourceCount = neighbours
        o.minViews = min(minViews, neighbours + 1)
        o.minTexture = trimFlat ? 2.5e-5 : 0
        o.geometric = refine
        o.maxPoints = maxPoints
        o.spacing = Float(spacing)
        o.farLimit = reach.farLimit
        o.minNeighbours = cleanup.minNeighbours
        switch precision {
        case .loose: (o.maxCost, o.maxDepthError, o.maxPixelError, o.minNormalDot) = (0.7, 0.02, 3, 0.6)
        case .normal: (o.maxCost, o.maxDepthError, o.maxPixelError, o.minNormalDot) = (0.5, 0.01, 2, 0.8)
        case .strict: (o.maxCost, o.maxDepthError, o.maxPixelError, o.minNormalDot) = (0.35, 0.005, 1, 0.88)
        }
        return o
    }
}
