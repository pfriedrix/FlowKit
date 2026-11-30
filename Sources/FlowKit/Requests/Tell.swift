/// The requests of a reducer that needs nothing from other stores.
///
/// It is the default of ``Reducer/Requests``: a reducer that leaves `Requests` out
/// gets this one, and its store is created without handlers, `Store(initial:reducer:)`.
/// Only FlowKit makes its value.
public struct Standalone: Sendable {
    init() {}
}

/// An operation a reducer asks another store to do, with no answer expected.
///
/// Declare it as a property of the reducer's ``Reducer/Requests``, perform it from
/// `reduce`, and give its handler where the store is created:
///
/// ```swift
/// struct DetailReducer: Reducer {
///     struct Requests: Sendable {
///         var close: Tell<Void>
///         var memberRemoved: Tell<Member.ID>
///     }
///
///     func reduce(into state: inout State, _ message: Message) -> Effect {
///         switch message {
///         case .event(.deleted):
///             return .combine(.perform(\.memberRemoved, state.id), .perform(\.close))
///         // ...
///         }
///     }
/// }
///
/// let detail = Store(initial: .init(), reducer: DetailReducer(), requests: .init(
///     close: .send(to: stack, .pop),
///     memberRemoved: .send(to: people, PeopleReducer.Action.memberRemoved)
/// ))
/// ```
///
/// A handler runs on the main actor once the reducer's new state is in place.
public struct Tell<Input: Sendable>: Sendable {
    let perform: @MainActor @Sendable (Input) -> HandlerOutcome

    /// A handler that runs `perform` with the operation's input.
    ///
    /// Reach other stores through ``init(using:perform:)`` or `send(to:_:)`, which hold
    /// them weakly. A store used here directly is held strongly, and two stores
    /// that hold each other this way are never released.
    public init(_ perform: @escaping @MainActor @Sendable (Input) -> Void) {
        self.perform = { input in
            perform(input)
            return .ran
        }
    }

    init(outcome perform: @escaping @MainActor @Sendable (Input) -> HandlerOutcome) {
        self.perform = perform
    }

    /// A handler that gets `stores` as parameters, after the operation's input.
    ///
    /// The stores are held weakly. If any of them is gone when the operation comes,
    /// the handler doesn't run, and the store that performed it reports
    /// ``Trace/Problem/handlerStoreGone(_:)``.
    ///
    /// ```swift
    /// close: Tell(using: stack) { _, stack in stack.send(.pop) }
    /// ```
    ///
    /// Name each parameter like the store it stands for: inside the closure the name
    /// then means the parameter, so the store from outside can't be captured by mistake.
    public init<each S: Reducer>(
        using stores: repeat Store<each S>,
        perform: @escaping @MainActor @Sendable (Input, repeat Store<each S>) -> Void
    ) {
        let boxes = (repeat WeakBox(each stores))
        self.perform = { input in
            guard let alive = try? (repeat (each boxes).unwrap()) else { return .storeGone }
            perform(input, repeat each alive)
            return .ran
        }
    }

    /// A handler that sends `store` the action made from the operation's input.
    ///
    /// The store is held weakly. Once it is gone, the operation does nothing, and the store
    /// that performed it reports ``Trace/Problem/handlerStoreGone(_:)``.
    public static func send<Other: Reducer>(
        to store: Store<Other>,
        _ action: @escaping @Sendable (Input) -> Other.Action
    ) -> Self {
        let box = WeakBox(store)
        return Tell(outcome: { input in
            guard let store = box.value else { return .storeGone }
            store.send(action(input))
            return .ran
        })
    }

    /// A handler that does nothing, for tests and previews.
    public static var ignore: Self {
        Tell { _ in }
    }
}

extension Tell where Input == Void {
    /// A handler that sends `store` the given action. The store is held weakly, and a gone
    /// store is reported, as with the `send(to:_:)` that makes the action from the input.
    public static func send<Other: Reducer>(to store: Store<Other>, _ action: Other.Action) -> Self {
        send(to: store) { _ in action }
    }
}

/// Whether a handler ran. One that reaches other stores doesn't when one of them is gone.
enum HandlerOutcome {
    case ran
    case storeGone
}

/// Holds an object weakly, so a handler can reach a store without keeping it alive.
///
/// Read only on the main actor, where stores live.
final class WeakBox<Object: AnyObject>: @unchecked Sendable {
    weak var value: Object?

    init(_ value: Object) {
        self.value = value
    }

    func unwrap() throws -> Object {
        guard let value else { throw Gone() }
        return value
    }

    struct Gone: Error {}
}
