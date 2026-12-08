import Darwin
import Foundation

/// Snapshot of the current process's real physical memory footprint (matching macOS Activity Monitor).
public struct MemoryFootprintSample: Sendable, Equatable {
    /// Mach `phys_footprint` in bytes (primary metric tracked by Activity Monitor).
    public let physicalFootprintBytes: UInt64
    /// Mach resident set size in bytes.
    public let residentBytes: UInt64
    public let timestamp: Date

    public init(physicalFootprintBytes: UInt64, residentBytes: UInt64, timestamp: Date = Date()) {
        self.physicalFootprintBytes = physicalFootprintBytes
        self.residentBytes = residentBytes
        self.timestamp = timestamp
    }

    public var physicalFootprintMB: Double {
        Double(physicalFootprintBytes) / (1024.0 * 1024.0)
    }

    public var residentMB: Double {
        Double(residentBytes) / (1024.0 * 1024.0)
    }

    public var formattedPhysicalFootprint: String {
        String(format: "%.1f MB", physicalFootprintMB)
    }
}

/// On-demand (zero background timer) process memory sampler using Darwin `task_info`.
public enum MemoryFootprintMonitor {
    /// PRD hard idle memory budget in MiB.
    public static let idleBudgetMB: Double = 25.0

    public static func currentSample() -> MemoryFootprintSample? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )

        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }

        guard result == KERN_SUCCESS else {
            return nil
        }

        return MemoryFootprintSample(
            physicalFootprintBytes: info.phys_footprint,
            residentBytes: info.resident_size
        )
    }
}
