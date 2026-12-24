import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// GPU render path: AVFoundation decode (VideoToolbox) → Core Image on Metal
/// (crop, Lanczos scale, the *same* baked cube as the preview) → 10-bit 4:2:0
/// frames streamed into ffmpeg, which only encodes. ffmpeg has no GPU LUT
/// filter on macOS, so this keeps every pixel operation on the GPU.
struct GPURenderSpec: @unchecked Sendable {
    let source: URL
    let orientation: CGImagePropertyOrientation
    let inPoint: Double
    let outPoint: Double
    let speed: Double
    let outRate: Double
    let crop: PixelRect          // display pixels, top-left origin
    let outWidth: Int
    let outHeight: Int
    let cube: BakedCube?

    var expectedFrames: Int { max(1, Int(((outPoint - inPoint) / speed * outRate).rounded())) }
}

enum GPUPipelineError: LocalizedError {
    case reader(String), render, pipe(Int32)
    var errorDescription: String? {
        switch self {
        case .reader(let s): "Could not decode source: \(s)"
        case .render: "GPU render failed"
        case .pipe(let e): "Encoder pipe closed (\(String(cString: strerror(e))))"
        }
    }
}

final class GPUPipeline: @unchecked Sendable {
    private let spec: GPURenderSpec
    private let cancelled: () -> Bool

    init(spec: GPURenderSpec, cancelled: @escaping () -> Bool) {
        self.spec = spec
        self.cancelled = cancelled
    }

