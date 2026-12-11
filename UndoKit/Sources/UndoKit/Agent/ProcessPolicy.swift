import Darwin

/// Process-wide settings the agent applies first thing at launch, before any other thread exists.
public enum ProcessPolicy {
    /// Turns off materializing iCloud (File Provider) dataless files for the whole process: reading
    /// a placeholder then fails instead of downloading it. The store also sets it per thread for its
    /// own work; this covers every other thread (Foundation, XPC, GRDB).
    public static func disableDatalessMaterialization() throws {
        guard setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                             IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw StoreFiles.Problem.system("setiopolicy_np", path: "", errno: errno)
        }
    }

    /// Whether the process-wide setting is in effect.
    public static func datalessMaterializationIsOff() -> Bool {
        getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    }
}
