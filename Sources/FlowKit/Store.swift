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
    /// which runs the reducer, fires the save hook, and reports the action to the trace.
    public private(set) var state: State

    let reducer: R

    /// Who reads what the store did, given where it was created.
    let trace: Trace<R>

    /// Which store this is, in the entries of its trace.
    let id: StoreID

    /// Internal hook wired by the `Persistence` integration in `Storage.swift`.
    /// Invoked synchronously on MainActor after every successful reduce.
    /// The persistence wiring dispatches the body onto a serial background
    /// queue so encoding and writes stay off MainActor while
    /// preserving per-action ordering. Not intended as a general-purpose hook.
    var willSave: (@Sendable (State) -> Void)? = nil

    let requests: R.Requests

    /// A `.run` whose task hasn't returned, or an `.ask` waiting for its answer. `id` is
    /// the one given to `.cancellable(id:)`, which `.cancel(id:)` and `cancelInFlight`
    /// look up.
    struct InFlight {
        let id: (any Hashable & Sendable)?
        let cancel: @MainActor () -> Void
    }

    /// What this store has in flight. Keyed by a fresh `UUID`, so an entry can remove
    /// itself when its task returns or its answer comes.
    @ObservationIgnored
    private(set) var inFlight: [UUID: InFlight] = [:]

    /// Run once when the store is released, so the replies bound to it end as
    /// `.unanswered`.
    @ObservationIgnored
    private var goneHandlers: [UUID: @MainActor () -> Void] = [:]

    /// Initializes the store with an initial state, a reducer, a handler for each
    /// operation in the reducer's ``Reducer/Requests``, and who reads what the store does.
    public init(initial: State, reducer: R, requests: R.Requests, trace: Trace<R> = .os) {
        self.state = initial
        self.reducer = reducer
        self.requests = requests
        self.trace = trace
        self.id = StoreNumbers.next(for: R.self)
        record(.created(initial))
    }

    /// Sends an action to the store, triggering a state update.
    public func send(_ action: Action) {
        deliver(.action(action))
    }

    /// Once nothing holds the store any more: cancels its in-flight effects and the
    /// requests it waits answers for, and ends the replies bound to it as `.unanswered`.
    isolated deinit {
        record(.released)
        for work in inFlight.values { work.cancel() }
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
        dispatch(state, message)
    }

    private func dispatch(_ state: State, _ message: R.Message) {
        let result = resolve(state, message)
        self.state = result.state
        record(.received(message, state: result.state))
        willSave?(result.state)
        handle(result.effect)
    }

    func resolve(_ state: State, _ message: R.Message) -> Resolution<R> {
        var currentState = state
        let effect = reducer.reduce(into: &currentState, message)
        return Resolution(state: currentState, effect: effect)
    }

    /// Hands `entry` to the store's trace.
    func record(_ entry: Trace<R>.Entry) {
        trace.record(entry, id)
    }

    /// Counts one more level of nested requests, and reports a likely cycle.
    private func enterRequest() {
        if RequestNesting.enter() {
            record(.problem(.requestsTooDeep(limit: RequestNesting.limit)))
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
            cancel(id: id, reports: true)
        case let .perform(operation, input, perform):
            record(.performed(operation, input: input))
            enterRequest()
            defer { RequestNesting.leave() }
            if perform(requests) == .storeGone {
                record(.problem(.handlerStoreGone(operation)))
            }
        case let .combine(effects):
            for effect in effects { handle(effect) }
        case let .ask(asking):
            ask(asking)
        }
    }

    /// Starts the handler of a request with an answer, and waits for the answer.
    ///
    /// The request is registered before the handler starts, so an answer given at once
    /// removes its entry and is delivered at once, nested like other synchronous messages.
    private func ask(_ asking: Asking<R>) {
        if let id = asking.cancellationId, asking.cancelInFlight { cancel(id: id, reports: false) }
        record(.asked(asking.operation, input: asking.input))

        let key = UUID()
        let operation = asking.operation
        // A problem with the reply is reported even once the store is gone, as a failed
        // `.run` is: the trace and the id are held, not the store.
        let (trace, storeID) = (self.trace, self.id)
        let (cancel, start) = asking.open(
            requests,
            { [weak self] event, answer in
                self?.receive(event, answer: answer, operation: operation, key: key)
            },
            { problem in trace.record(.problem(problem), storeID) }
        )
        inFlight[key] = InFlight(id: asking.cancellationId, cancel: cancel)

        enterRequest()
        defer { RequestNesting.leave() }
        start()
    }

    /// Delivers the event for an answer. A cancelled request gives none: its reply drops
    /// the answer.
    private func receive(
        _ event: R.Event,
        answer: Answer<any Sendable>,
        operation: any PartialKeyPath<R.Requests> & Sendable,
        key: UUID
    ) {
        inFlight.removeValue(forKey: key)
        record(.answered(operation, answer))
        deliver(.event(event))
    }

    /// The single entry point for every `.run` effect, cancellable or not.
    ///
    /// Registration and cancel-in-flight are synchronous on MainActor, so a `.cancel(id:)`
    /// dispatched in the same `send` chain always observes a freshly-registered entry.
    /// The user's async `operation` runs detached; completion hops back to MainActor
    /// to remove the entry from `inFlight`.
    private func runEffect(
        id: (any Hashable & Sendable)?,
        cancelInFlight: Bool,
        priority: TaskPriority?,
        operation: @escaping @Sendable (Send<R>) async throws -> Void
    ) {
        if let id, cancelInFlight { cancel(id: id, reports: false) }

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

        // An error is reported through the trace, not the store, so the task doesn't keep
        // the store alive. A cancelled effect's error isn't a failure: it was stopped.
        let (trace, storeID) = (self.trace, self.id)
        let task = Task.detached(priority: priority) { [weak self] in
            do {
                try await operation(send)
            } catch where !Task.isCancelled && !(error is CancellationError) {
                await MainActor.run { trace.record(.problem(.effectFailed(error)), storeID) }
            } catch {}
            await MainActor.run { self?.finish(key: key) }
        }

        inFlight[key] = InFlight(id: id, cancel: { task.cancel() })
    }

    /// Called from the detached task when `operation` returns. No-op if the
    /// entry was already pulled by `.cancel(id:)` / `cancelInFlight`.
    private func finish(key: UUID) {
        inFlight.removeValue(forKey: key)
    }

    /// Cancels the effect or request registered under `id`, if any.
    /// O(n) in the size of `inFlight`; fine for UDF workloads.
    ///
    /// With `reports`, for ``EffectOf/cancel(id:)``, the trace gets whether anything was
    /// found, so a typo'd id doesn't go unnoticed. `cancelInFlight` doesn't report: finding
    /// nothing in flight is its usual case.
    private func cancel(id: any Hashable & Sendable, reports: Bool) {
        guard let entry = inFlight.first(where: { same($0.value.id, id) }) else {
            if reports { record(.cancelled(id: id, found: false)) }
            return
        }
        if reports { record(.cancelled(id: id, found: true)) }
        inFlight.removeValue(forKey: entry.key)
        entry.value.cancel()
    }
}

extension Store where R.Requests == Standalone {
    /// Initializes the store of a reducer that needs nothing from other stores.
    ///
    /// A reducer that declares ``Reducer/Requests`` has no such initializer: its store
    /// is created with `init(initial:reducer:requests:)`, with a handler for each operation.
    public convenience init(initial: State, reducer: R, trace: Trace<R> = .os) {
        self.init(initial: initial, reducer: reducer, requests: Standalone(), trace: trace)
    }
}
