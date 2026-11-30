
import Foundation

extension Store {

    /// Creates a store that restores its state from `persistence` and saves it there after every action.
    ///
    /// This initializer first asks `persistence` for a saved state. If one is found, the store starts
    /// from it; otherwise it starts from the provided `default` state and immediately saves that
    /// to `persistence` for future sessions. After every action the new state is saved on a per-store
    /// serial background queue, so saving stays off the main actor and keeps the order of actions.
    ///
    /// A load or save that throws is reported to `trace` as ``Trace/Problem/loadFailed(_:)`` or
    /// ``Trace/Problem/saveFailed(_:)``; a store whose load failed starts from `default`.
    public convenience init(
        reducer: R,
        default state: State,
        persistence: some Persistence<State>,
        requests: R.Requests,
        trace: Trace<R> = .os
    ) {
        let loaded = Result { try persistence.load() }
        let restored = try? loaded.get()
        self.init(initial: restored ?? state, reducer: reducer, requests: requests, trace: trace)
        if case let .failure(error) = loaded {
            record(.problem(.loadFailed(error)))
        }

        let queue = DispatchQueue(label: "flowkit.\(id).save", qos: .background)
        let storeID = id
        willSave = { snapshot in
            queue.async {
                do {
                    try persistence.save(snapshot)
                } catch {
                    Task { @MainActor in trace.record(.problem(.saveFailed(error)), storeID) }
                }
            }
        }

        if restored == nil {
            do {
                try persistence.save(self.state)
            } catch {
                record(.problem(.saveFailed(error)))
            }
        }
    }
}

extension Store where R.Requests == Standalone {
    /// Creates a store that restores its state from `persistence` and saves it there
    /// after every action, for a reducer that needs nothing from other stores.
    public convenience init(
        reducer: R,
        default state: State,
        persistence: some Persistence<State>,
        trace: Trace<R> = .os
    ) {
        self.init(reducer: reducer, default: state, persistence: persistence, requests: Standalone(), trace: trace)
    }
}

@available(*, deprecated, message: "Use Store(reducer:default:persistence:) instead.")
extension Store where State: Storable, R.Requests == Standalone {

    /// Convenience initializer for `Store` that restores the state through `Storable`.
    ///
    /// Restores from `State.load()` if available, otherwise starts from `default` and saves it.
    /// Every action is followed by `state.save()` on a per-store serial background queue.
    public convenience init(reducer: R, default state: State) {
        self.init(reducer: reducer, default: state, persistence: LegacyPersistence<State>())
    }
}

/// Adapts a `Storable` state, which saves and loads itself, to ``Persistence``.
@available(*, deprecated)
struct LegacyPersistence<State: Storable>: Persistence {
    func load() -> State? { State.load() }
    func save(_ state: State) { state.save() }
}
