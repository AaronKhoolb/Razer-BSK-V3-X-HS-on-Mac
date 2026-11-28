import AppKit
import Combine

/// Razer's official product photo, the one Synapse shows on its
/// Customize page. The repo does not ship it: the app downloads it from
/// Razer's own server on first use and caches it. Until that succeeds (or
/// if Razer moves the file) the bundled `mouse.png` is used.
@MainActor
final class ProductImage: ObservableObject {
    static let shared = ProductImage()

    @Published private(set) var mouse: NSImage? = ProductImage.bundledMouse

    /// Black edition top-down photo, 900×1020, transparent background.
    private static let remoteURL = URL(string: "https://apps.razer.com/synapse/products/185/ui/static/media/prd-3x.cc59646f.avif")!

    private static var cacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BSKV3XHS/Images/mouse-razer.avif")
    }

    private static var bundledMouse: NSImage? {
        Bundle.main.url(forResource: "mouse", withExtension: "png").flatMap(NSImage.init(contentsOf:))
    }

    private var started = false

    private init() {
        if let url = Self.cacheURL, let img = NSImage(contentsOf: url), let framed = Self.frame(img) {
            mouse = framed
        }
    }

    /// Starts the one-time download if there is no cached copy yet.
    func load() {
        guard !started, let cache = Self.cacheURL else { return }
        started = true
        if FileManager.default.fileExists(atPath: cache.path) { return }
        Task {
            do {
                var req = URLRequest(url: Self.remoteURL)
                req.timeoutInterval = 20
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let img = NSImage(data: data), let framed = Self.frame(img) else {
                    Log.info(.misc, "product image: download unusable, keeping bundled image")
                    return
                }
                try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: cache, options: .atomic)
                mouse = framed
                Log.info(.misc, "product image: cached Razer photo")
            } catch {
                Log.info(.misc, "product image: download failed (\(error.localizedDescription)), keeping bundled image")
            }
        }
    }

    /// Places the 900×1020 photo on the same 1174×1174 square the bundled
    /// image uses, so the diagram's button anchors still line up. The
    /// mouse body (x 194…646, y 98…882 in the photo) maps onto the bundled
    /// body (x 256…918, y 1…1171).
    private static func frame(_ img: NSImage) -> NSImage? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width == 900, cg.height == 1020 else { return nil }
        let side = 1174.0
        let scale = 1170.0 / 785.0
        let w = 900 * scale, h = 1020 * scale
        let left = (256.0 + 918.0) / 2 - (194.0 + 453.0 / 2) * scale
        let top = 1.0 - 98.0 * scale
        let out = NSImage(size: NSSize(width: side, height: side))
        out.lockFocus()
        NSImage(cgImage: cg, size: NSSize(width: 900, height: 1020))
            .draw(in: NSRect(x: left, y: side - top - h, width: w, height: h))
        out.unlockFocus()
        return out
    }
}