    /// Streams p010le frames to `fd`. Returns the number of frames written.
    func run(to fd: Int32, progress: @escaping (Double) -> Void) throws -> Int {
        let asset = AVURLAsset(url: spec.source)
        let sem = DispatchSemaphore(value: 0)
        var track: AVAssetTrack?
        Task.detached { track = try? await asset.loadTracks(withMediaType: .video).first; sem.signal() }
        sem.wait()
        guard let track else { throw GPUPipelineError.reader("no video track") }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw GPUPipelineError.reader(error.localizedDescription) }
        // AVAssetReader clamps the timestamp of the frame overlapping the range start,
        // so decode from a little earlier and pick frames by their true timestamps.
        let start = CMTime(seconds: max(0, spec.inPoint - 0.5), preferredTimescale: 60000)
        let end = CMTime(seconds: spec.outPoint + 0.5, preferredTimescale: 60000)
        reader.timeRange = CMTimeRange(start: start, end: end)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw GPUPipelineError.reader(reader.error?.localizedDescription ?? "start failed") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let w = spec.outWidth, h = spec.outHeight
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &pool)
        guard let pool else { throw GPUPipelineError.render }

        // Writer stage runs concurrently with GPU rendering of the next frame.
        let writeQueue = DispatchQueue(label: "clipgrade.pipe", qos: .userInitiated)
        let inFlight = DispatchSemaphore(value: 3)
        let frameBytes = w * h * 3
        var writeError: Int32 = 0
        let errLock = NSLock()

        var nextTick = 0
        var written = 0
        var lastPTS = -Double.infinity
        let total = spec.expectedFrames
        let tickDur = 1 / spec.outRate

        enum Step { case next, stop }
        var renderFailed = false
        loop: while true {
            // Drain Core Image / AVFoundation temporaries (IOSurface-backed 4K frames) every
            // frame; a detached thread otherwise only drains its pool when it exits.
            let step: Step = autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return .stop }
                if cancelled() || errLock.withLock({ writeError }) != 0 { return .stop }
                guard let src = CMSampleBufferGetImageBuffer(sample) else { return .next }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                var dur = CMSampleBufferGetDuration(sample).seconds
                if !dur.isFinite || dur <= 0 { dur = lastPTS.isFinite ? pts - lastPTS : 1 / 30 }
                if pts >= spec.outPoint - 1e-6 && nextTick > 0 { return .stop }
                lastPTS = pts
                // Constant-rate output like ffmpeg's fps filter: every output tick that falls
                // before the midpoint to the next source frame shows this frame (drops or repeats).
                let u = (pts - spec.inPoint) / spec.speed
                let du = dur / spec.speed
                var emits = 0
                while nextTick < total && Double(nextTick) * tickDur < u + du / 2 - 1e-9 {
                    emits += 1
                    nextTick += 1
                }
                if emits == 0 { return .next }

                var dstOut: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOut)
                guard let dst = dstOut else { renderFailed = true; return .stop }
                CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)

                let image = Self.process(CIImage(cvPixelBuffer: src, options: [.colorSpace: NSNull()]), spec: spec)
                CIEnv.context.render(image, to: dst, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)

                for _ in 0..<emits {
                    inFlight.wait()
                    writeQueue.async {
                        defer { inFlight.signal() }
                        if errLock.withLock({ writeError }) != 0 { return }
                        let e = autoreleasepool { Self.writeP010(dst, width: w, height: h, frameBytes: frameBytes, to: fd) }
                        if e != 0 { errLock.withLock { writeError = e } }
                    }
                    written += 1
                }
                if written % 8 == 0 { progress(min(1, Double(written) / Double(total))) }
                return .next
            }
            if step == .stop { break loop }
        }
        if renderFailed { throw GPUPipelineError.render }
        writeQueue.sync {}
        if reader.status == .failed {
            let e = reader.error as NSError?
            let lastPTS = lastPTS
            if ProcessInfo.processInfo.environment["CLIPGRADE_TRACE"] != nil {
                FileHandle.standardError.write(Data("reader failed after \(written)/\(total) frames at pts \(lastPTS): \(e?.domain ?? "") \(e?.code ?? 0) \(e?.userInfo ?? [:])\n".utf8))
            }
            throw GPUPipelineError.reader(reader.error?.localizedDescription ?? "decode failed")
        }
        let e = errLock.withLock { writeError }
        if e != 0 && !cancelled() { throw GPUPipelineError.pipe(e) }
        progress(1)
        return written
    }

    /// Orientation, crop, Lanczos resize, grade — identical maths to the preview.
    static func process(_ input: CIImage, spec: GPURenderSpec) -> CIImage {
        var img = input
        if spec.orientation != .up { img = img.oriented(spec.orientation) }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        let H = img.extent.height
        let c = spec.crop
        let r = CGRect(x: CGFloat(c.x), y: H - CGFloat(c.y + c.h), width: CGFloat(c.w), height: CGFloat(c.h))
        if r != img.extent {
            img = img.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        }
        if spec.outWidth != c.w || spec.outHeight != c.h {
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = img.clampedToExtent()
            f.scale = Float(spec.outHeight) / Float(c.h)
            f.aspectRatio = (Float(spec.outWidth) / Float(c.w)) / f.scale
            img = f.outputImage ?? img
        }
        img = img.cropped(to: CGRect(x: 0, y: 0, width: spec.outWidth, height: spec.outHeight))
        return CIEnv.applyCube(img, spec.cube)
    }

    /// Packs both planes contiguously (p010le) and writes them to the pipe.
    private static func writeP010(_ pb: CVPixelBuffer, width w: Int, height h: Int, frameBytes: Int, to fd: Int32) -> Int32 {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let rowBytes = w * 2
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { return EIO }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let rows = plane == 0 ? h : h / 2
            if stride == rowBytes {
                if let e = writeAll(fd, base, rowBytes * rows) { return e }
            } else {
                for y in 0..<rows {
                    if let e = writeAll(fd, base + y * stride, rowBytes) { return e }
                }
            }
        }
        return 0
    }

    private static func writeAll(_ fd: Int32, _ ptr: UnsafeRawPointer, _ count: Int) -> Int32? {
        var off = 0
        while off < count {
            let n = Darwin.write(fd, ptr + off, count - off)
            if n < 0 {
                if errno == EINTR { continue }
                return errno
            }
            off += n
        }
        return nil
    }
}
