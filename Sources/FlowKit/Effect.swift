
import Foundation

/// What a reducer returns from `reduce(into:_:)`: the work that follows a state change.
///
/// An effect belongs to one reducer, and what it sends back is one of that reducer's
/// own actions or one of its events: `.send(.loaded(items))`, `await send(.refreshTapped)`.
///
/// Inside a reducer this type is spelled ``Reducer/Effect``. Elsewhere it is
/// `EffectOf<ItemsReducer>` or `ItemsReducer.Effect`.
public struct EffectOf<R: Reducer> {
    enum Operation {
        case none
        case send(R.Message)
        case merge([R.Message])
        case run(
            priority: TaskPriority?,
            cancellationId: (any Hashable & Sendable)?,
            cancelInFlight: Bool,
            operation: @Sendable (_ send: Send<R>) async throws -> Void
        )
        case cancel(any Hashable & Sendable)
        /// One of the reducer's ``Reducer/Requests`` without an answer. `operation` and
        /// `input` are kept so two effects can be compared and for the trace; `perform`
        /// runs the handler.
        case perform(
            operation: any PartialKeyPath<R.Requests> & Sendable,
            input: (any Hashable & Sendable)?,
            perform: @MainActor @Sendable (R.Requests) -> HandlerOutcome
        )
        case combine([EffectOf<R>])
        case ask(Asking<R>)
    }

    let operation: Operation

    init(operation: Operation) {
        self.operation = operation
    }
}

extension EffectOf {
    /// A no-operation effect.
    public static var none: Self {
        return Self(operation: .none)
    }
    
    /// Creates an asynchronous effect that can send multiple messages during its execution.
    ///
    /// An error `operation` throws goes to `catch`. Without one, the store reports it to its
    /// trace as ``Trace/Problem/effectFailed(_:)``, unless the effect was cancelled.
    public static func run(
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable (_ send: Send<R>) async throws -> Void,
        catch handler: (@Sendable (_ error: any Error, _ send: Send<R>) async -> Void)? = nil
    ) -> Self {
        guard let handler else {
            return Self(operation: .run(priority: priority, cancellationId: nil, cancelInFlight: false, operation: operation))
        }
        return Self(operation: .run(priority: priority, cancellationId: nil, cancelInFlight: false, operation: { send in
            do {
                try await operation(send)
            } catch {
                await handler(error, send)
            }
        }))
    }

    /// Creates an effect that immediately sends one of the reducer's own actions.
    public static func send(_ action: R.Action) -> Self {
        Self(operation: .send(.action(action)))
    }

    /// Creates an effect that immediately sends one of the reducer's events.
    public static func send(_ event: R.Event) -> Self {
        Self(operation: .send(.event(event)))
    }

    /// Creates an effect that immediately sends a message that is already wrapped,
    /// as `.action(...)` or `.event(...)`.
    ///
    /// Use it when an action and an event share a case name, so the bare name is ambiguous.
    public static func send(_ message: R.Message) -> Self {
        Self(operation: .send(message))
    }

    /// Creates an effect that sends several of the reducer's own actions sequentially.
    public static func merge(_ first: R.Action, _ rest: R.Action...) -> Self {
        merge(([first] + rest).map { .action($0) })
    }

    /// Creates an effect that sends several of the reducer's events sequentially.
    public static func merge(_ first: R.Event, _ rest: R.Event...) -> Self {
        merge(([first] + rest).map { .event($0) })
    }

    /// Creates an effect that sends several wrapped messages sequentially.
    ///
    /// Use it to mix actions and events: `.merge(.action(.reload), .event(.finished))`.
    /// With no messages it is `.none`.
    public static func merge(_ messages: R.Message...) -> Self {
        merge(messages)
    }

    private static func merge(_ messages: [R.Message]) -> Self {
        guard !messages.isEmpty else { return .none }
        return Self(operation: .merge(messages))
    }
}

extension EffectOf {
    /// Returns `true` if this effect represents no operation.
    public var isNone: Bool {
        if case .none = operation { return true }
        return false
    }
}

extension EffectOf: Equatable where R.Action: Equatable, R.Event: Equatable {
    /// Structural equality for effects whose actions and events are `Equatable`.
    ///
    /// `.run` effects compare by `TaskPriority`, `cancellationId`, and
    /// `cancelInFlight` — the closure itself is treated as opaque, since
    /// closures cannot be compared.
    ///
    /// `.perform` effects are equal when they name the same operation with equal
    /// input; `.combine` effects when their effects are equal in the same order.
    /// `.ask` effects compare like `.perform`, and by their cancellation id; what they
    /// make of the answer is a closure, so it isn't compared.
    public static func == (lhs: EffectOf, rhs: EffectOf) -> Bool {
        switch (lhs.operation, rhs.operation) {
        case (.none, .none):
            return true
        case (.send(let a), .send(let b)):
            return a == b
        case (.merge(let a), .merge(let b)):
            return a == b
        case let (.run(lhsP, lhsId, lhsCancel, _), .run(rhsP, rhsId, rhsCancel, _)):
            return lhsP == rhsP && same(lhsId, rhsId) && lhsCancel == rhsCancel
        case let (.cancel(lhsId), .cancel(rhsId)):
            return same(lhsId, rhsId)
        case let (.perform(lhsOperation, lhsInput, _), .perform(rhsOperation, rhsInput, _)):
            return lhsOperation == rhsOperation && same(lhsInput, rhsInput)
        case let (.combine(lhsEffects), .combine(rhsEffects)):
            return lhsEffects == rhsEffects
        case let (.ask(lhs), .ask(rhs)):
            return lhs.operation == rhs.operation
                && same(lhs.input, rhs.input)
                && same(lhs.cancellationId, rhs.cancellationId)
                && lhs.cancelInFlight == rhs.cancelInFlight
        default:
            return false
        }
    }
}

/// Whether two cancellation ids or two inputs are equal, as `AnyHashable` compares them.
func same(_ lhs: (any Hashable & Sendable)?, _ rhs: (any Hashable & Sendable)?) -> Bool {
    lhs.map { AnyHashable($0) } == rhs.map { AnyHashable($0) }
}

/// Sends the reducer's own actions and events back to the store from a `.run` effect.
///
/// `await send(.loaded(items))` hops onto MainActor for delivery and resumes on return,
/// without spawning a task. Once the surrounding task is cancelled, nothing is sent.
public struct Send<R: Reducer>: Sendable {
    let send: @Sendable (R.Message) async -> Void

    public init(send: @escaping @Sendable (R.Message) async -> Void) {
        self.send = send
    }

    /// Delivers one of the reducer's own actions on MainActor.
    public func callAsFunction(_ action: R.Action) async {
        guard !Task.isCancelled else { return }
        await self.send(.action(action))
    }

    /// Delivers one of the reducer's events on MainActor.
    public func callAsFunction(_ event: R.Event) async {
        guard !Task.isCancelled else { return }
        await self.send(.event(event))
    }

    /// Delivers a message that is already wrapped, as `.action(...)` or `.event(...)`.
    ///
    /// Use it when an action and an event share a case name, so the bare name is ambiguous.
    public func callAsFunction(_ message: R.Message) async {
        guard !Task.isCancelled else { return }
        await self.send(message)
    }
}
