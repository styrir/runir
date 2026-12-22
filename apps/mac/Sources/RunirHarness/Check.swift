import Foundation

/// What a check found. No problems is a pass.
public struct Outcome: Sendable {
    public struct Problem: Sendable, Equatable {
        /// Where, in words that stay the same when references or values change:
        /// `known` entries in source.json are matched against the beginning of it.
        public let at: String
        public let expected: String
        public let found: String
        public init(at: String, expected: String, found: String) {
            (self.at, self.expected, self.found) = (at, expected, found)
        }
    }
    public var problems: [Problem] = []
    /// What else is worth knowing, for the report.
    public var trace: [String] = []
    public init() {}

    public mutating func fail(_ at: String, expected: String, found: String) {
        problems.append(Problem(at: at, expected: expected, found: found))
    }

    public var summary: String {
        problems.map { "\n  \($0.at)\n    expected: \($0.expected)\n    found:    \($0.found)" }.joined()
    }
}

/// One question asked of every source in the same words.
public struct Check: Sendable, CustomStringConvertible {
    public enum Pace: String, Sendable { case everyChange, thorough }
    public let name: String
    public let pace: Pace
    /// No exemption is accepted.
    public let isMandatory: Bool
    public let run: @Sendable (_ subject: Subject, _ scenario: Scenario, _ lab: Lab) throws -> Outcome

    public init(
        _ name: String, pace: Pace = .everyChange, isMandatory: Bool = true,
        run: @escaping @Sendable (Subject, Scenario, Lab) throws -> Outcome
    ) {
        self.name = name
        self.pace = pace
        self.isMandatory = isMandatory
        self.run = run
    }

    public var description: String { name }
}

public let allChecks: [Check] = [
    .golden, .firstIngest, .twice, .anyOrder, .cutAnywhere, .stopAndResume, .rewritten, .swapped, .oversizedLine,
    .untouched, .excludedNowhere, .includedFound, .forgottenEverywhere, .twinForgotten, .twinExcluded
]
