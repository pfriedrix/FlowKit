/// Counts how deep requests are nested on the main actor, to point at a cycle.
///
/// A handler may send to another store, whose reducer performs a request that comes
/// back to the first store, and so on. Nesting deeper than ``limit`` is reported once,
/// by the store that went over it, before the stack runs out.
///
/// It holds no stores, only a number.
@MainActor
enum RequestNesting {
    /// How deep requests may nest before it is reported.
    static let limit = 64

    private static var depth = 0

    /// Counts one more level. Returns `true` when nesting has just gone deeper than
    /// ``limit``, for the store to report.
    static func enter() -> Bool {
        depth += 1
        return depth == limit + 1
    }

    static func leave() {
        depth -= 1
    }
}
