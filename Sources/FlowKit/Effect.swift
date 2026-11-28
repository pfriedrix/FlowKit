
import Foundation
import SwiftUI

/// A type that represents an effect which can trigger a side effect in a state management system.
///
/// `Effect` encapsulates a state-dependent operation, allowing optional events
/// to be sent back as part of a state change, commonly used with reducers to
/// handle asynchronous tasks or side effects.
///
/// - Parameters:
///   - Event: The type the effect sends back to its own reducer: the reducer's `Event`.
///     A reducer that declares no `Event` returns effects that send nothing back.
public struct Effect<Event: Sendable> {
    /// An enumeration describing the types of operations an `Effect` can perform.
    ///
    /// - `none`: Represents the absence of an effect.
    /// - `send`: Directly sends an event.
    /// - `merge`: Sends multiple events sequentially.
    /// - `run`: Executes an asynchronous task. When `cancellationId` is non-nil the
    ///   task is registered in the store's MainActor-isolated task registry and can
    ///   later be cancelled via `.cancel(id:)`.
    /// - `cancel`: Cancels any in-flight cancellable task associated with the given id.
    enum Operation {
        case none
        case send(Event)
        case merge([Event])
        case run(
            priority: TaskPriority?,
            cancellationId: AnyHashable?,
            cancelInFlight: Bool,
            operation: @Sendable (_ send: Send<Event>) async -> Void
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
    
    /// Creates an asynchronous effect that can send multiple events during its execution.
    ///
    /// - Parameters:
    ///   - priority: The priority for the asynchronous task. Default is `nil`.
    ///   - operation: A closure representing the asynchronous task.
    ///   - handler: A closure to handle errors thrown by the operation, if any.
    /// - Returns: An `Effect` that runs the specified operation.
    public static func run(
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable (_ send: Send<Event>) async throws -> Void,
        catch handler: (@Sendable (_ error: any Error, _ send: Send<Event>) async -> Void)? = nil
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
    
    /// Creates an effect that immediately sends an event.
    ///
    /// - Parameter event: The event to be sent.
    /// - Returns: An `Effect` that delivers the specified event.
    public static func send(_ event: Event) -> Self {
        Self(operation: .send(event))
    }
    
    /// Creates an effect that sends multiple events sequentially.
    ///
    /// - Parameter events: The events to be sent in order.
    /// - Returns: An `Effect` that delivers the specified events.
    public static func merge(_ events: Event...) -> Self {
        guard !events.isEmpty else { return .none }
        return Self(operation: .merge(events))
    }
}

extension Effect {
    /// Returns `true` if this effect represents no operation.
    public var isNone: Bool {
        if case .none = operation { return true }
        return false
    }
}

extension Effect: Equatable where Event: Equatable {
    /// Structural equality for effects whose events are `Equatable`.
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

/// A type that sends events, commonly used within async effects.
///
/// Used inside `.run` effect bodies to send events back to the store.
/// Call sites `await send(.event)` — the await hops the caller onto MainActor
/// for delivery and resumes them on return. No internal Task spawning.
///
/// - Parameters:
///   - Event: The type to send back to the effect's own reducer: the reducer's `Event`.
public struct Send<Event>: Sendable {
    let send: @Sendable (Event) async -> Void

    public init(send: @escaping @Sendable (Event) async -> Void) {
        self.send = send
    }

    /// Delivers an event on MainActor, unless the surrounding task is cancelled.
    public func callAsFunction(_ event: Event) async {
        guard !Task.isCancelled else { return }
        await self.send(event)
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
