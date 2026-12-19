import Foundation
import MachO

/// Keys that the build writes into each target's Info.plist from build settings, so identifiers are
/// defined once in `project.yml` and never hard-coded in Swift.
public enum AgentInfoKey {
    /// Mach service name of the agent's XPC listener.
    public static let machServiceName = "AUAgentMachServiceName"
    /// Code-signing requirement that incoming XPC connections must satisfy (agent only).
    public static let clientRequirement = "AUClientRequirement"
    /// File name of the agent's launchd plist in `Contents/Library/LaunchAgents` (app only).
    public static let launchAgentPlistName = "AUAgentPlistName"
    /// The app's bundle identifier, whose preferences hold the user's settings (CLI only).
    public static let appBundleIdentifier = "AUAppBundleIdentifier"
}

/// Reads the Info.plist of the running executable.
///
/// The agent and the CLI are bare executables inside the app bundle. `Bundle.main` can resolve to the
/// enclosing app for them, so their own Info.plist is read from the `__TEXT,__info_plist` section that
/// the linker embeds (`CREATE_INFOPLIST_SECTION_IN_BINARY`). The app has no such section and falls back
/// to `Bundle.main`.
public enum RuntimeInfo {
    public static func string(_ key: String) -> String? {
        let value = embeddedInfoPlist?[key] ?? (Bundle.main.infoDictionary?[key] as? String)
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// String values of the embedded Info.plist (the only kind we read), or nil if there is none.
    public static let embeddedInfoPlist: [String: String]? = {
        guard let header = _dyld_get_image_header(0) else { return nil }
        var size: UInt = 0
        let raw = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
        guard let data = getsectiondata(raw, "__TEXT", "__info_plist", &size), size > 0 else {
            return nil
        }
        let bytes = Data(bytes: data, count: Int(size))
        let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        return plist?.compactMapValues { $0 as? String }
    }()
}
