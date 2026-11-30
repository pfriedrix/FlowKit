import Foundation

/// A state that saves and loads itself.
///
/// Deprecated: with `Storable` the state type decides where it is persisted, so
/// every store with that state shares one place. Give the store a
/// ``Persistence`` instead and the state type no longer needs to know.
@available(*, deprecated, message: "Pass a Persistence to Store(reducer:default:persistence:) instead of making the state save and load itself.")
public protocol Storable {

    /// Saves the current state to persistent storage.
    func save()

    /// Loads the state from persistent storage, or `nil` if none is found or it can't be read back.
    static func load() -> Self?
}
