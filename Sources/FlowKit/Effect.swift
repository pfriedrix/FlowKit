
import Foundation
import SwiftUI

/// A type that represents an effect which can trigger a side effect in a state management system.
///
/// An effect encapsulates a state-dependent operation, allowing optional messages
/// to be sent back as part of a state change, commonly used with reducers to
/// handle asynchronous tasks or side effects.
///
/// An effect belongs to one reducer, and what it sends back is one of that reducer's
/// own actions or one of its events: `.send(.loaded(items))`, `await send(.refreshTapped)`.
///
/// Inside a reducer this type is spelled ``Reducer/Effect``, and that is what
/// `reduce(into:_:)` returns. Elsewhere it is `EffectOf<ItemsReducer>` or
/// `ItemsReducer.Effect`.
///
/// - Parameters:
///   - R: The reducer the effect belongs to.
public struct EffectOf<R: Reducer> {
    /// An enumeration describing the types of operations an effect can perform.
    ///
    /// - `none`: Represents the absence of an effect.
    /// - `send`: Directly sends a message.
    /// - `merge`: Sends multiple messages sequentially.
    /// - `run`: Executes an asynchronous task. When `cancellationId` is non-nil the
    ///   task is registered in the store's MainActor-isolated task registry and can
    ///   later be cancelled via `.cancel(id:)`.
    /// - `cancel`: Cancels any in-flight cancellable task associated with the given id.
    enum Operation {
        case none
        case send(R.Message)
        case merge([R.Message])
        case run(
            priority: TaskPriority?,
            cancellationId: AnyHashable?,
            cancelInFlight: Bool,
            operation: @Sendable (_ send: Send<R>) async -> Void
        )
        case cancel(AnyHashable)
        /// One of the reducer's ``Reducer/Requests`` without an answer. `operation` and
        /// `input` are kept so two effects can be compared; `perform` runs the handler.
        case perform(
            operation: AnyKeyPath,
            input: AnyHashable?,
            perform: @MainActor @Sendable (R.Requests) -> Void
        )
        /// Several effects of one step, handled left to right.
        case combine([EffectOf<R>])
        /// One of the reducer's ``Reducer/Requests`` with an answer, which comes back as
        /// one of its events.
        case ask(Asking<R>)
    }

    /// The operation that this effect represents.
    let operation: Operation

    /// Animation applied to the state mutations this effect triggers, if any.
    let animation: Animation?

    init(operation: Operation, animation: Animation? = nil) {
        self.operation = operation
        self.animation = animation
    }
}

extension EffectOf {
    /// A no-operation effect.
    ///
    /// Use this static property when no effect is needed, making it easier to return
    /// an effect without additional behavior.
    public static var none: Self {
        return Self(operation: .none)
    }
    
    /// Creates an asynchronous effect that can send multiple messages during its execution.
    ///
    /// - Parameters:
    ///   - priority: The priority for the asynchronous task. Default is `nil`.
    ///   - operation: A closure representing the asynchronous task.
    ///   - handler: A closure to handle errors thrown by the operation, if any.
    /// - Returns: An effect that runs the specified operation.
    public static func run(
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable (_ send: Send<R>) async throws -> Void,
        catch handler: (@Sendable (_ error: any Error, _ send: Send<R>) async -> Void)? = nil
    ) -> Self {
        Self(operation: .run(priority: priority, cancellationId: nil, cancelInFlight: false, operation: { send in
            do {
                try await operation(send)
            } catch {
                guard let handler = handler else {
                    #if DEBUG
                    Logger.shared.fault("🚨 UNHANDLED EFFECT ERROR: \(error)")
                    Logger.shared.fault("📍 This error was silently swallowed! Add error handling.")
                    #else
                    Logger.shared.error("Unhandled effect error (silent failure): \(error)")
                    #endif
                    return
                }
                await handler(error, send)
            }
        }))
    }

    /// Creates an effect that immediately sends one of the reducer's own actions.
    ///
    /// - Parameter action: The action to be sent.
    /// - Returns: An effect that delivers the specified action.
    public static func send(_ action: R.Action) -> Self {
        Self(operation: .send(.action(action)))
    }

