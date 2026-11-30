/// A place where a store's state is persisted.
///
/// Whoever creates a store hands it a persistence through
/// ``Store/init(reducer:default:persistence:)``, so the `State` type itself doesn't need to know where it
/// is kept. Two stores with the same `State` persist independently as long as
/// they are given different ones.
///
/// The store calls it like this:
///
/// - ``load()`` once, synchronously, while the store is being initialized.
/// - ``save(_:)`` after every action, on the store's own serial background
///   queue, in the order the actions were reduced. When ``load()`` returned
///   `nil`, the default state is saved once during initialization as well.
///
/// Conforming types must be `Sendable` because ``save(_:)`` runs off the main
/// actor.
///
/// An error either one throws goes to the store's trace, as
/// ``Trace/Problem/loadFailed(_:)`` or ``Trace/Problem/saveFailed(_:)``. A store whose
/// load failed starts from its default. A type that can't fail may leave out `throws`.
///
/// ```swift
/// struct FilePersistence<State: Codable>: Persistence {
///     let url: URL
///
///     func load() throws -> State? {
///         guard FileManager.default.fileExists(atPath: url.path) else { return nil }
///         return try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
///     }
///
///     func save(_ state: State) throws {
///         try JSONEncoder().encode(state).write(to: url, options: .atomic)
///     }
/// }
/// ```
public protocol Persistence<State>: Sendable {

    associatedtype State

    /// Loads the previously saved state, or `nil` if nothing was saved. Throws if the
    /// saved data can't be read back.
    func load() throws -> State?

    /// Saves `state`, replacing whatever was saved before.
    func save(_ state: State) throws
}
