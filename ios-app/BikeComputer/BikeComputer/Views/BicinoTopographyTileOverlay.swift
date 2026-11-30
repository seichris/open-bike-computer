import Foundation
import MapKit
import SceneKit
import SwiftUI
import UIKit

/// Local transparent contours only. The signed companion stays in WGS-84; only
/// the MapKit presentation is remapped where Apple Maps draws mainland China in
/// GCJ-02.
nonisolated final class BicinoTopographyTileOverlay: MKTileOverlay, @unchecked Sendable {
  let receipt: TopographyCompanionReceipt
  private let store: TopographyCompanionStore
  private let mapBounds: MKMapRect
  /// Whether any of the selection lies in mainland China. Such an overlay reads
  /// each point the way Apple Maps draws it: GCJ-02 inside the region and
  /// WGS-84 elsewhere, so a selection across the border lines up on both sides.
  let alignsChina: Bool
  let hasTerrainFeatures: Bool
  private let taskLock = NSLock()
  private var tileTasks: [UUID: Task<Void, Never>] = [:]
#if DEBUG
  private var tileDiagnosticKeys: Set<String> = []
  let diagnosticID = String(UUID().uuidString.prefix(8))
#endif
  private var memoryWarningObserver: NSObjectProtocol?

  private init(
    store: TopographyCompanionStore,
    metadata: TopographyCompanionMetadata,
    alignsChina: Bool
  ) {
    self.store = store
    self.receipt = store.receipt
    self.alignsChina = alignsChina
    self.hasTerrainFeatures = metadata.schemaVersion == 2
    let bounds = metadata.boundsE7.map { Double($0) / 10_000_000 }
    let northwestCoordinate = CLLocationCoordinate2D(latitude: bounds[3], longitude: bounds[0])
    let southeastCoordinate = CLLocationCoordinate2D(latitude: bounds[1], longitude: bounds[2])
    let unshifted = BicinoTopographyTileOverlay.mapRect(northwestCoordinate, southeastCoordinate)
    mapBounds =
      alignsChina
      ? unshifted.union(
        BicinoTopographyTileOverlay.mapRect(
          BicinoTopographyTileOverlay.gcj02(northwestCoordinate),
          BicinoTopographyTileOverlay.gcj02(southeastCoordinate)))
      : unshifted
    super.init(urlTemplate: nil)
    canReplaceMapContent = false
    tileSize = CGSize(width: 256, height: 256)
    minimumZ = TopographyContourOverview.minimumZoom
    maximumZ = TopographyContourOverview.maximumZoom
    isGeometryFlipped = false
    memoryWarningObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.purgeDecodedTiles()
    }
  }

  deinit {
    if let memoryWarningObserver {
      NotificationCenter.default.removeObserver(memoryWarningObserver)
    }
    cancelPendingLoads()
  }

  static func open(url: URL, receipt: TopographyCompanionReceipt) async throws
    -> BicinoTopographyTileOverlay
  {
    let store = TopographyCompanionStore(url: url, receipt: receipt)
    let metadata = try await store.validate()
    try Task.checkCancellation()
    return BicinoTopographyTileOverlay(
      store: store, metadata: metadata,
      alignsChina: alignsChina(boundsE7: metadata.boundsE7)
    )
  }

  /// Whether any of a selection lies in mainland China, where Apple Maps
  /// draws GCJ-02.
  static func alignsChina(boundsE7: [Int]) -> Bool {
    let bounds = boundsE7.map { Double($0) / 10_000_000 }
    return MainlandChinaRegion.coverage(
      south: bounds[1], west: bounds[0], north: bounds[3], east: bounds[2]) != .none
  }

  func coordinate(worldX: Double, worldY: Double) -> CLLocationCoordinate2D {
    Self.coordinate(worldX: worldX, worldY: worldY, alignsChina: alignsChina)
  }

  func world(_ coordinate: CLLocationCoordinate2D) -> (Double, Double) {
    Self.world(coordinate, alignsChina: alignsChina)
  }

  /// Where terrain at these WGS-84 world metres is drawn, or nil when the
  /// tile there shows other terrain. Beside mainland China's border a MapKit
  /// pixel takes the mainland reading, so a label from across
  /// the border would sit on shifted mainland contours.
  func drawnCoordinate(worldX: Double, worldY: Double) -> CLLocationCoordinate2D? {
    Self.drawnCoordinate(worldX: worldX, worldY: worldY, alignsChina: alignsChina)
  }

  static func coordinate(worldX: Double, worldY: Double, alignsChina: Bool) -> CLLocationCoordinate2D {
    let latitude = atan(sinh(worldY / 6_378_137)) * 180 / .pi
    let longitude = worldX / 6_378_137 * 180 / .pi
    let point =
      alignsChina
      ? GCJ02.mapKit(fromWGS84: latitude, longitude: longitude)
      : (latitude: latitude, longitude: longitude)
    return CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
  }

  static func world(_ coordinate: CLLocationCoordinate2D, alignsChina: Bool) -> (Double, Double) {
    let point =
      alignsChina
      ? GCJ02.wgs84(fromMapKit: coordinate.latitude, longitude: coordinate.longitude)
      : (latitude: coordinate.latitude, longitude: coordinate.longitude)
    return worldPoint(latitude: point.latitude, longitude: point.longitude)
  }

  static func drawnCoordinate(worldX: Double, worldY: Double, alignsChina: Bool)
    -> CLLocationCoordinate2D?
  {
    let drawn = coordinate(worldX: worldX, worldY: worldY, alignsChina: alignsChina)
    guard alignsChina else { return drawn }
    let shown = world(drawn, alignsChina: true)
    return abs(shown.0 - worldX) < 1 && abs(shown.1 - worldY) < 1 ? drawn : nil
  }

  static func worldPoint(latitude: Double, longitude: Double) -> (Double, Double) {
    let radians = max(-85.05112878, min(85.05112878, latitude)) * .pi / 180
    return (longitude * .pi / 180 * 6_378_137, log(tan(.pi / 4 + radians / 2)) * 6_378_137)
  }

  /// Where Apple Maps would draw a point of mainland China.
  private static func gcj02(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
    let converted = GCJ02.fromWGS84(latitude: coordinate.latitude, longitude: coordinate.longitude)
    return CLLocationCoordinate2D(latitude: converted.latitude, longitude: converted.longitude)
  }

  private static func mapRect(
    _ northwest: CLLocationCoordinate2D, _ southeast: CLLocationCoordinate2D
  ) -> MKMapRect {
    let topLeft = MKMapPoint(northwest)
    let bottomRight = MKMapPoint(southeast)
    return MKMapRect(
      x: topLeft.x, y: topLeft.y, width: bottomRight.x - topLeft.x,
      height: bottomRight.y - topLeft.y)
  }

  func labelAnchors(in rect: MKMapRect) async throws -> [ContourLabelAnchor] {
    let area = Self.labelArea(for: rect, alignsChina: alignsChina)
    return try await store.labels(
      west: area.west, south: area.south, east: area.east, north: area.north)
  }

  /// The WGS-84 world metres whose labels can fall in `rect`, plus a margin.
  /// Across mainland China's border part of the rect is shifted and part is
  /// not, so an overlay reaching the mainland covers both readings of the
  /// rect's corners.
  static func labelArea(for rect: MKMapRect, alignsChina: Bool)
    -> (west: Int, south: Int, east: Int, north: Int)
  {
    let corners = [MKMapPoint(x: rect.minX, y: rect.minY), MKMapPoint(x: rect.maxX, y: rect.maxY)]
      .map(\.coordinate)
    let points = corners.flatMap { corner -> [(Double, Double)] in
      let unshifted = worldPoint(latitude: corner.latitude, longitude: corner.longitude)
      guard alignsChina else { return [unshifted] }
      let shifted = GCJ02.toWGS84(latitude: corner.latitude, longitude: corner.longitude)
      return [unshifted, worldPoint(latitude: shifted.latitude, longitude: shifted.longitude)]
    }
    let xs = points.map(\.0)
    let ys = points.map(\.1)
    return (
      west: Int(xs.min()!) - 256, south: Int(ys.min()!) - 256,
      east: Int(xs.max()!) + 256, north: Int(ys.max()!) + 256
    )
  }

  func terrain(near coordinate: CLLocationCoordinate2D) async throws -> [TerrainGrid] {
    let point = world(coordinate)
    return try await store.terrain(x: Int(floor(point.0 / 4096)), y: Int(floor(point.1 / 4096)))
  }

  override var boundingMapRect: MKMapRect { mapBounds }
  override var coordinate: CLLocationCoordinate2D {
    MKMapPoint(x: mapBounds.midX, y: mapBounds.midY).coordinate
  }

  override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
    // Objective-C MapKit predates @Sendable on this callback. Its contract
    // permits asynchronous completion. One task owns exactly one reply.
    let reply = TileReply(result)
    let store = store
    let x = path.x
    let y = path.y
    let z = path.z
    let scale = path.contentScaleFactor > 1 ? 2 : 1
    let started = ProcessInfo.processInfo.systemUptime
    noteTile(z: z, x: x, y: y, scale: scale, outcome: "requested")
    let alignsChina = alignsChina
    let taskID = UUID()
    taskLock.lock()
    tileTasks[taskID] = Task { [weak self] in
      defer { self?.finishTask(taskID) }
      do {
        let data: Data?
        if alignsChina {
          data = try await TopographyMapKitTileWarp.tile(
            z: z, x: x, y: y, scale: scale
          ) { z, x, y, scale in
            try await store.displayTile(z: z, x: x, y: y, scale: scale)
          }
        } else {
          data = try await store.displayTile(z: z, x: x, y: y, scale: scale)
        }
        try Task.checkCancellation()
        self?.noteTile(z: z, x: x, y: y, scale: scale, outcome: data == nil ? "empty" : "loaded",
                       elapsed: ProcessInfo.processInfo.systemUptime - started)
        reply.complete(data ?? Self.transparentPNG, nil)
      } catch {
        self?.noteTile(z: z, x: x, y: y, scale: scale, outcome: "failed-\(type(of: error))")
        reply.complete(nil, error)
      }
    }
    taskLock.unlock()
  }

  func cancelPendingLoads() {
    taskLock.lock()
    let tasks = Array(tileTasks.values)
    tileTasks.removeAll()
    taskLock.unlock()
    tasks.forEach { $0.cancel() }
  }

  private func noteTile(z: Int, x: Int, y: Int, scale: Int, outcome: String, elapsed: TimeInterval? = nil) {
#if DEBUG
    guard ProcessInfo.processInfo.arguments.contains("--contour-tile-diagnostics") else { return }
    let count = pow(2.0, Double(z))
    let centreX = Int(mapBounds.midX / MKMapSize.world.width * count)
    let centreY = Int(mapBounds.midY / MKMapSize.world.height * count)
    let dx = x - centreX, dy = y - centreY
    let scope = dx == 0 && dy == 0 ? "centre" : "edge"
    let key = "z=\(z) scale=\(scale) \(scope) \(outcome)"
    taskLock.lock()
    let shouldLog = tileDiagnosticKeys.count < 128 && tileDiagnosticKeys.insert(key).inserted
    taskLock.unlock()
    // Coalesce by zoom/outcome, keeping centre and edge separate so a sweep
    // cannot exhaust the cap on one detailed viewport. No absolute positions.
    if shouldLog {
      let timing = elapsed.map { " elapsedMs=\(Int($0 * 1000))" } ?? ""
      print("ContourTile instance=\(diagnosticID) \(key) offset=\(dx),\(dy)\(timing)")
    }
#endif
  }

  private func finishTask(_ id: UUID) {
    taskLock.lock()
    tileTasks.removeValue(forKey: id)
    taskLock.unlock()
  }

  private func purgeDecodedTiles() {
    Task { await store.purgeCache() }
  }

  // A transparent 1x1 PNG is sufficient for a missing tile: MapKit stretches
  // it to the requested geometry. Never substitute a provider/network URL.
  private static let transparentPNG = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="
  )!

  private final class TileReply: @unchecked Sendable {
    private let callback: (Data?, Error?) -> Void
    init(_ callback: @escaping (Data?, Error?) -> Void) { self.callback = callback }
    func complete(_ data: Data?, _ error: Error?) { callback(data, error) }
  }
}

