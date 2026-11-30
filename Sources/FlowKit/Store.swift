import Foundation
public import Observation
import os

/// Holds a reducer's state and runs the reducer for every message it gets.
///
/// Code that holds the store sends the reducer's `Action` through `send(_:)`. The reducer's
/// own effects may also send its `Event`, which the store delivers itself and offers
/// no public way to send.
///
/// All mutation is MainActor-isolated: state, the reducer, and the effect registry live on
/// MainActor. Only the user's `async` effect body runs off-actor; what it sends hops
/// back via `Send` for delivery.
@MainActor
@Observable
final public class Store<R: Reducer> {

    public typealias State = R.State

    public typealias Action = R.Action

    /// The current state of the store.
    ///
    /// Read-only outside the store: the only way to change it is `send(_:)`,
    /// which runs the reducer, fires the save hook, and logs the action.
    public private(set) var state: State

    let reducer: R

    let logger = Logger.shared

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

    /// Run once when the store is released, so the replies bound to it end as
    /// `.unanswered`.
    @ObservationIgnored
    private var goneHandlers: [UUID: @MainActor () -> Void] = [:]

    /// Initializes the store with an initial state, a reducer, and a handler for each
    /// operation in the reducer's ``Reducer/Requests``.
    public init(initial: State, reducer: R, requests: R.Requests) {
        self.state = initial
        self.reducer = reducer
        self.requests = requests
        logger.info("\(name): store initialized")
    }

    /// Sends an action to the store, triggering a state update.
    public func send(_ action: Action) {
        deliver(.action(action))
    }

    /// Once nothing holds the store any more: cancels its in-flight effects and the
    /// requests it waits answers for, and ends the replies bound to it as `.unanswered`.
    isolated deinit {
        for entry in tasks.values { entry.task.cancel() }
        for ask in openAsks.values { ask.reply?.cancel() }
        for handler in goneHandlers.values { handler() }
    }

    /// Runs `handler` once when the store is released, for ``Reply/bind(to:start:end:)``.
    /// The token it returns is for ``stopWhenGone(_:)``.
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
    func deliver(_ message: R.Message) {
        logger.action("\(name).\(payload(of: message))")
        dispatch(state, message)
    }

    private func dispatch(_ state: State, _ message: R.Message) {
        let result = resolve(state, message)
        self.state = result.state
        willSave?(result.state)
        handle(result.effect)
    }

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

    private func handle(_ effect: EffectOf<R>) {
        switch effect.operation {
        case .none:
            return
        case let .send(message):
            deliver(message)
        case let .merge(messages):
            for message in messages { deliver(message) }
        case let .run(priority, cancellationId, cancelInFlight, operation):
            runEffect(
                id: cancellationId,
                cancelInFlight: cancelInFlight,
                priority: priority,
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
        operation: @escaping @Sendable (Send<R>) async -> Void
    ) {
        if let id, cancelInFlight { cancel(id: id) }

        let key = UUID()

        // The store is looked up only once on MainActor: a strong reference held while
        // waiting for MainActor would keep a released store alive and deliver into it.
        let send = Send<R> { [weak self] message in
            await MainActor.run {
                // `Send` checks for cancellation before the hop. Check again after it:
                // `.cancel(id:)` or `cancelInFlight` may have cancelled this effect
                // while its send was waiting for MainActor.
                guard let self, !Task.isCancelled else { return }
                self.deliver(message)
            }
        }

        let task = Task.detached(priority: priority) { [weak self] in
            await operation(send)
            await MainActor.run { self?.finish(key: key) }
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
    public convenience init(initial: State, reducer: R) {
        self.init(initial: initial, reducer: reducer, requests: Standalone())
    }
}
