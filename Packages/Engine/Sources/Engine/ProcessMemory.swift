import Darwin

/// The process's own memory use, for soak-test reports.
public enum ProcessMemory {
    /// Physical footprint in bytes (the figure Activity Monitor and `vmmap -summary` show as
    /// "Physical footprint"), or nil if the kernel does not answer. One `task_info` call: cheap, but
    /// meant for reports, not for every frame.
    public static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    /// `memory     : footprint=317.9 MB`, the line the engine reports print.
    public static func reportLine() -> String {
        "memory     : " + footprintDescription(physicalFootprint())
    }

    static func footprintDescription(_ bytes: UInt64?) -> String {
        guard let bytes else { return "footprint=unavailable" }
        return "footprint=" + String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
}
