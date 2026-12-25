import SceneKit
import simd
import SwiftUI

/// The solved scene: feature points or the dense cloud, ground grid, camera path, and the
/// current frame's picture standing inside its own frustum.
struct SceneCanvas: NSViewRepresentable {
    struct Look: Equatable {
        var coloring: CloudColoring = .photo
        var pointScale = 1.0
        var grid = true
        var cameras = true
        var edit = CloudEdit()
        var cropBox = false
    }

    var model: SparseModel
    var cloud: DenseCloud?
    var info: CloudInfo?
    var footage: FootageTrack?
    var frame = 0
    var look = Look()
    var viewpoint: Viewpoint = .overview
    var viewpointToken = 0
    var interactive = true
    var bottomInset: CGFloat = 0       // height covered by the timeline

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .clear
        v.antialiasingMode = .multisampling4X
        v.allowsCameraControl = interactive
        v.defaultCameraController.interactionMode = .orbitTurntable
        v.defaultCameraController.inertiaEnabled = true
        context.coordinator.attach(v)
        context.coordinator.apply(self)
        v.setAccessibilityLabel("3D view of the solved scene")
        return v
    }

    func updateNSView(_ v: SCNView, context: Context) { context.coordinator.apply(self) }

    /// Small previews must not swallow clicks meant for the button around them.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SCNView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 300, height: 180))
    }

    @MainActor
    final class Coordinator {
        private weak var view: SCNView?
        private let scene = SCNScene()
        private let pointNode = SCNNode(), gridNode = SCNNode(), pathNode = SCNNode(), boxNode = SCNNode()
        private let currentNode = SCNNode(), pictureNode = SCNNode(), viewer = SCNNode()
        private var shown: SceneCanvas?
        private var building: Task<Void, Never>?

        // Solve coordinates -> view: rotate upright, centre on the median point, scale to a common size.
        private var rotation = matrix_identity_float3x3
        private var center = SIMD3<Float>.zero
        private var scale: Float = 1
        private var bounds: CloudBounds?
        private var floor: Float = -2

        private func place(_ p: SIMD3<Float>) -> SIMD3<Float> { (rotation * p - center) * scale }

        func attach(_ v: SCNView) {
            view = v
            v.scene = scene
            scene.background.contents = NSColor.clear
            for n in [gridNode, pointNode, pathNode, boxNode, currentNode, viewer] { scene.rootNode.addChildNode(n) }
            currentNode.addChildNode(pictureNode)
            gridNode.renderingOrder = -1
            let c = SCNCamera()
            c.zNear = 0.01; c.zFar = 400; c.fieldOfView = 42
            viewer.camera = c
            v.pointOfView = viewer
        }

        func apply(_ new: SceneCanvas) {
            let old = shown
            shown = new
            let newModel = old?.model.id != new.model.id
            let newCloud = old?.cloud?.id != new.cloud?.id || old?.info != new.info
            if newModel || newCloud { frameScene(new) }
            if newModel || newCloud { buildPath(new) }
            if newModel || newCloud || old?.look.coloring != new.look.coloring || old?.look.edit != new.look.edit {
                rebuildPoints(new)
            } else if old?.look.pointScale != new.look.pointScale, let e = pointNode.geometry?.elements.first {
                size(e, new)
            }
            gridNode.isHidden = !new.look.grid
            pathNode.isHidden = !new.look.cameras
            currentNode.isHidden = !new.look.cameras
            if newCloud || old?.look.cropBox != new.look.cropBox || old?.look.edit != new.look.edit { buildBox(new) }
            if newModel || newCloud || old?.frame != new.frame || old?.footage !== new.footage { showFrame(new) }
            if old == nil || old?.viewpointToken != new.viewpointToken || ((newModel || newCloud) && view?.pointOfView === viewer) { move(new) }   // keep fitting until the user takes over
        }

        // MARK: Placement

        private func frameScene(_ c: SceneCanvas) {
            rotation = c.info.map { CloudInfo.viewer * $0.matrix.rotationOnly } ?? c.model.alignment
            let step = max(1, c.model.points.count / 8000)
            var pts = stride(from: 0, to: c.model.points.count, by: step).map { rotation * c.model.points[$0] }
            if pts.isEmpty { pts = c.model.cameras.map { rotation * $0.center } }
            guard !pts.isEmpty else { return }
            func median(_ v: [Float]) -> Float { v.sorted()[v.count / 2] }
            center = SIMD3(median(pts.map(\.x)), median(pts.map(\.y)), median(pts.map(\.z)))
            scale = 3 / max(median(pts.map { simd_length($0 - center) }), 1e-6)
            if let info = c.info, info.levelled {
                floor = simd_dot(rotation * (info.matrix.inverse.apply(.zero)) - center, SIMD3(0, 1, 0)) * scale
            } else {
                floor = (pts.map(\.y).sorted()[pts.count / 25] - center.y) * scale
            }
            bounds = c.cloud.map { CloudBounds($0, rotation: rotation) }
            var v: [SIMD3<Float>] = []
            for k in -20...20 {
                let t = Float(k)
                v += [SIMD3(t, floor, -20), SIMD3(t, floor, 20), SIMD3(-20, floor, t), SIMD3(20, floor, t)]
            }
            gridNode.geometry = Self.lines(v, .white.withAlphaComponent(0.09))
        }

        // MARK: Points

        private func size(_ e: SCNGeometryElement, _ c: SceneCanvas) {
            let k = CGFloat(c.look.pointScale)
            if let cloud = c.cloud {
                e.pointSize = CGFloat(cloud.spacing * scale) * 1.7 * k
                e.minimumPointScreenSpaceRadius = 0.7 * k
                e.maximumPointScreenSpaceRadius = 14 * k
            } else {
                e.pointSize = 3.2 * k
                e.minimumPointScreenSpaceRadius = (c.interactive ? 1.5 : 1) * k
                e.maximumPointScreenSpaceRadius = (c.interactive ? 3.8 : 1.6) * k
            }
        }

        private func rebuildPoints(_ c: SceneCanvas) {
            building?.cancel()
            let r = rotation, m = center, s = scale, b = bounds
            building = Task { [weak self] in
                let made = await Task.detached(priority: .userInitiated) { () -> (Data, Data, Int)? in
                    Self.vertices(c, r, m, s, b)
                }.value
                guard !Task.isCancelled, let self, let (vertices, colors, count) = made else { return }
                guard count > 0 else { pointNode.geometry = nil; return }
                func source(_ d: Data, _ kind: SCNGeometrySource.Semantic) -> SCNGeometrySource {
                    SCNGeometrySource(data: d, semantic: kind, vectorCount: count, usesFloatComponents: true,
                                      componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
                }
                let e = SCNGeometryElement(data: nil, primitiveType: .point, primitiveCount: count, bytesPerIndex: 0)
                size(e, shown ?? c)
                let g = SCNGeometry(sources: [source(vertices, .vertex), source(colors, .color)], elements: [e])
                g.firstMaterial?.lightingModel = .constant
                pointNode.geometry = g
            }
        }

        nonisolated private static func vertices(_ c: SceneCanvas, _ r: simd_float3x3, _ center: SIMD3<Float>, _ scale: Float,
                                                 _ bounds: CloudBounds?) -> (Data, Data, Int)? {
            var pos: [Float] = [], col: [Float] = []
            func add(_ p: SIMD3<Float>, _ rgb: SIMD3<Float>) {
                pos.append(p.x); pos.append(p.y); pos.append(p.z)
                // SceneKit expects linear colour.
                for k in 0..<3 { let v = min(1, max(0, rgb[k])); col.append(v * v * (0.8 + 0.2 * v)) }
            }
            func ramp(_ t: Float) -> SIMD3<Float> {
                let stops: [SIMD3<Float>] = [SIMD3(0.23, 0.32, 0.75), SIMD3(0.2, 0.7, 0.75), SIMD3(0.6, 0.85, 0.4), SIMD3(1, 0.75, 0.25), SIMD3(0.95, 0.35, 0.25)]
                let x = min(0.9999, max(0, t)) * 4, i = Int(x)
                return stops[i] + (stops[i + 1] - stops[i]) * (x - Float(i))
            }
            if let cloud = c.cloud, let b = bounds {
                let keep = cloud.indices(for: c.look.edit, rotation: r, bounds: b)
                let limit = c.interactive ? 3_000_000 : 150_000, step = max(1, (keep.count + limit - 1) / limit)
                pos.reserveCapacity(keep.count / step * 3 + 3); col.reserveCapacity(keep.count / step * 3 + 3)
                let most = Float(max(2, cloud.colors.lazy.prefix(50_000).map(\.w).max() ?? 8))
                for j in stride(from: 0, to: keep.count, by: step) {
                    let i = Int(keep[j]), p = r * cloud.positions[i]
                    let rgb: SIMD3<Float>
                    switch c.look.coloring {
                    case .photo: rgb = SIMD3(Float(cloud.colors[i].x), Float(cloud.colors[i].y), Float(cloud.colors[i].z)) / 255
                    case .height: rgb = ramp((p.y - b.low.y) / max(b.high.y - b.low.y, 1e-6))
                    case .normals: rgb = (r * cloud.normals[i]) * 0.5 + 0.5
                    case .confidence: rgb = ramp(1 - (Float(cloud.colors[i].w) - 1) / (most - 1)) * SIMD3(repeating: 0.95)
                    }
                    add((p - center) * scale, rgb)
                    if j & 0xFFFF == 0, Task.isCancelled { return nil }
                }
            } else {
                let step = max(1, c.model.points.count / (c.interactive ? 400_000 : 20_000))
                for i in stride(from: 0, to: c.model.points.count, by: step) {
                    let p = (r * c.model.points[i] - center) * scale
                    if simd_length(p) < 30 { add(p, c.model.colors[i] * 1.2 + 0.05) }
                }
            }
            return (pos.withUnsafeBufferPointer { Data(buffer: $0) }, col.withUnsafeBufferPointer { Data(buffer: $0) }, pos.count / 3)
        }

        // MARK: Cameras

        private var half: SIMD2<Float> {
            guard let f = shown?.footage, f.focal > 0 else { return SIMD2(0.64, 0.36) }
            return SIMD2(Float(f.size.width), Float(f.size.height)) / 2 / f.focal
        }

        private func frustum(_ d: Float, _ color: NSColor) -> SCNGeometry {
            let w = half.x * d, h = half.y * d, o = SIMD3<Float>.zero
            let a = SIMD3(-w, -h, -d), b = SIMD3(w, -h, -d), c = SIMD3(w, h, -d), e = SIMD3(-w, h, -d)
            return Self.lines([o, a, o, b, o, c, o, e, a, b, b, c, c, e, e, a], color)
        }

        private func pose(_ n: SCNNode, _ cam: SparseModel.Camera) {
            n.simdPosition = place(cam.center)
            n.simdOrientation = simd_quatf(rotation * cam.rotation * simd_float3x3(diagonal: SIMD3(1, -1, -1)))
        }

        private func buildPath(_ c: SceneCanvas) {
            pathNode.childNodes.forEach { $0.removeFromParentNode() }
            let accent = NSColor(Theme.accent), mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = accent
            let cams = c.model.cameras, path = cams.map { place($0.center) }
            for (a, b) in zip(path, path.dropFirst()) {
                let d = b - a, l = simd_length(d)
                guard l > 1e-5 else { continue }
                let tube = SCNCylinder(radius: 0.02, height: CGFloat(l))
                tube.radialSegmentCount = 8
                tube.materials = [mat]
                let n = SCNNode(geometry: tube)
                n.simdPosition = (a + b) / 2
                n.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: d / l)
                pathNode.addChildNode(n)
            }
            for i in stride(from: 0, to: cams.count, by: max(1, cams.count / 12)) {
                let n = SCNNode(geometry: frustum(0.28, accent.withAlphaComponent(0.5)))
                pose(n, cams[i])
                pathNode.addChildNode(n)
            }
        }

        private func showFrame(_ c: SceneCanvas) {
            guard !c.model.cameras.isEmpty else { return }
            let k: Int
            if let f = c.footage, !f.cameraIndex.isEmpty {
                let i = max(0, min(c.frame, f.cameraIndex.count - 1))
                // An unsolved frame shows the last solved one before it.
                k = f.cameraIndex[...i].last { $0 != nil }.flatMap { $0 } ?? 0
            } else { k = c.model.cameras.count - 1 }
            let cam = c.model.cameras[max(0, min(k, c.model.cameras.count - 1))], d: Float = 1.1
            currentNode.geometry = frustum(d, .white)
            pose(currentNode, cam)
            let plane = SCNPlane(width: CGFloat(half.x * 2 * d), height: CGFloat(half.y * 2 * d))
            plane.firstMaterial?.lightingModel = .constant
            plane.firstMaterial?.isDoubleSided = true
            plane.firstMaterial?.diffuse.contents = c.footage?.thumb(max(0, min(c.frame, (c.footage?.frames.count ?? 1) - 1))) ?? NSColor.white.withAlphaComponent(0.08)
            pictureNode.geometry = plane
            pictureNode.simdPosition = SIMD3(0, 0, -d)
            if c.viewpoint == .camera { move(c) }
        }

        // MARK: Crop box

        private func buildBox(_ c: SceneCanvas) {
            guard c.look.cropBox, let b = bounds else { boxNode.geometry = nil; return }
            let size = b.high - b.low
            let lo = (b.low + size * c.look.edit.cropLow - center) * scale, hi = (b.low + size * c.look.edit.cropHigh - center) * scale
            func p(_ i: Int) -> SIMD3<Float> { SIMD3(i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z) }
            boxNode.geometry = Self.lines([(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]
                .flatMap { [p($0.0), p($0.1)] }, NSColor(Theme.accent))
        }

        private static func lines(_ v: [SIMD3<Float>], _ color: NSColor) -> SCNGeometry {
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: v.map { SCNVector3($0.x, $0.y, $0.z) })],
                                elements: [SCNGeometryElement(indices: (0..<Int32(v.count)).map { $0 }, primitiveType: .line)])
            g.firstMaterial?.lightingModel = .constant
            g.firstMaterial?.diffuse.contents = color
            g.firstMaterial?.writesToDepthBuffer = false
            return g
        }

        /// Where to stand, looking along `look`, so most of the points and the whole camera path fit between the panels.
        private func fit(_ c: SceneCanvas, _ look: SIMD3<Float>, _ right: SIMD3<Float>, _ up: SIMD3<Float>) -> (SIMD3<Float>, SIMD3<Float>)? {
            let source = c.cloud?.positions ?? c.model.points
            guard source.count > 20 else { return nil }
            let pts = stride(from: 0, to: source.count, by: max(1, source.count / 4000)).map { place(source[$0]) }
            let path = c.look.cameras ? c.model.cameras.map { place($0.center) } : []
            func span(_ axis: SIMD3<Float>, _ low: Float, _ high: Float) -> (Float, Float) {
                let v = pts.map { simd_dot($0, axis) }.sorted(), n = Float(v.count - 1)
                let p = path.map { simd_dot($0, axis) }
                return (min(v[Int(n * low)], p.min() ?? .infinity), max(v[Int(n * high)], p.max() ?? -.infinity))
            }
            let x = span(right, 0.06, 0.94), y = span(up, 0.05, 0.95), z = span(look, 0.1, 0.6)
            let size = view?.bounds.size ?? .zero, wide = c.interactive ? max(size.width - 580, size.width * 0.4) : size.width
            let covered = size.height > 1 ? Float(c.bottomInset / size.height) : 0, t = tan(Float(21) * .pi / 180)
            let aspect = size.height > 1 ? Float(wide / size.height) / (1 - covered) : 1.2
            // In small typed steps: older compilers give up on longer vector expressions.
            let midX: Float = (x.0 + x.1) / 2, midY: Float = (y.0 + y.1) / 2, midZ: Float = (z.0 + z.1) / 2
            var target: SIMD3<Float> = right * midX
            target += up * midY
            target += look * midZ
            let center = target
            let visible: Float = t * (1 - covered)
            // How far back each point needs the camera to be. Near things need more room than far ones.
            func needed(_ p: SIMD3<Float>) -> Float {
                let d: SIMD3<Float> = p - center
                let across: Float = abs(simd_dot(d, right)) / aspect, along: Float = abs(simd_dot(d, up))
                return max(across, along) / visible - simd_dot(d, look)
            }
            let all = pts.map(needed).sorted()
            let most: Float = all[all.count * 9 / 10], whole: Float = path.map(needed).max() ?? 0
            let distance: Float = max(most, whole, 1) * 1.04
            let aim: SIMD3<Float> = center - up * (covered * distance * t)
            return (aim - look * distance, aim)
        }

        // MARK: Viewpoints

        private func move(_ c: SceneCanvas) {
            guard let first = c.model.cameras.first else { return }
            let start = place(first.center), f = rotation * first.rotation * SIMD3<Float>(0, 0, 1)
            let flat = SIMD3(f.x, 0, f.z), forward = simd_length(flat) > 1e-3 ? simd_normalize(flat) : SIMD3(0, 0, -1)
            let side = simd_cross(forward, SIMD3(0, 1, 0))
            var target: SIMD3<Float> = start + forward * 2.6
            target.y -= 0.3
            var eye: SIMD3<Float> = target - forward * 5.4
            eye += side * 4.4
            eye.y += 3.3
            viewer.camera?.fieldOfView = 42
            viewer.camera?.projectionDirection = .vertical
            switch c.viewpoint {
            case .overview:
                let look = simd_normalize(target - eye), right = simd_normalize(simd_cross(look, SIMD3(0, 1, 0))), up = simd_cross(right, look)
                if let fit = fit(c, look, right, up) { (eye, target) = fit }
            case .top: target = SIMD3(0, floor, 0); eye = target + SIMD3(0, 13, 0) - forward * 0.05
            case .side: target = .zero; eye = side * 12 + SIMD3(0, 1, 0)
            case .camera:
                viewer.simdTransform = currentNode.simdTransform
                viewer.camera?.projectionDirection = .horizontal
                viewer.camera?.fieldOfView = CGFloat(2 * atan(half.x) * 180 / .pi)
                view?.defaultCameraController.target = SCNVector3(currentNode.simdPosition + currentNode.simdWorldFront * 3)
                view?.pointOfView = viewer
                return
            }
            viewer.simdPosition = eye
            viewer.simdLook(at: target, up: c.viewpoint == .top ? forward : SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
            view?.pointOfView = viewer
            view?.defaultCameraController.target = SCNVector3(target)
        }
    }
}
