import Foundation

/// A curated look that ships with the app. Like a saved preset it is a partial recipe (a JSON
/// merge patch of numeric develop settings), applied as one history group with an Amount fader.
public struct BuiltInPreset: Identifiable, Sendable, Equatable {
    public enum Category: String, CaseIterable, Sendable, Identifiable {
        case natural, portrait, landscape, film, blackAndWhite, cinematic

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .natural: "Clean"
            case .portrait: "Portrait"
            case .landscape: "Landscape"
            case .film: "Film"
            case .blackAndWhite: "B&W"
            case .cinematic: "Cinematic"
            }
        }
    }

    public let id: String
    public let name: String
    public let category: Category
    public let settingsJSON: String

    public var settings: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(settingsJSON.utf8)) as? [String: Any]) ?? [:]
    }
}

public enum BuiltInPresets {
    public static let all: [BuiltInPreset] = build()

    public static func presets(in category: BuiltInPreset.Category?) -> [BuiltInPreset] {
        guard let category else { return all }
        return all.filter { $0.category == category }
    }

    private typealias Values = [String: Double]
    private typealias Wheel = (hue: Double, sat: Double, lum: Double)

    private static func make(
        _ id: String, _ name: String, _ category: BuiltInPreset.Category,
        tone: Values = [:], color: Values = [:],
        shadows: Wheel? = nil, midtones: Wheel? = nil, highlights: Wheel? = nil, balance: Double? = nil,
        hslSat: Values = [:], hslLum: Values = [:], hslHue: Values = [:],
        vignette: Double? = nil, grain: Double? = nil, sharpen: Double? = nil
    ) -> BuiltInPreset {
        var settings: [String: Any] = [:]
        if !tone.isEmpty { settings["tone"] = tone }
        var colorNode: [String: Any] = color
        var grading: [String: Any] = [:]
        for (key, wheel) in [("shadows", shadows), ("midtones", midtones), ("highlights", highlights)] {
            if let w = wheel { grading[key] = ["hue": w.hue, "saturation": w.sat, "luminance": w.lum] }
        }
        if let balance { grading["balance"] = balance }
        if !grading.isEmpty { colorNode["grading"] = grading }
        var hsl: [String: Any] = [:]
        if !hslHue.isEmpty { hsl["hue"] = hslHue }
        if !hslSat.isEmpty { hsl["saturation"] = hslSat }
        if !hslLum.isEmpty { hsl["luminance"] = hslLum }
        if !hsl.isEmpty { colorNode["hsl"] = hsl }
        if !colorNode.isEmpty { settings["color"] = colorNode }
        var effects: [String: Any] = [:]
        if let vignette { effects["vignette"] = ["amount": vignette] }
        if let grain { effects["grain"] = ["amount": grain] }
        if !effects.isEmpty { settings["effects"] = effects }
        if let sharpen { settings["detail"] = ["sharpening": ["amount": sharpen]] }
        return BuiltInPreset(id: "builtin/\(id)", name: name, category: category,
                             settingsJSON: DevelopController.encode(settings) ?? "{}")
    }