final class BicinoContourLabelAnnotation: NSObject, MKAnnotation {
  let coordinate: CLLocationCoordinate2D
  let title: String?
  let anchor: ContourLabelAnchor
  init(coordinate: CLLocationCoordinate2D, anchor: ContourLabelAnchor) {
    self.anchor = anchor
    self.coordinate = coordinate
    self.title = "\(anchor.elevation) m"
  }
  static func view(on mapView: MKMapView, annotation: BicinoContourLabelAnnotation)
    -> MKAnnotationView
  {
    let view =
      mapView.dequeueReusableAnnotationView(withIdentifier: "contour-number")
      ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "contour-number")
    view.annotation = annotation
    let text = annotation.title ?? ""
    let font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    let size = (text as NSString).size(withAttributes: [.font: font])
    view.image = UIGraphicsImageRenderer(
      size: CGSize(width: size.width + 8, height: size.height + 4)
    ).image { _ in
      (text as NSString).draw(
        at: CGPoint(x: 4, y: 2),
        withAttributes: [
          .font: font, .foregroundColor: UIColor.brown, .strokeColor: UIColor.white,
          .strokeWidth: -4,
        ])
    }
    view.displayPriority = .defaultLow
    view.collisionMode = .rectangle
    view.isUserInteractionEnabled = false
    return view
  }
}

