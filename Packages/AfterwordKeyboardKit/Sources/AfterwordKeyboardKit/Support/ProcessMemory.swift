import AfterwordCore
import CoreML
import Darwin
import Foundation

/// What this process uses and may still use, as iOS counts it.
public struct ProcessMemory: CustomStringConvertible, Sendable {
    public var footprint: Int
    /// `os_proc_available_memory`: 0 where iOS sets no limit.
    public var available: Int
    /// The Neural Engine's memory for this process, outside the footprint iOS limits.
    public var neural: Int

    public var limit: Int { footprint + available }

    public static func current() -> ProcessMemory {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let available = Int(os_proc_available_memory())
        guard result == KERN_SUCCESS else { return ProcessMemory(footprint: 0, available: available, neural: 0) }
        return ProcessMemory(
            footprint: Int(info.phys_footprint),
            available: available,
            neural: Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
        )
    }

    public static func megabytes(_ bytes: Int) -> Double { Double(bytes) / 1_048_576 }

    /// The same sample as key=value fields for a diagnostics line (`KeyboardDiagnosticsLine`).
    public var fields: [(String, String?)] {
        [
            ("footprintMB", KeyboardDiagnosticsLine.megabytes(footprint)),
            ("availableMB", KeyboardDiagnosticsLine.megabytes(available)),
            ("limitMB", KeyboardDiagnosticsLine.megabytes(limit)),
            ("neuralMB", KeyboardDiagnosticsLine.megabytes(neural)),
        ]
    }

    public var description: String {
        String(
            format: "[limit %.0f MB, footprint %.1f MB, available %.1f MB, neural %.0f MB]",
            Self.megabytes(limit), Self.megabytes(footprint), Self.megabytes(available), Self.megabytes(neural)
        )
    }
}

/// Core ML's own plan for a compiled model, for when a load's Neural Engine memory isn't reported.
public enum NeuralEnginePlan {
    /// The weighted share (0...1) of `model`'s work Core ML plans for the Neural Engine.
    public static func share(of model: URL) async -> Double {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(contentsOf: model, configuration: configuration),
              case .program(let program) = plan.modelStructure else { return 0 }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred { neural += weight }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return total > 0 ? neural / total : 0
    }
}
