import AVFoundation
import CoreImage
import MetalKit
import SwiftUI

enum CompareMode: String, CaseIterable, Identifiable {
    case graded = "Graded", split = "Split", original = "Original"
    var id: String { rawValue }
}

/// Pulls decoded frames from AVPlayer (hardware decode) and grades them on the
/// GPU with Core Image every display refresh. Slider changes re-render the
/// current frame instantly, paused or playing.
@MainActor
final class PreviewRenderer: NSObject, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private weak var view: MTKView?
    private var output: AVPlayerItemVideoOutput?
    private var orientation: CGImagePropertyOrientation = .up
    private var frame: CIImage?
    private var still: CIImage?
    private var cube: BakedCube?
    private var needsRedraw = true
    private var displaySpace: CGColorSpace = CIEnv.rec709
    private var lastFinal: (image: CIImage, size: CGSize)?
    private(set) var framesReceived = 0
    private(set) var drawCalls = 0
    var debugState: String { "occlusionVisible=\(view?.window?.occlusionState.contains(.visible) ?? false) screen=\(view?.window?.screen?.localizedName ?? "nil") ticks=\(ticks) link=\(displayLink != nil) paused=\(displayLink?.isPaused ?? true) inWindow=\(view?.window != nil) delegateSet=\(view?.delegate != nil) draws=\(drawCalls) frames=\(framesReceived) hasOutput=\(output != nil) hasFrame=\(frame != nil) still=\(still != nil) view=\(view != nil) drawable=\(view?.drawableSize ?? .zero)" }

    /// The pixels as they appear on screen: renders through the same texture path as the display.
    func snapshot() -> CGImage? {
        lastFinal.flatMap { Self.screenshot($0.image, size: $0.size, colorSpace: displaySpace) }
    }

    var compare: CompareMode = .graded { didSet { requestDraw() } }
    var split: CGFloat = 0.5 { didSet { requestDraw() } }
    /// Visible part of the frame as fractions (top-left origin); nil = everything.
    var crop: CGRect? { didSet { if crop != oldValue { requestDraw() } } }
    /// Margin around the picture in points, so crop handles at the frame edge stay reachable.
    var inset: CGFloat = 0 { didSet { if inset != oldValue { requestDraw() } } }

    static let outputAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    override init() {
        queue = CIEnv.device.makeCommandQueue()!
        super.init()
    }

    private var displayLink: CADisplayLink?

    func attach(_ view: MTKView) {
        self.view = view
        view.delegate = self
        applyColorSpace()
        // Drive drawing from the view's own display link (tracks the screen's refresh,
        // 120 Hz on ProMotion); MTKView's internal timer is left paused.
        displayLink?.invalidate()
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private(set) var ticks = 0
    @objc private func tick(_ link: CADisplayLink) {
        ticks += 1
        guard let view, view.window != nil else { return }
        view.draw()
    }

    func showVideo(output: AVPlayerItemVideoOutput, orientation: CGImagePropertyOrientation) {
        self.output = output
        self.orientation = orientation
        frame = nil; still = nil
        displaySpace = CIEnv.rec709
        applyColorSpace()
        requestDraw()
    }

    func showStill(_ image: CIImage?, colorSpace: CGColorSpace?) {
        output = nil; frame = nil
        still = image
        displaySpace = colorSpace ?? CIEnv.sRGB
        applyColorSpace()
        requestDraw()
    }

    func clear() {
        output = nil; frame = nil; still = nil; requestDraw()
    }

    func setCube(_ cube: BakedCube?) {
        guard cube !== self.cube else { return }
        self.cube = cube
        requestDraw()
    }

    /// Called after seeks: the decoded frame may land a few ms later, so poll briefly.
    func invalidate() {
        requestDraw()
        pollUntil = CACurrentMediaTime() + 0.6
        schedulePoll()
    }

    private var drawScheduled = false
    private var pollUntil: CFTimeInterval = 0
    private var pollScheduled = false

    /// Renders on demand (slider moves, seeks while paused) without waiting for the
    /// display link, which macOS suspends for occluded windows.
    func requestDraw() {
        needsRedraw = true
        guard !drawScheduled else { return }
        drawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.drawScheduled = false
            self.view?.draw()
        }
    }

    private func schedulePoll() {
        guard !pollScheduled else { return }
        pollScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else { return }
            self.pollScheduled = false
            self.view?.draw()
            if CACurrentMediaTime() < self.pollUntil { self.schedulePoll() }
        }
    }

    private func applyColorSpace() {
        (view?.layer as? CAMetalLayer)?.colorspace = displaySpace
    }

    // MARK: MTKViewDelegate (called on the main thread)

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated { needsRedraw = true }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { drawFrame(in: view) }
    }

    private func drawFrame(in view: MTKView) {
        drawCalls += 1
        if let out = output {
            let t = out.itemTime(forHostTime: CACurrentMediaTime())
            if out.hasNewPixelBuffer(forItemTime: t),
               let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                var img = CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
                if orientation != .up { img = img.oriented(orientation) }
                frame = img
                framesReceived += 1
                needsRedraw = true
            }
        }
        guard needsRedraw else { return }
        let ds = view.drawableSize
        guard ds.width > 0, ds.height > 0, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else { return }
        needsRedraw = false

        let scale = view.window?.backingScaleFactor ?? 2
        let final = Self.compose(frame ?? still, size: ds, cube: cube, compare: compare, split: split,
                                 crop: crop, inset: inset * scale)
        lastFinal = (final, ds)
        Self.render(final, to: drawable.texture, commandBuffer: cb)
        cb.present(drawable)
        cb.commit()
    }

    // MARK: Picture assembly (static, so `--selftest orientation` checks exactly what reaches the screen)

    nonisolated static let background = CIColor(red: 0.075, green: 0.075, blue: 0.08)

    /// Lays the frame out in a `size`-pixel canvas (Core Image coordinates, y up).
    nonisolated static func compose(_ source: CIImage?, size ds: CGSize, cube: BakedCube?, compare: CompareMode,
                                    split: CGFloat, crop: CGRect?, inset: CGFloat) -> CIImage {
        let bg = CIImage(color: background).cropped(to: CGRect(origin: .zero, size: ds))
        guard var src = source else { return bg }
        if let c = crop {
            let e = src.extent
            src = src.cropped(to: CGRect(x: e.minX + c.minX * e.width, y: e.maxY - c.maxY * e.height,
                                         width: c.width * e.width, height: c.height * e.height))
        }
        let ext = src.extent
        let area = CGSize(width: max(ds.width - 2 * inset, 1), height: max(ds.height - 2 * inset, 1))
        guard ext.width > 0, ext.height > 0 else { return bg }
        let s = min(area.width / ext.width, area.height / ext.height)
        let w = ext.width * s, h = ext.height * s
        let ox = ((ds.width - w) / 2).rounded(), oy = ((ds.height - h) / 2).rounded()
        let placed = src
            .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: ox, y: oy)), highQualityDownsample: true)
        let shown: CIImage
        switch compare {
        case .graded: shown = CIEnv.applyCube(placed, cube)
        case .original: shown = placed
        case .split:
            let x = ox + w * split
            shown = CIEnv.applyCube(placed, cube).cropped(to: CGRect(x: x, y: oy, width: ox + w - x, height: h))
                .composited(over: placed.cropped(to: CGRect(x: ox, y: oy, width: x - ox, height: h)))
        }
        return shown.cropped(to: CGRect(x: ox, y: oy, width: w, height: h)).composited(over: bg)
    }

    /// Core Image's origin is bottom-left, a texture's first row is the top of the screen:
    /// without `isFlipped` every clip shows upside down.
    nonisolated static func render(_ image: CIImage, to texture: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let dest = CIRenderDestination(width: texture.width, height: texture.height,
                                       pixelFormat: texture.pixelFormat, commandBuffer: commandBuffer) { texture }
        dest.colorSpace = nil
        dest.isFlipped = true
        _ = try? CIEnv.context.startTask(toRender: image, to: dest)
    }

    /// Renders into an offscreen texture and reads its rows top to bottom, as a display would.
    nonisolated static func screenshot(_ image: CIImage, size: CGSize, colorSpace: CGColorSpace) -> CGImage? {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0, let queue = CIEnv.device.makeCommandQueue(), let cb = queue.makeCommandBuffer() else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .shared
        guard let texture = CIEnv.device.makeTexture(descriptor: d) else { return nil }
        render(image, to: texture, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        var buf = Data(count: w * h * 4)
        buf.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: buf as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// SwiftUI host for the Metal preview surface.
struct MetalPreview: NSViewRepresentable {
    let renderer: PreviewRenderer

    func makeNSView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: CIEnv.device)
        v.colorPixelFormat = .bgr10a2Unorm
        v.framebufferOnly = false
        v.enableSetNeedsDisplay = false
        v.isPaused = true
        v.autoResizeDrawable = true
        v.clearColor = MTLClearColor(red: 0.075, green: 0.075, blue: 0.08, alpha: 1)
        renderer.attach(v)
        return v
    }

    func updateNSView(_ nsView: MTKView, context: Context) {}
}
