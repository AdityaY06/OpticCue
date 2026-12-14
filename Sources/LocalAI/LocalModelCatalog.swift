import Foundation

/// Small, capable open models that run through Ollama (sizes from ollama.com/library, December 2026).
/// QAT (quantization-aware trained) builds keep quality close to full precision at roughly a quarter of the size.
struct LocalModelOption: Identifiable, Sendable, Equatable {
    var id: String { tag }
    let tag: String
    let displayName: String
    let downloadGB: Double
    /// Below this, the model will swap or fail to load.
    let minimumMemoryGB: Double
    /// Comfortable with a browser and OpticCue open alongside.
    let recommendedMemoryGB: Double
    let vision: Bool
    let contextK: Int
    /// 0–10 answer quality, comparable with ModelRanker scores.
    let quality: Double
    let blurb: String
}

enum LocalModelCatalog {
    static let options: [LocalModelOption] = [
        LocalModelOption(tag: "gemma3:1b-it-qat", displayName: "Gemma 3 1B", downloadGB: 1.0, minimumMemoryGB: 4, recommendedMemoryGB: 8, vision: false, contextK: 32, quality: 3.2, blurb: "Tiny text-only helper for very old Macs (uses OCR text, not screenshots)."),
        LocalModelOption(tag: "gemma3:4b-it-qat", displayName: "Gemma 3 4B", downloadGB: 4.0, minimumMemoryGB: 8, recommendedMemoryGB: 12, vision: true, contextK: 128, quality: 5.2, blurb: "Light vision model; a safe choice for 8 GB Intel Macs."),
        LocalModelOption(tag: "gemma4:e2b-it-qat", displayName: "Gemma 4 E2B", downloadGB: 4.3, minimumMemoryGB: 8, recommendedMemoryGB: 12, vision: true, contextK: 128, quality: 5.8, blurb: "Newest small Gemma; fast with images on 8 GB Apple Silicon."),
        LocalModelOption(tag: "gemma4:e4b-it-qat", displayName: "Gemma 4 E4B", downloadGB: 6.1, minimumMemoryGB: 12, recommendedMemoryGB: 16, vision: true, contextK: 128, quality: 6.6, blurb: "Best balance of speed and accuracy for 16 GB Macs."),
        LocalModelOption(tag: "gemma4:12b-it-qat", displayName: "Gemma 4 12B", downloadGB: 7.2, minimumMemoryGB: 16, recommendedMemoryGB: 24, vision: true, contextK: 256, quality: 7.2, blurb: "Noticeably stronger reasoning; wants 24 GB or more."),
        LocalModelOption(tag: "gemma4:26b-a4b-it-qat", displayName: "Gemma 4 26B (MoE)", downloadGB: 16, minimumMemoryGB: 32, recommendedMemoryGB: 36, vision: true, contextK: 256, quality: 7.8, blurb: "Mixture-of-experts: 26B knowledge at near-4B speed. 32 GB+ Macs."),
        LocalModelOption(tag: "gemma4:31b-it-qat", displayName: "Gemma 4 31B", downloadGB: 19, minimumMemoryGB: 48, recommendedMemoryGB: 64, vision: true, contextK: 256, quality: 8.0, blurb: "Largest Gemma 4; near-API quality on 48–64 GB+ Macs."),
    ]

    enum Fit: Sendable, Equatable {
        case recommended
        case good
        case tight
        case tooLarge(String)

        var label: String {
            switch self {
            case .recommended: return "Best for this Mac"
            case .good: return "Runs well"
            case .tight: return "Will run, but tight"
            case .tooLarge(let why): return why
            }
        }
    }

    static func fit(of option: LocalModelOption, on system: SystemProfile) -> Fit {
        if system.freeDiskGB < option.downloadGB + 2 {
            return .tooLarge("Needs \(Int(ceil(option.downloadGB + 2))) GB free disk")
        }
        if system.memoryGB + 0.5 < option.minimumMemoryGB {
            return .tooLarge("Needs \(Int(option.minimumMemoryGB)) GB RAM")
        }
        // Without a GPU, only small models answer within a quiz timer.
        if !system.isAppleSilicon && option.downloadGB > 4.5 {
            return .tooLarge("Too slow on an Intel CPU")
        }
        if system.memoryGB + 0.5 < option.recommendedMemoryGB {
            return .tight
        }
        return .good
    }

    /// Highest-quality model that runs comfortably; falls back to the best model that merely fits.
    static func recommendation(for system: SystemProfile) -> (option: LocalModelOption, reason: String)? {
        // Screenshots need a vision model, so a text-only model is only chosen when nothing else fits.
        let comfortable = options.filter { fit(of: $0, on: system) == .good && $0.vision }
        if let best = comfortable.max(by: { $0.quality < $1.quality }) {
            let reason = system.isAppleSilicon
                ? "Largest model that leaves room for your browser in \(Int(system.memoryGB.rounded())) GB of unified memory, accelerated by the Metal GPU."
                : "Intel Macs run models on the CPU, so a compact model keeps answers within a few seconds."
            return (best, reason)
        }
        // Limited memory: the strongest model whose weights stay within ~55% of RAM, preferring vision.
        let tight = options.filter { fit(of: $0, on: system) == .tight && $0.downloadGB <= system.memoryGB * 0.55 }
        if let best = tight.max(by: { ($0.vision ? 1 : 0, $0.quality) < ($1.vision ? 1 : 0, $1.quality) }) {
            return (best, "Your Mac has \(Int(system.memoryGB.rounded())) GB of memory, so a compact model is suggested. Close heavy apps while quizzes run.")
        }
        let anyFit = options.filter {
            if case .tooLarge = fit(of: $0, on: system) { return false }
            return true
        }
        if let smallest = anyFit.min(by: { $0.downloadGB < $1.downloadGB }) {
            return (smallest, "Only the smallest model fits this Mac's free memory or disk space.")
        }
        return nil
    }
}
