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
/// Code that holds the store sends the reducer's `Action` through `send(_:)`. The reducer's
/// own effects may also send its `Event`, which the store delivers itself and offers
/// no public way to send.
///
/// This class also handles asynchronous state updates and supports side effects through the
/// reducer's `Effect` mechanism.
///
/// All mutation is MainActor-isolated: state, the reducer, and the effect registry live on
/// MainActor. Only the user's `async` effect body runs off-actor; what it sends hops
/// back via `Send` for delivery.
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

    /// Whether the store has been closed.
    ///
    /// A closed store ignores every action sent to it and everything its own effects
    /// send back, so its state no longer changes.
    public private(set) var isClosed = false

    /// The handlers for what the reducer may ask of other stores, given by the code that
    /// created the store.
    let requests: R.Requests

    /// A request of this store waiting for its answer. The reply is held weakly: one that
    /// nobody else holds ends as `.unanswered`.
    struct OpenAsk {
        let id: AnyHashable?
        weak var reply: (any OpenRequest)?
    }

    /// The requests this store is waiting answers for. Keyed by a fresh `UUID`, so an
    /// answer finds its entry; `.cancel(id:)` and `cancelInFlight` scan values by `id`.
    @ObservationIgnored
    private(set) var openAsks: [UUID: OpenAsk] = [:]

    /// Run once when the store is closed or released, so the replies bound to it end as
    /// `.unanswered`.
    @ObservationIgnored
    private var goneHandlers: [UUID: @MainActor () -> Void] = [:]

    /// Initializes the store with an initial state, a reducer, and a handler for each
    /// operation in the reducer's ``Reducer/Requests``.
    ///
    /// MainActor-isolated: every `StoreKey.defaultValue` that constructs a store
    /// must be declared `@MainActor` (the `@Inject` macro emits this by default).
    ///
    /// - Parameters:
    ///   - initial: The initial state of the store.
    ///   - reducer: The reducer that will handle actions and state updates.
    ///   - requests: What runs when the reducer performs one of its requests.
    public init(initial: State, reducer: R, requests: R.Requests) {
        self.state = initial
        self.reducer = reducer
        self.requests = requests
        logger.info("\(name): store initialized")
    }

    /// Sends an action to the store, triggering a state update.
    ///
    /// This method processes the action through the reducer, applies any state updates,
    /// and triggers associated effects, which may include further messages or asynchronous operations.
    ///
    /// A closed store ignores the action.
    ///
    /// - Parameter action: The action to send to the reducer for processing.
    public func send(_ action: Action) {
        deliver(.action(action))
    }

    /// Stops the store: cancels every effect it has in flight and makes it ignore
    /// everything sent to it from now on.
    ///
    /// Call it when what the store stands for is gone, such as a screen that was
    /// closed, while something may still hold the store. A store that nothing holds
    /// any more cancels its effects on its own.
    ///
    /// Closing is final, and closing a closed store does nothing.
    ///
    /// - Note: Cancellation is cooperative. An effect that doesn't observe it runs to
    ///   its end, but whatever it sends afterwards is ignored.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        cancelAll()
        reportGone()
        logger.info("\(name): store closed")
    }

    /// Cancels the store's in-flight effects once nothing holds the store any more.
    isolated deinit {
        cancelAll()
        reportGone()
    }

    /// Cancels every in-flight effect and stops waiting for every open request.
    private func cancelAll() {
        for entry in tasks.values { entry.task.cancel() }
        tasks.removeAll()
        let asks = openAsks.values
        openAsks.removeAll()
        for ask in asks { ask.reply?.cancel() }
    }

    /// Tells the replies bound to this store that it is gone.
    private func reportGone() {
        let handlers = goneHandlers.values
        goneHandlers.removeAll()
        for handler in handlers { handler() }
    }

    /// Runs `handler` once when the store is closed or released, for ``Reply/bind(to:start:end:)``.
    ///
    /// - Returns: A token for ``stopWhenGone(_:)``.
    func whenGone(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        goneHandlers[token] = handler
        return token
    }

    /// Forgets a handler given to ``whenGone(_:)``.
    func stopWhenGone(_ token: UUID) {
        goneHandlers.removeValue(forKey: token)
    }

    /// Hands a message to the reducer: an action from `send(_:)`, or whatever one of
    /// this store's own effects sent.
    ///
    /// Internal on purpose: a message can carry an event, and an event reports what an
    /// effect did, so only the store may deliver it. Code outside the store sends
    /// actions through `send(_:)`.
    ///
    /// - Parameter message: The message to hand to the reducer for processing.
    func deliver(_ message: R.Message) {
        guard !isClosed else {
            logger.info("\(name): ignored `\(payload(of: message))`, the store is closed")
            return
        }
        logger.action("\(name).\(payload(of: message))")
        dispatch(state, message)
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
    func resolve(_ state: State, _ message: R.Message) -> Resolution<R> {
        var currentState = state
        let effect = reducer.reduce(into: &currentState, message)
        logger.info("\(name): resolve `\(payload(of: message))`: \(currentState)")
        return Resolution(state: currentState, effect: effect)
    }

    /// The action or event a message carries, for logging.
    private func payload(of message: R.Message) -> Any {
        switch message {
        case let .action(action): action
        case let .event(event): event
        }
    }

    /// Handles the provided effect. `.send`/`.merge` deliver synchronously; `.run`
    /// spawns a detached Task via `runEffect`; `.cancel` looks up and cancels an
    /// entry in the registry.
    private func handle(_ effect: EffectOf<R>) {
        switch effect.operation {
        case .none:
            return
        case let .send(message):
            if let animation = effect.animation {
                withAnimation(animation) { deliver(message) }
            } else {
                deliver(message)
            }
        case let .merge(messages):
            if let animation = effect.animation {
                withAnimation(animation) {
                    for message in messages { deliver(message) }
                }
            } else {
                for message in messages { deliver(message) }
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
        case let .perform(operation, input, perform):
            logRequest(operation, input)
            RequestNesting.enter(name)
            defer { RequestNesting.leave() }
            perform(requests)
        case let .combine(effects):
            for effect in effects { handle(effect) }
        case let .ask(asking):
            ask(asking)
        }
    }

    /// Starts the handler of a request with an answer, and waits for the answer.
    ///
    /// The request is registered before the handler starts, so an answer given at once
    /// finds it and is delivered at once, nested like other synchronous messages.
    private func ask(_ asking: Asking<R>) {
        if let id = asking.cancellationId, asking.cancelInFlight { cancel(id: id) }
        logRequest(asking.operation, asking.input)

        let key = UUID()
        let operationName = Self.name(of: asking.operation)
        let (reply, start) = asking.open(requests) { [weak self] event, answer in
            self?.receive(event, answer: answer, operationName: operationName, key: key)
        }
        openAsks[key] = OpenAsk(id: asking.cancellationId, reply: reply)

        RequestNesting.enter(name)
        defer { RequestNesting.leave() }
        start()
    }

    /// Delivers the event for an answer, unless the request was cancelled meanwhile.
    private func receive(_ event: R.Event, answer: String, operationName: String, key: UUID) {
        guard openAsks.removeValue(forKey: key) != nil else { return }
        logger.info("\(name) ← \(operationName): \(answer)")
        deliver(.event(event))
    }

    /// Logs a request as `MemberDetail → close` or `MemberDetail → memberRemoved(42)`.
    private func logRequest(_ operation: AnyKeyPath, _ input: AnyHashable?) {
        let operationName = Self.name(of: operation)
        if let input {
            logger.info("\(name) → \(operationName)(\(String(describing: input.base)))")
        } else {
            logger.info("\(name) → \(operationName)")
        }
    }

    /// The name of an operation without its root type: `\Requests.navigation.pop`
    /// becomes `navigation.pop`.
    nonisolated static func name(of operation: AnyKeyPath) -> String {
        let full = String(describing: operation)
        guard let dot = full.firstIndex(of: ".") else { return full }
        return String(full[full.index(after: dot)...])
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
        operation: @escaping @Sendable (Send<R>) async -> Void
    ) {
        if let id, cancelInFlight { cancel(id: id) }

        let key = UUID()

        let send = Send<R> { [weak self] message in
            guard let self else { return }
            await MainActor.run {
                // `Send` checks for cancellation before the hop. Check again after it:
                // `.cancel(id:)` or `cancelInFlight` may have cancelled this effect
                // while its send was waiting for MainActor.
                guard !Task.isCancelled else { return }
                if let animation {
                    withAnimation(animation) { self.deliver(message) }
                } else {
                    self.deliver(message)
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

    /// Cancels the cancellable effect or open request registered under `id`, if any.
    /// O(n) in the size of `tasks` and `openAsks`; fine for UDF workloads.
    /// Logs on miss so typo'd ids and stale cancels don't silently no-op.
    private func cancel(id: AnyHashable) {
        for (key, entry) in tasks where entry.id == id {
            tasks.removeValue(forKey: key)
            entry.task.cancel()
            return
        }
        for (key, ask) in openAsks where ask.id == id {
            openAsks.removeValue(forKey: key)
            ask.reply?.cancel()
            return
        }
        logger.info("\(self.name): cancel miss for id \(String(describing: id))")
    }
}

extension Store where R.Requests == Standalone {
    /// Initializes the store of a reducer that needs nothing from other stores.
    ///
    /// A reducer that declares ``Reducer/Requests`` has no such initializer: its store
    /// is created with `init(initial:reducer:requests:)`, with a handler for each operation.
    ///
    /// - Parameters:
    ///   - initial: The initial state of the store.
    ///   - reducer: The reducer that will handle actions and state updates.
    public convenience init(initial: State, reducer: R) {
        self.init(initial: initial, reducer: reducer, requests: Standalone())
    }
}
