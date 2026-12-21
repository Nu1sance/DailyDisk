/// Applies only to the per-change ledger of published reports. A missing
/// preference on upgrade must never be interpreted as a finite lifetime.
public enum DetailRetention: Int, Codable, CaseIterable, Sendable {
    case sevenDays = 7
    case fourteenDays = 14
    case thirtyDays = 30
    case ninetyDays = 90
    case oneHundredEightyDays = 180
    case forever = 0

    public static let newInstallation: Self = .thirtyDays

    public var days: Int? { self == .forever ? nil : rawValue }

    public func shortens(_ previous: Self?) -> Bool {
        guard let days else { return false }
        return days < (previous?.days ?? Int.max)
    }
}
