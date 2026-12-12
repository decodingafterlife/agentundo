import Testing

/// Names the safety rules (`R1`...) and test-matrix rows (`M01`...) of `docs/safety.md` that a test
/// or suite covers. It changes nothing at run time: the safety coverage test reads these from the
/// test sources and fails if a rule or row has no test and no deferred marker, or if a test names
/// an ID the document does not have.
public struct SafetyCoverage: TestTrait, SuiteTrait {
    public let ids: [String]
}

extension Trait where Self == SafetyCoverage {
    /// `@Test("...", .safety("R2", "M23"))`: this test covers rule 2 and matrix row 23.
    public static func safety(_ ids: String...) -> SafetyCoverage { SafetyCoverage(ids: ids) }
}