@MainActor final class BicinoContourLabels {
  private var task: Task<Void, Never>?
  private var generation = UUID()
  private var source: BicinoTopographyTileOverlay?
  private var coverage = ContourLabelCoverage()
  private var anchors: [ContourLabelAnchor] = []
  private var lastFrame: [Double] = []
  private var lastRoutes: [MKPolyline] = []
  func clear(on mapView: MKMapView) {
    task?.cancel()
    generation = UUID()
    source = nil
    coverage = ContourLabelCoverage()
    anchors = []
    lastFrame = []
    lastRoutes = []
    mapView.removeAnnotations(
      mapView.annotations.compactMap { $0 as? BicinoContourLabelAnnotation })
  }
  func update(on mapView: MKMapView, overlay: BicinoTopographyTileOverlay?) {
    guard let overlay, overlay.hasTerrainFeatures else {
      clear(on: mapView)
      return
    }
    // No useful readable label density at overview scale.
    guard mapView.visibleMapRect.width < MKMapSize.world.width / 128 else {
      clear(on: mapView)
      return
    }
    let rect = mapView.visibleMapRect
    let routes = mapView.overlays.compactMap { $0 as? MKPolyline }
    let markers = mapView.annotations.filter { !($0 is BicinoContourLabelAnnotation) }
    let frame: [Double] = [rect.minX, rect.minY, rect.width, rect.height,
                 mapView.camera.heading, Double(mapView.camera.pitch),
                 Double(mapView.bounds.width), Double(mapView.bounds.height)] +
      markers.flatMap { [$0.coordinate.latitude, $0.coordinate.longitude] }
    let routeIDs = routes.map { ObjectIdentifier($0) }
    guard source !== overlay || lastFrame != frame || lastRoutes.map({ ObjectIdentifier($0) }) != routeIDs else { return }
    if source !== overlay {
      coverage = ContourLabelCoverage()
      anchors = []
    }
    source = overlay
    lastFrame = frame
    lastRoutes = routes
    task?.cancel()
    generation = UUID()
    let token = generation
    task = Task { [weak self, weak mapView] in
      do {
        try await Task.sleep(nanoseconds: 100_000_000)
        guard let self, let mapView, token == self.generation else { return }
        // Commit coverage only after the actor query succeeds: cancellation
        // must not mark a region as cached while retaining stale anchors.
        var coverage = self.coverage
        if let query = coverage.queryRect(for: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)) {
          let values = try await overlay.labelAnchors(in: MKMapRect(x: query.minX, y: query.minY, width: query.width, height: query.height))
          try Task.checkCancellation()
          guard token == self.generation else { return }
          self.anchors = values
          self.coverage = coverage
        }
        let anchors = self.anchors
        var reserved = mapView.annotations.filter { !($0 is BicinoContourLabelAnnotation) }.map {
          let p = mapView.convert($0.coordinate, toPointTo: mapView)
          return CGRect(x: p.x - 28, y: p.y - 28, width: 56, height: 56)
        }
        var routeOccupancy = ContourRouteOccupancy(bounds: mapView.bounds.insetBy(dx: -12, dy: -12))
        let visible = mapView.visibleMapRect
        for line in routes where line.pointCount >= 2 && line.boundingMapRect.intersects(visible) {
          let points = line.points()
          for i in 1..<line.pointCount {
            let a = points[i - 1], b = points[i]
            // Skip offscreen vertices before the relatively costly MapKit
            // conversion. Do not drop labels because a route is long.
            guard max(a.x, b.x) >= visible.minX, min(a.x, b.x) <= visible.maxX,
                  max(a.y, b.y) >= visible.minY, min(a.y, b.y) <= visible.maxY else { continue }
            routeOccupancy.add(mapView.convert(a.coordinate, toPointTo: mapView),
                               mapView.convert(b.coordinate, toPointTo: mapView))
          }
        }
        var annotations: [BicinoContourLabelAnnotation] = []
        for anchor in anchors {
          guard let coordinate = overlay.drawnCoordinate(
            worldX: Double(anchor.x), worldY: Double(anchor.y))
          else { continue }
          let p = mapView.convert(coordinate, toPointTo: mapView)
          let textWidth = ("\(anchor.elevation) m" as NSString).size(withAttributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
          ]).width + 8
          let box = CGRect(x: p.x - textWidth / 2, y: p.y - 10, width: textWidth, height: 20)
          guard mapView.bounds.insetBy(dx: 12, dy: 12).contains(box),
            !reserved.contains(where: { $0.intersects(box) })
          else { continue }
          if routeOccupancy.intersects(box) { continue }
          annotations.append(
            BicinoContourLabelAnnotation(coordinate: coordinate, anchor: anchor))
          reserved.append(box.insetBy(dx: -30, dy: -24))
          if annotations.count == 24 { break }
        }
        let existing = mapView.annotations.compactMap { $0 as? BicinoContourLabelAnnotation }
        let desired = Set(annotations.map(\.anchor))
        let retained = Set(existing.map(\.anchor))
        mapView.removeAnnotations(existing.filter { !desired.contains($0.anchor) })
        mapView.addAnnotations(annotations.filter { !retained.contains($0.anchor) })
      } catch is CancellationError {} catch {
        if let self, let mapView, self.generation == token { self.clear(on: mapView) }
      }
    }
  }
}

