import Foundation

/// All grading parameters for one clip. Every parameter is a per-pixel colour
/// transform, so the whole grade bakes into a single 3D LUT that is used by
/// both the GPU preview (Core Image) and the export (ffmpeg lut3d).
struct Grade: Codable, Hashable, Sendable {
    var lutName: String?
    var lutStrength: Double = 1
    var exposure: Double = 0      // stops
    var contrast: Double = 0      // -1 ... 1
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0
    var temperature: Double = 0
    var tint: Double = 0
    var vibrance: Double = 0
    var saturation: Double = 0

    init(lutName: String? = nil) { self.lutName = lutName }

    var hasAdjustments: Bool {
        exposure != 0 || contrast != 0 || highlights != 0 || shadows != 0 || whites != 0
            || blacks != 0 || temperature != 0 || tint != 0 || vibrance != 0 || saturation != 0
    }
    var usesLUT: Bool { lutName != nil && lutStrength > 0 }
    var isIdentity: Bool { !usesLUT && !hasAdjustments }

    private enum CodingKeys: String, CodingKey {
        case lutName, lutStrength, exposure, contrast, highlights, shadows, whites, blacks
        case temperature, tint, vibrance, saturation
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v(_ k: CodingKeys, _ d: Double = 0) -> Double { (try? c.decodeIfPresent(Double.self, forKey: k)) ?? d }
        lutName = try? c.decodeIfPresent(String.self, forKey: .lutName)
        lutStrength = v(.lutStrength, 1)
        exposure = v(.exposure); contrast = v(.contrast)
        highlights = v(.highlights); shadows = v(.shadows)
        whites = v(.whites); blacks = v(.blacks)
        temperature = v(.temperature); tint = v(.tint)
        vibrance = v(.vibrance); saturation = v(.saturation)
    }
}

/// Slider definitions used by the inspector.
struct GradeControl: Identifiable {
    let id: String
    let label: String
    let keyPath: WritableKeyPath<Grade, Double>
    let range: ClosedRange<Double>
    let display: (Double) -> String

    static func signedPercent(_ v: Double) -> String {
        let p = Int((v * 100).rounded())
        return p == 0 ? "0" : String(format: "%+d", p)
    }

    static let light: [GradeControl] = [
        .init(id: "exposure", label: "Exposure", keyPath: \.exposure, range: -3...3,
              display: { $0 == 0 ? "0.00" : String(format: "%+.2f", $0) }),
        .init(id: "contrast", label: "Contrast", keyPath: \.contrast, range: -1...1, display: signedPercent),
        .init(id: "highlights", label: "Highlights", keyPath: \.highlights, range: -1...1, display: signedPercent),
        .init(id: "shadows", label: "Shadows", keyPath: \.shadows, range: -1...1, display: signedPercent),
        .init(id: "whites", label: "Whites", keyPath: \.whites, range: -1...1, display: signedPercent),
        .init(id: "blacks", label: "Blacks", keyPath: \.blacks, range: -1...1, display: signedPercent),
    ]
    static let color: [GradeControl] = [
        .init(id: "temperature", label: "Temperature", keyPath: \.temperature, range: -1...1, display: signedPercent),
        .init(id: "tint", label: "Tint", keyPath: \.tint, range: -1...1, display: signedPercent),
        .init(id: "vibrance", label: "Vibrance", keyPath: \.vibrance, range: -1...1, display: signedPercent),
        .init(id: "saturation", label: "Saturation", keyPath: \.saturation, range: -1...1, display: signedPercent),
    ]
}

/// Everything stored per clip in the folder's sidecar file.
struct ClipState: Codable, Hashable, Sendable {
    var grade = Grade()
    var inPoint: Double?
    var outPoint: Double?
    var speed: Double = 1
    var framing = Framing()

    init(grade: Grade = Grade()) { self.grade = grade }

    private enum CodingKeys: String, CodingKey { case grade, inPoint, outPoint, speed, framing }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grade = (try? c.decodeIfPresent(Grade.self, forKey: .grade)) ?? Grade()
        inPoint = try? c.decodeIfPresent(Double.self, forKey: .inPoint)
        outPoint = try? c.decodeIfPresent(Double.self, forKey: .outPoint)
        speed = (try? c.decodeIfPresent(Double.self, forKey: .speed)) ?? 1
        framing = (try? c.decodeIfPresent(Framing.self, forKey: .framing)) ?? Framing()
    }
}