    private static func build() -> [BuiltInPreset] {
        let mono: Values = ["saturation": -100, "vibrance": -100]
        return [
            // Clean
            make("clean-natural", "Natural", .natural, tone: ["contrast": 8, "clarity": 6, "texture": 8], color: ["vibrance": 8], sharpen: 8),
            make("clean-bright", "Bright & Airy", .natural, tone: ["exposure": 0.45, "shadows": 30, "highlights": -20, "whites": 12, "blacks": 8, "contrast": -8], color: ["vibrance": 10, "saturation": -4]),
            make("clean-crisp", "Crisp", .natural, tone: ["contrast": 14, "clarity": 18, "texture": 20, "dehaze": 6], color: ["vibrance": 10], sharpen: 18),
            make("clean-soft", "Soft Glow", .natural, tone: ["contrast": -12, "clarity": -18, "highlights": -12, "shadows": 14, "texture": -10], color: ["vibrance": 6]),
            make("clean-punch", "Pop", .natural, tone: ["contrast": 18, "whites": 10, "blacks": -10], color: ["vibrance": 22, "saturation": 8]),
            make("clean-flat", "Flat Base", .natural, tone: ["contrast": -22, "highlights": -30, "shadows": 30, "whites": -10, "blacks": 12], color: ["saturation": -6]),
            // Portrait
            make("portrait-soft-skin", "Soft Skin", .portrait, tone: ["clarity": -16, "texture": -18, "contrast": -4, "highlights": -10, "shadows": 12], hslSat: ["orange": -6, "red": -6], hslLum: ["orange": 10, "red": 6], sharpen: 4),
            make("portrait-warm", "Warm Portrait", .portrait, tone: ["exposure": 0.15, "contrast": 4, "highlights": -14, "shadows": 12], color: ["vibrance": 8], shadows: (30, 12, 0), highlights: (42, 16, 0), hslLum: ["orange": 8]),
            make("portrait-golden", "Golden Hour", .portrait, tone: ["exposure": 0.2, "highlights": -18, "shadows": 16, "whites": 8], color: ["vibrance": 10], midtones: (38, 14, 0), highlights: (45, 22, 0), vignette: -10),
            make("portrait-matte", "Matte", .portrait, tone: ["contrast": -14, "blacks": 24, "highlights": -10, "clarity": -6], color: ["saturation": -8], shadows: (210, 10, 0), highlights: (40, 8, 0)),
            make("portrait-studio", "Studio", .portrait, tone: ["exposure": 0.1, "contrast": 12, "clarity": 8, "whites": 8, "blacks": -6], color: ["saturation": -4], vignette: -14, sharpen: 12),
            make("portrait-dramatic", "Dramatic", .portrait, tone: ["contrast": 24, "highlights": -22, "shadows": -12, "blacks": -14, "clarity": 12], color: ["saturation": -14], vignette: -26, grain: 8),
            // Landscape
            make("landscape-vivid", "Vivid", .landscape, tone: ["contrast": 14, "dehaze": 10, "clarity": 14, "texture": 14], color: ["vibrance": 26, "saturation": 6], hslSat: ["green": 10, "blue": 10], sharpen: 16),
            make("landscape-dawn", "Sunrise", .landscape, tone: ["exposure": 0.1, "highlights": -28, "shadows": 24, "contrast": 8, "dehaze": 6], color: ["vibrance": 18], shadows: (240, 12, 0), midtones: (30, 10, 0), highlights: (38, 20, 0)),
            make("landscape-moody", "Moody Sky", .landscape, tone: ["exposure": -0.2, "contrast": 16, "highlights": -30, "dehaze": 16, "clarity": 16], color: ["saturation": -10, "vibrance": 6], hslLum: ["blue": -22, "aqua": -16], vignette: -20),
            make("landscape-forest", "Deep Forest", .landscape, tone: ["contrast": 10, "shadows": 12, "dehaze": 8, "clarity": 10], color: ["vibrance": 12], shadows: (170, 10, 0), hslSat: ["green": 14], hslLum: ["green": -14], hslHue: ["green": -8, "yellow": -8]),
            make("landscape-coast", "Coastal", .landscape, tone: ["exposure": 0.2, "contrast": 8, "dehaze": 8, "whites": 10], color: ["vibrance": 18], shadows: (200, 10, 0), hslSat: ["aqua": 16, "blue": 12], hslLum: ["aqua": -8]),
            make("landscape-autumn", "Autumn", .landscape, tone: ["contrast": 12, "clarity": 10, "dehaze": 6], color: ["vibrance": 16], highlights: (40, 14, 0), hslSat: ["orange": 16, "yellow": 14, "red": 10], hslHue: ["yellow": -10, "green": -14]),
            // Film
            make("film-warm-negative", "Warm Negative", .film, tone: ["contrast": 10, "blacks": 14, "highlights": -10], color: ["saturation": 4], shadows: (205, 14, 0), highlights: (42, 20, 0), grain: 24),
            make("film-faded", "Faded Kodak", .film, tone: ["contrast": -10, "blacks": 26, "highlights": -8, "whites": -6], color: ["saturation": -10], shadows: (190, 14, 0), highlights: (50, 18, 0), grain: 30),
            make("film-cool-slide", "Cool Slide", .film, tone: ["contrast": 20, "whites": 8, "blacks": -8], color: ["saturation": 10], shadows: (215, 16, 0), highlights: (180, 8, 0), vignette: -10, grain: 14),
            make("film-vivid-reversal", "Vivid Reversal", .film, tone: ["contrast": 24, "blacks": -14], color: ["saturation": 18, "vibrance": 10], vignette: -14, grain: 12),
            make("film-pastel", "Pastel 400", .film, tone: ["exposure": 0.2, "contrast": -16, "blacks": 20, "shadows": 12], color: ["saturation": -12], shadows: (330, 12, 0), highlights: (60, 12, 0), grain: 22),
            make("film-instant", "Instant", .film, tone: ["contrast": 6, "blacks": 18, "highlights": -14], color: ["saturation": -4], shadows: (150, 14, 0), midtones: (50, 14, 0), vignette: -30, grain: 18),
            make("film-cross", "Cross Process", .film, tone: ["contrast": 20, "blacks": 6], color: ["saturation": 6], shadows: (170, 26, 0), highlights: (55, 30, 0), balance: 10, grain: 16),
            // B&W
            make("bw-classic", "Classic B&W", .blackAndWhite, tone: ["contrast": 14, "clarity": 8], color: mono, sharpen: 10),
            make("bw-high-contrast", "High Contrast", .blackAndWhite, tone: ["contrast": 40, "whites": 12, "blacks": -22, "clarity": 16], color: mono, vignette: -16, grain: 12),
            make("bw-soft", "Soft Silver", .blackAndWhite, tone: ["contrast": -8, "highlights": -14, "shadows": 18, "clarity": -8], color: mono),
            make("bw-red-filter", "Red Filter", .blackAndWhite, tone: ["contrast": 18], color: mono, hslLum: ["red": 40, "orange": 30, "yellow": 20, "blue": -45, "aqua": -35]),
            make("bw-noir", "Noir", .blackAndWhite, tone: ["exposure": -0.2, "contrast": 34, "highlights": -20, "blacks": -26, "clarity": 18], color: mono, vignette: -34, grain: 20),
            make("bw-film-grain", "Tri-X Grain", .blackAndWhite, tone: ["contrast": 20, "blacks": 6, "clarity": 6], color: mono, grain: 42),
            // Cinematic
            make("cine-teal-orange", "Teal & Orange", .cinematic, tone: ["contrast": 14, "highlights": -12, "blacks": 6], color: ["vibrance": 6], shadows: (195, 28, 0), highlights: (35, 26, 0), balance: 6, hslSat: ["orange": 8, "aqua": 10], vignette: -12),
            make("cine-blockbuster", "Blockbuster", .cinematic, tone: ["contrast": 22, "clarity": 10, "blacks": -8], color: ["saturation": -6], shadows: (200, 32, 0), highlights: (38, 30, 0), vignette: -20, grain: 8),
            make("cine-noir-green", "Neo Noir", .cinematic, tone: ["exposure": -0.25, "contrast": 20, "blacks": -10, "highlights": -18], color: ["saturation": -22], shadows: (150, 24, 0), highlights: (60, 10, 0), vignette: -30),
            make("cine-golden-dusk", "Golden Dusk", .cinematic, tone: ["exposure": -0.1, "contrast": 12, "highlights": -20, "shadows": 12], color: ["vibrance": 10], shadows: (250, 20, 0), midtones: (35, 14, 0), highlights: (42, 28, 0), vignette: -18),
            make("cine-bleach", "Bleach Bypass", .cinematic, tone: ["contrast": 30, "clarity": 18, "blacks": -10, "whites": 6], color: ["saturation": -34, "vibrance": -6], vignette: -14, grain: 18),
            make("cine-muted", "Muted Drama", .cinematic, tone: ["contrast": 10, "blacks": 14, "highlights": -16], color: ["saturation": -20, "vibrance": -4], shadows: (215, 16, 0), highlights: (45, 10, 0), vignette: -16),
        ]
    }
}