    /// Creates an effect that immediately sends one of the reducer's events.
    ///
    /// - Parameter event: The event to be sent.
    /// - Returns: An effect that delivers the specified event.
    public static func send(_ event: R.Event) -> Self {
        Self(operation: .send(.event(event)))
    }

    /// Creates an effect that immediately sends a message that is already wrapped,
    /// as `.action(...)` or `.event(...)`.
    ///
    /// Use it when an action and an event share a case name, so the bare name is ambiguous.
    ///
    /// - Parameter message: The message to be sent.
    /// - Returns: An effect that delivers the specified message.
    public static func send(_ message: R.Message) -> Self {
        Self(operation: .send(message))
    }

    /// Creates an effect that sends several of the reducer's own actions sequentially.
    ///
    /// - Parameters:
    ///   - first: The first action to be sent.
    ///   - rest: The actions to be sent after it, in order.
    /// - Returns: An effect that delivers the specified actions.
    public static func merge(_ first: R.Action, _ rest: R.Action...) -> Self {
        merge(([first] + rest).map { .action($0) })
    }

    /// Creates an effect that sends several of the reducer's events sequentially.
    ///
    /// - Parameters:
    ///   - first: The first event to be sent.
    ///   - rest: The events to be sent after it, in order.
    /// - Returns: An effect that delivers the specified events.
    public static func merge(_ first: R.Event, _ rest: R.Event...) -> Self {
        merge(([first] + rest).map { .event($0) })
    }

    /// Creates an effect that sends several wrapped messages sequentially.
    ///
    /// Use it to mix actions and events: `.merge(.action(.reload), .event(.finished))`.
    /// With no messages it is `.none`.
    ///
    /// - Parameter messages: The messages to be sent in order.
    /// - Returns: An effect that delivers the specified messages.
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
            return lhsP == rhsP && lhsId == rhsId && lhsCancel == rhsCancel
        case let (.cancel(lhsId), .cancel(rhsId)):
            return lhsId == rhsId
        case let (.perform(lhsOperation, lhsInput, _), .perform(rhsOperation, rhsInput, _)):
            return lhsOperation == rhsOperation && lhsInput == rhsInput
        case let (.combine(lhsEffects), .combine(rhsEffects)):
            return lhsEffects == rhsEffects
        case let (.ask(lhs), .ask(rhs)):
            return lhs.operation == rhs.operation
                && lhs.input == rhs.input
                && lhs.cancellationId == rhs.cancellationId
                && lhs.cancelInFlight == rhs.cancelInFlight
        default:
            return false
        }
    }
}

/// A type that sends messages, commonly used within async effects.
///
/// Used inside `.run` effect bodies to send the reducer's own actions and events back
/// to the store. Call sites `await send(.loaded(items))` — the await hops the caller
/// onto MainActor for delivery and resumes them on return. No internal Task spawning.
///
/// - Parameters:
///   - R: The reducer the effect belongs to.
public struct Send<R: Reducer>: Sendable {
    let send: @Sendable (R.Message) async -> Void

    public init(send: @escaping @Sendable (R.Message) async -> Void) {
        self.send = send
    }

    /// Delivers one of the reducer's own actions on MainActor, unless the surrounding task is cancelled.
    public func callAsFunction(_ action: R.Action) async {
        guard !Task.isCancelled else { return }
        await self.send(.action(action))
    }

    /// Delivers one of the reducer's events on MainActor, unless the surrounding task is cancelled.
    public func callAsFunction(_ event: R.Event) async {
        guard !Task.isCancelled else { return }
        await self.send(.event(event))
    }

    /// Delivers a message that is already wrapped, as `.action(...)` or `.event(...)`,
    /// unless the surrounding task is cancelled.
    ///
    /// Use it when an action and an event share a case name, so the bare name is ambiguous.
    public func callAsFunction(_ message: R.Message) async {
        guard !Task.isCancelled else { return }
        await self.send(message)
    }

    /// Dispatches an action to a shared store referenced by `keyPath` in `StoreValues`.
    public func callAsFunction<Other: Reducer, S: Store<Other>>(
        _ keyPath: sending KeyPath<StoreValues, S>,
        action: S.Action
    ) async {
        guard !Task.isCancelled else { return }
        await MainActor.run {
            StoreValues.current(keyPath).send(action)
        }
    }
}
