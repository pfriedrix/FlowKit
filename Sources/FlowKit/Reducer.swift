/// What reaches a reducer: an action sent from outside the store, or an event sent by
/// one of the reducer's own effects.
///
/// Inside a reducer this type is spelled ``Reducer/Message``. Only the store creates
/// its values: `Store.send(_:)` wraps what it is given in `.action`, and whatever an
/// effect sends arrives as `.event`.
///
/// - Parameters:
///   - Action: What code outside the store may send.
///   - Event: What only the reducer's own effects may send.
public enum ReducerMessage<Action: Sendable, Event: Sendable>: Sendable {

    /// An action sent from outside the store, through `Store.send(_:)`.
    case action(Action)

    /// An event sent by one of the reducer's own effects.
    case event(Event)
}

/// A protocol that defines the basic requirements for a reducer in a state management system.
///
/// The `Reducer` protocol is responsible for handling actions and updating
/// the state accordingly. Reducers take the current state and an action,
/// and return an effect that can update the state or trigger side effects.
///
/// A reducer is written in one of two ways.
///
/// With a single list of actions, implement `reduce(into:action:)`. Its effects send
/// actions from the same list, and so can any code that holds the store:
///
/// ```swift
/// enum Action { case refreshTapped, loaded([Item]) }
///
/// func reduce(into state: inout State, action: Action) -> Effect<Action>
/// ```
///
/// To keep what effects report apart from what callers may send, declare a second list,
/// `Event`, and implement `reduce(into:_:)`. `Store.send(_:)` then accepts only `Action`,
/// and the reducer's effects send only `Event`:
///
/// ```swift
/// enum Action { case refreshTapped }
/// enum Event { case loaded([Item]) }
///
/// func reduce(into state: inout State, _ message: Message) -> Effect<Event> {
///     switch message {
///     case .action(.refreshTapped):
///         state.isLoading = true
///         return .run { send in await send(.loaded(try await api.items())) }
///     case let .event(.loaded(items)):
///         state.isLoading = false
///         state.items = items
///         return .none
///     }
/// }
/// ```
///
/// - Parameters:
///   - State: The type representing the state managed by the reducer.
///   - Action: The type representing the actions that code outside the store may send.
public protocol Reducer<State, Action>: Sendable {

    /// The type of state being stored.
    associatedtype State: Sendable

    /// The type of action that code outside the store may send.
    associatedtype Action: Sendable

    /// The type of event that only the reducer's own effects may send.
    ///
    /// Defaults to `Action`: a reducer that doesn't declare `Event` has one list, and
    /// its effects send actions from it.
    associatedtype Event: Sendable = Action

    /// Reduces the current state by applying the given action.
    ///
    /// Implement this in a reducer that has a single list of actions. A reducer that
    /// declares `Event` implements `reduce(into:_:)` instead and gets this method for free.
    ///
    /// - Parameters:
    ///   - state: The current state of the application, which will be modified by the action.
    ///   - action: The action to apply to the state.
    /// - Returns: An effect that may trigger further state updates.
    @MainActor
    func reduce(into state: inout State, action: Action) -> Effect<Event>

    /// Reduces the current state by applying an action from outside or an event from an effect.
    ///
    /// Implement this in a reducer that declares `Event`. A reducer with a single list
    /// of actions implements `reduce(into:action:)` instead and gets this method for free.
    ///
    /// - Parameters:
    ///   - state: The current state of the application, which will be modified by the message.
    ///   - message: The action or the event to apply to the state.
    /// - Returns: An effect that may trigger further state updates.
    @MainActor
    func reduce(into state: inout State, _ message: ReducerMessage<Action, Event>) -> Effect<Event>
}

extension Reducer {

    /// What `reduce(into:_:)` receives: `.action(Action)` or `.event(Event)`.
    ///
    /// If the app has its own type named `Message`, that type wins inside the reducer.
    /// Spell this one `Self.Message` there.
    public typealias Message = ReducerMessage<Action, Event>

    /// Applies an action through `reduce(into:_:)`, for reducers that declare `Event`.
    @MainActor
    public func reduce(into state: inout State, action: Action) -> Effect<Event> {
        reduce(into: &state, .action(action))
    }
}

extension Reducer where Event == Action {

    /// Applies an action or an event through `reduce(into:action:)`, for reducers
    /// with a single list of actions.
    @MainActor
    public func reduce(into state: inout State, _ message: ReducerMessage<Action, Event>) -> Effect<Event> {
        switch message {
        case let .action(action), let .event(action):
            reduce(into: &state, action: action)
        }
    }

    /// Keeps a reducer that implements neither `reduce` a compile error. Without this
    /// the two default implementations above would satisfy each other and loop forever.
    @available(*, unavailable, message: "Implement reduce(into:action:), or declare Event and implement reduce(into:_:).")
    @MainActor
    public func reduce(into state: inout State, action: Action) -> Effect<Event> {
        fatalError()
    }
}
