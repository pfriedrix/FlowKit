
import Foundation
import SwiftUI

/// A type that represents an effect which can trigger a side effect in a state management system.
///
/// `Effect` encapsulates a state-dependent operation, allowing optional messages
/// to be sent back as part of a state change, commonly used with reducers to
/// handle asynchronous tasks or side effects.
///
/// A reducer returns `Effect<Message>`, so what its effects send back is one of its
/// own actions or one of its own events. Write the action or the event itself:
/// `.send(.loaded(items))`, `await send(.refreshTapped)`.
///
/// - Parameters:
///   - Message: The type the effect sends back to its own reducer: the reducer's `Message`.
public struct Effect<Message: Sendable> {
    /// An enumeration describing the types of operations an `Effect` can perform.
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
        case send(Message)
        case merge([Message])
        case run(
            priority: TaskPriority?,
            cancellationId: AnyHashable?,
            cancelInFlight: Bool,
            operation: @Sendable (_ send: Send<Message>) async -> Void
        )
        case cancel(AnyHashable)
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

extension Effect {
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
    /// - Returns: An `Effect` that runs the specified operation.
    public static func run(
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable (_ send: Send<Message>) async throws -> Void,
        catch handler: (@Sendable (_ error: any Error, _ send: Send<Message>) async -> Void)? = nil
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

    /// Creates an effect that immediately sends a message.
    ///
    /// In a reducer, prefer passing the action or the event itself; this form takes
    /// it already wrapped, as `.action(...)` or `.event(...)`.
    ///
    /// - Parameter message: The message to be sent.
    /// - Returns: An `Effect` that delivers the specified message.
    public static func send(_ message: Message) -> Self {
        Self(operation: .send(message))
    }

    /// Creates an effect that sends multiple messages sequentially.
    ///
    /// In a reducer, prefer passing the actions or the events themselves. Use this
    /// form to mix the two: `.merge(.action(.reload), .event(.finished))`.
    ///
    /// - Parameter messages: The messages to be sent in order.
    /// - Returns: An `Effect` that delivers the specified messages.
    public static func merge(_ messages: Message...) -> Self {
        merge(messages)
    }

    private static func merge(_ messages: [Message]) -> Self {
        guard !messages.isEmpty else { return .none }
        return Self(operation: .merge(messages))
    }
}

// MARK: - Sending a reducer's actions and events

extension Effect {
    /// Creates an effect that immediately sends one of the reducer's own actions.
    ///
    /// - Parameter action: The action to be sent.
    /// - Returns: An `Effect` that delivers the specified action.
    public static func send<Action, Event>(_ action: Action) -> Self where Message == ReducerMessage<Action, Event> {
        Self(operation: .send(.action(action)))
    }

    /// Creates an effect that immediately sends one of the reducer's own events.
    ///
    /// - Parameter event: The event to be sent.
    /// - Returns: An `Effect` that delivers the specified event.
    public static func send<Action, Event>(_ event: Event) -> Self where Message == ReducerMessage<Action, Event> {
        Self(operation: .send(.event(event)))
    }

    /// Creates an effect that sends several of the reducer's own actions sequentially.
    ///
    /// - Parameter actions: The actions to be sent in order.
    /// - Returns: An `Effect` that delivers the specified actions.
    public static func merge<Action, Event>(_ actions: Action...) -> Self where Message == ReducerMessage<Action, Event> {
        merge(actions.map { .action($0) })
    }

    /// Creates an effect that sends several of the reducer's own events sequentially.
    ///
    /// - Parameter events: The events to be sent in order.
    /// - Returns: An `Effect` that delivers the specified events.
    public static func merge<Action, Event>(_ events: Event...) -> Self where Message == ReducerMessage<Action, Event> {
        merge(events.map { .event($0) })
    }
}

extension Effect {
    /// Returns `true` if this effect represents no operation.
    public var isNone: Bool {
        if case .none = operation { return true }
        return false
    }
}

extension Effect: Equatable where Message: Equatable {
    /// Structural equality for effects whose messages are `Equatable`.
    ///
    /// `.run` effects compare by `TaskPriority`, `cancellationId`, and
    /// `cancelInFlight` — the closure itself is treated as opaque, since
    /// closures cannot be compared.
    public static func == (lhs: Effect, rhs: Effect) -> Bool {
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
///   - Message: The type to send back to the effect's own reducer: the reducer's `Message`.
public struct Send<Message>: Sendable {
    let send: @Sendable (Message) async -> Void

    public init(send: @escaping @Sendable (Message) async -> Void) {
        self.send = send
    }

    /// Delivers a message on MainActor, unless the surrounding task is cancelled.
    ///
    /// In a reducer, prefer passing the action or the event itself; this form takes
    /// it already wrapped, as `.action(...)` or `.event(...)`.
    public func callAsFunction(_ message: Message) async {
        guard !Task.isCancelled else { return }
        await self.send(message)
    }

    /// Delivers one of the reducer's own actions on MainActor, unless the surrounding task is cancelled.
    public func callAsFunction<Action, Event>(_ action: Action) async where Message == ReducerMessage<Action, Event> {
        guard !Task.isCancelled else { return }
        await self.send(.action(action))
    }

    /// Delivers one of the reducer's own events on MainActor, unless the surrounding task is cancelled.
    public func callAsFunction<Action, Event>(_ event: Event) async where Message == ReducerMessage<Action, Event> {
        guard !Task.isCancelled else { return }
        await self.send(.event(event))
    }

    /// Dispatches an action to a shared store referenced by `keyPath` in `StoreValues`.
    public func callAsFunction<R: Reducer, S: Store<R>>(
        _ keyPath: sending KeyPath<StoreValues, S>,
        action: S.Action
    ) async {
        guard !Task.isCancelled else { return }
        await MainActor.run {
            StoreValues.current(keyPath).send(action)
        }
    }
}
