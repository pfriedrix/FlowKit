import Foundation
public import Observation
import os
import SwiftUI

/// A class responsible for managing the application's state and dispatching actions.
///
/// The `Store` class holds the application's state and provides a mechanism to dispatch
/// actions, which are handled by the associated reducer. The reducer updates the state
/// based on the action, and the store publishes the new state to any observing views or objects.
///
/// Code that holds the store sends the reducer's `Action` through `send(_:)`. What the
/// reducer's own effects send is its `Event`, which the store delivers itself and offers
/// no public way to send. A reducer that doesn't declare `Event` uses `Action` for both.
///
/// This class also handles asynchronous state updates and supports side effects through the
/// reducer's `Effect` mechanism.
///
/// All mutation is MainActor-isolated: state, the reducer, and the effect registry live on
/// MainActor. Only the user's `async` effect body runs off-actor; follow-up actions hop
/// back via `Send` for dispatch.
///
/// - Parameters:
///   - R: The type of the reducer, which conforms to the `Reducer` protocol and defines
///        the state's structure and how actions are handled.
@MainActor
@Observable
final public class Store<R: Reducer> {

    /// The type representing the current state of the store.
    public typealias State = R.State

    /// The type representing the actions handled by the store.
    public typealias Action = R.Action

    /// The current state of the store.
    ///
    /// Read-only outside the store: the only way to change it is `send(_:)`,
    /// which runs the reducer, fires the save hook, and logs the action.
    public private(set) var state: State

    /// The reducer responsible for handling actions and updating the state.
    let reducer: R

    /// Logger instance for tracking state changes and actions.
    let logger = Logger.shared

    /// The name of the store, derived from the reducer type name.
    nonisolated var name: String {
        let full = String(describing: R.self)
        return full.components(separatedBy: ".").last ?? full
    }

    /// Internal hook wired by the `Persistence` integration in `Storage.swift`.
    /// Invoked synchronously on MainActor after every successful reduce.
    /// The persistence wiring dispatches the body onto a serial background
    /// queue so encoding and writes stay off MainActor while
    /// preserving per-action ordering. Not intended as a general-purpose hook.
    var willSave: (@Sendable (State) -> Void)? = nil

    /// Every in-flight `.run` effect — cancellable or not. Keyed by a fresh
    /// `UUID` so the detached task can capture a `Sendable` key for its
    /// self-removal hop. `id` is the user-supplied cancellation id, if any;
    /// `.cancel(id:)` and `cancelInFlight` scan values by `id`.
    struct RunningEffect {
        let id: AnyHashable?
        let task: Task<Void, Never>
    }

    private(set) var tasks: [UUID: RunningEffect] = [:]

    /// Initializes the store with an initial state and a reducer.
    ///
    /// MainActor-isolated: every `StoreKey.defaultValue` that constructs a store
    /// must be declared `@MainActor` (the `@Inject` macro emits this by default).
    ///
    /// - Parameters:
    ///   - initial: The initial state of the store.
    ///   - reducer: The reducer that will handle actions and state updates.
    public required init(initial: State, reducer: R) {
        self.state = initial
        self.reducer = reducer
        logger.info("\(name): store initialized")
    }

    /// Sends an action to the store, triggering a state update.
    ///
    /// This method processes the action through the reducer, applies any state updates,
    /// and triggers associated effects, which may include further events or asynchronous operations.
    ///
    /// - Parameter action: The action to send to the reducer for processing.
    public func send(_ action: Action) {
        logger.action("\(name).\(action)")
        dispatch(state, .action(action))
    }

    /// Delivers an event sent by one of this store's own effects.
    ///
    /// Internal on purpose: an event reports what an effect did, so only the store
    /// may deliver it. Code outside the store sends actions through `send(_:)`.
    ///
    /// - Parameter event: The event to hand to the reducer for processing.
    func receive(_ event: R.Event) {
        logger.action("\(name).\(event)")
        dispatch(state, .event(event))
    }

