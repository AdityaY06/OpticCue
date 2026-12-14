import Foundation

/// The Mac's hardware as it matters for running a local model.
struct SystemProfile: Sendable, Equatable {
    let chipName: String
    let isAppleSilicon: Bool
    let memoryGB: Double
    let performanceCores: Int
    let freeDiskGB: Double

    static func current() -> SystemProfile {
        SystemProfile(
            chipName: sysctlString("machdep.cpu.brand_string") ?? (isArm64() ? "Apple Silicon" : "Intel"),
            isAppleSilicon: isArm64(),
            memoryGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
            performanceCores: sysctlInt("hw.perflevel0.physicalcpu") ?? ProcessInfo.processInfo.activeProcessorCount,
            freeDiskGB: freeDiskSpaceGB()
        )
    }

    var summary: String {
        let accel = isAppleSilicon ? "Metal GPU" : "CPU only"
        return "\(chipName) · \(Int(memoryGB.rounded())) GB RAM · \(accel) · \(Int(freeDiskGB)) GB free"
    }

    private static func isArm64() -> Bool {
        // True for native arm64 and for an x86_64 build running under Rosetta on Apple Silicon.
        sysctlInt("hw.optional.arm64") == 1
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    private static func freeDiskSpaceGB() -> Double {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage {
            return Double(bytes) / 1_073_741_824
        }
        return 0
    }
}