struct Bicino3DTerrainView: View {
  @Environment(\.dismiss) private var dismiss
  let overlay: BicinoTopographyTileOverlay
  @State private var grids: [TerrainGrid] = []
  @State private var loading = true
  @State private var failure = false

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        if loading {
          ProgressView("Loading offline terrain…").frame(maxHeight: .infinity)
        } else if grids.isEmpty {
          Text(
            failure
              ? "The saved terrain could not be verified."
              : "Download a topographic map with terrain data to use 3D Terrain."
          )
          .padding().frame(maxHeight: .infinity)
        } else {
          BicinoTerrainScene(grids: grids)
          Text("Drag to orbit, pinch to zoom.")
            .font(.footnote).foregroundStyle(.secondary).padding()
        }
      }
      .navigationTitle("3D Terrain")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }.task {
      do {
        grids = try await overlay.terrain(near: overlay.coordinate)
      } catch is CancellationError {
        return
      } catch {
        failure = true
      }
      loading = false
    }
  }
}

struct BicinoTerrainScene: UIViewRepresentable {
  let grids: [TerrainGrid]
  func makeUIView(context: Context) -> SCNView {
    let view = SCNView()
    view.backgroundColor = .systemBackground
    view.allowsCameraControl = true
    let scene = SCNScene()
    view.scene = scene
    guard let first = grids.first else { return view }
    let originX = Double(first.x * 4096 + 2048)
    let originY = Double(first.y * 4096 + 2048)
    let groundScale = cos(atan(sinh(originY / 6_378_137))) / 1000
    let heights = grids.flatMap { $0.nodes.filter { $0.height != -32768 }.map(\.height) }
    let base = Double(heights.min() ?? 0)
    for grid in grids {
      var vertices: [SCNVector3] = []
      var colors: [SIMD4<Float>] = []
      for y in 0..<33 {
        for x in 0..<33 {
          let node = grid.nodes[y * 33 + x]
          vertices.append(
            SCNVector3(
              Float((Double(grid.x * 4096 + x * 128) - originX) * groundScale),
              Float((Double(node.height == -32768 ? Int(base) : node.height) - base) / 1000),
              Float(-(Double(grid.y * 4096 + y * 128) - originY) * groundScale)))
          colors.append(Self.surfaceColor(height: node.height, shade: node.shade))
        }
      }
      var indices: [UInt32] = []
      for y in 0..<32 {
        for x in 0..<32 {
          let a = y * 33 + x
          let b = a + 1
          let c = a + 33
          let d = c + 1
          if [a, b, c, d].allSatisfy({ grid.nodes[$0].height != -32768 }) {
            indices += [UInt32(a), UInt32(b), UInt32(c), UInt32(b), UInt32(d), UInt32(c)]
          }
        }
      }
      let colorSource = SCNGeometrySource(
        data: colors.withUnsafeBytes { Data($0) }, semantic: .color,
        vectorCount: colors.count, usesFloatComponents: true,
        componentsPerVector: 4, bytesPerComponent: MemoryLayout<Float>.size,
        dataOffset: 0, dataStride: MemoryLayout<SIMD4<Float>>.stride)
      let geometry = SCNGeometry(
        sources: [SCNGeometrySource(vertices: vertices), colorSource],
        elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
      let material = SCNMaterial()
      material.lightingModel = .constant
      material.diffuse.contents = UIColor.white
      material.isDoubleSided = true
      geometry.materials = [material]
      scene.rootNode.addChildNode(SCNNode(geometry: geometry))
    }
    let camera = SCNNode()
    camera.camera = SCNCamera()
    camera.camera?.zFar = 200
    camera.position = SCNVector3(0, 8, 8)
    camera.look(at: SCNVector3(0, 0, 0))
    scene.rootNode.addChildNode(camera)
    view.pointOfView = camera
    return view
  }
  static func surfaceColor(height: Int, shade: UInt8) -> SIMD4<Float> {
    let elevation = min(1, max(0, Float(height + 200) / 3200))
    let light = (45 + 210 * Float(shade) / 255) / 255
    return SIMD4(
      (255 + 2 * (105 + 130 * elevation)) * light / 765,
      (255 + 2 * (180 - 55 * elevation)) * light / 765,
      (255 + 2 * (110 - 25 * elevation)) * light / 765,
      1)
  }

  func updateUIView(_ view: SCNView, context: Context) {}
}