    /// Handles the dispatching of a message and the state update that follows.
    ///
    /// Invokes the reducer, commits the new state, fires the save hook, and handles the effect.
    private func dispatch(_ state: State, _ message: R.Message) {
        let result = resolve(state, message)
        self.state = result.state
        willSave?(result.state)
        handle(result.effect)
    }

    /// Resolves the message by applying it to the current state, and returns an effect.
    func resolve(_ state: State, _ message: R.Message) -> Resolution<State, R.Event> {
        var currentState = state
        let effect = reducer.reduce(into: &currentState, message)
        logger.info("\(name): resolve `\(message.payload)`: \(currentState)")
        return Resolution(state: currentState, effect: effect)
    }

    /// Handles the provided effect. `.send`/`.merge` deliver synchronously; `.run`
    /// spawns a detached Task via `runEffect`; `.cancel` looks up and cancels an
    /// entry in the registry.
    private func handle(_ effect: Effect<R.Event>) {
        switch effect.operation {
        case .none:
            return
        case let .send(event):
            if let animation = effect.animation {
                withAnimation(animation) { receive(event) }
            } else {
                receive(event)
            }
        case let .merge(events):
            if let animation = effect.animation {
                withAnimation(animation) {
                    for event in events { receive(event) }
                }
            } else {
                for event in events { receive(event) }
            }
        case let .run(priority, cancellationId, cancelInFlight, operation):
            runEffect(
                id: cancellationId,
                cancelInFlight: cancelInFlight,
                priority: priority,
                animation: effect.animation,
                operation: operation
            )
        case let .cancel(id):
            cancel(id: id)
        }
    }

    /// The single entry point for every `.run` effect, cancellable or not.
    ///
    /// Registration and cancel-in-flight are synchronous on MainActor, so a `.cancel(id:)`
    /// dispatched in the same `send` chain always observes a freshly-registered entry.
    /// The user's async `operation` runs detached; completion hops back to MainActor
    /// to remove the entry from `tasks`.
    private func runEffect(
        id: AnyHashable?,
        cancelInFlight: Bool,
        priority: TaskPriority?,
        animation: Animation?,
        operation: @escaping @Sendable (Send<R.Event>) async -> Void
    ) {
        if let id, cancelInFlight { cancel(id: id) }

        let key = UUID()

        let send = Send<R.Event> { [weak self] event in
            guard let self else { return }
            await MainActor.run {
                // `Send` checks for cancellation before the hop. Check again after it:
                // `.cancel(id:)` or `cancelInFlight` may have cancelled this effect
                // while its send was waiting for MainActor.
                guard !Task.isCancelled else { return }
                if let animation {
                    withAnimation(animation) { self.receive(event) }
                } else {
                    self.receive(event)
                }
            }
        }

        let task = Task.detached(priority: priority) { [weak self] in
            await operation(send)
            await self?.finish(key: key)
        }

        tasks[key] = RunningEffect(id: id, task: task)
    }

    /// Called from the detached task when `operation` returns. No-op if the
    /// entry was already pulled by `.cancel(id:)` / `cancelInFlight`.
    private func finish(key: UUID) {
        tasks.removeValue(forKey: key)
    }

    /// Cancels the cancellable effect registered under `id`, if any.
    /// O(n) in the size of `tasks`; fine for UDF workloads.
    /// Logs on miss so typo'd ids and stale cancels don't silently no-op.
    private func cancel(id: AnyHashable) {
        for (key, entry) in tasks where entry.id == id {
            tasks.removeValue(forKey: key)
            entry.task.cancel()
            return
        }
        logger.info("\(self.name): cancel miss for id \(String(describing: id))")
    }
}

extension ReducerMessage {
    /// The action or event this message carries, for logging. A reducer with a single
    /// list of actions logs the same text whichever way the action arrived.
    fileprivate var payload: Any {
        switch self {
        case let .action(action): action
        case let .event(event): event
        }
    }
}
