/// Counts how deep requests are nested on the main actor, to point at a cycle.
///
/// A handler may send to another store, whose reducer performs a request that comes
/// back to the first store, and so on. In debug builds, nesting deeper than ``limit``
/// is logged once as a fault naming the store, before the stack runs out.
///
/// It holds no stores, only a number.
@MainActor
enum RequestNesting {
    /// How deep requests may nest before it is reported.
    static let limit = 64

    private static var depth = 0

    /// Called before a handler runs.
    static func enter(_ storeName: String) {
        depth += 1
        #if DEBUG
        if depth == limit + 1 {
            Logger.shared.fault("\(storeName): requests are nested more than \(limit) deep, likely a cycle between stores")
        }
        #endif
    }

    /// Called after a handler returns.
    static func leave() {
        depth -= 1
    }
}
