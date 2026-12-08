import Foundation
import Security

/// Validates the code-signing requirement that the agent applies to incoming XPC connections.
///
/// The requirement comes from the per-configuration build setting `AGENTUNDO_CLIENT_REQUIREMENT`,
/// embedded in the agent's Info.plist. If it is missing, still a placeholder, or does not compile,
/// the agent must accept no connections at all: never fall back to accepting everyone.
public enum ClientRequirement {
    public enum Problem: Error, Equatable, Sendable {
        case missing
        case placeholder
        case invalid
    }

    public static func validate(_ requirement: String?) -> Result<String, Problem> {
        guard let requirement = requirement?.trimmingCharacters(in: .whitespacesAndNewlines),
              !requirement.isEmpty else {
            return .failure(.missing)
        }
        if requirement.contains("YOUR_TEAM_ID") || requirement.contains("subject.OU] = \"\"") {
            return .failure(.placeholder)
        }
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess,
              compiled != nil else {
            return .failure(.invalid)
        }
        return .success(requirement)
    }
}
