/// What the engine knows about the license when cleanup runs. History is shortened only on a
/// confirmed answer: without a license key the tier is Free (no network needed); with a key that
/// cannot be verified (offline, a failed check, an expired cache) cleanup keeps the Pro window.
public enum LicenseStatus: Sendable, Equatable {
    /// No license key was ever entered: confirmed Free.
    case noKey
    /// The license server's answer, or a still-valid cached one.
    case confirmed(LicenseTier)
    /// A key exists but its state cannot be confirmed now.
    case unverified

    /// The tier whose window cleanup keeps.
    public var retentionTier: LicenseTier {
        switch self {
        case .noKey: .free
        case .confirmed(let tier): tier
        case .unverified: .pro
        }
    }
}
