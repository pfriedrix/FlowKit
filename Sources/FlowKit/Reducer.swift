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

extension ReducerMessage: Equatable where Action: Equatable, Event: Equatable {}

/// A protocol that defines the basic requirements for a reducer in a state management system.
///
/// The `Reducer` protocol is responsible for handling actions and updating
/// the state accordingly. Reducers take the current state and a message,
/// and return an effect that can trigger side effects.
///
/// A reducer lists what code outside the store may send as `Action`:
///
/// ```swift
/// enum Action { case increment, decrement }
///
/// func reduce(into state: inout State, _ message: Message) -> Effect<Message> {
///     switch message {
///     case .action(.increment):
///         state.count += 1
///         return .none
///     case .action(.decrement):
///         state.count -= 1
///         return .none
///     }
/// }
/// ```
///
/// A reducer whose effects report back declares a second list, `Event`. `Store.send(_:)`
/// accepts only `Action`, so nothing outside the store can send an event:
///
/// ```swift
/// enum Action { case refreshTapped }
/// enum Event { case loaded([Item]) }
///
/// func reduce(into state: inout State, _ message: Message) -> Effect<Message> {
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
/// An effect can send back either kind: an event, or one of the reducer's own actions.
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
    /// Declare it for what code outside the store must not be able to send, such as
    /// the result of a request. Without it a reducer has no events: its messages are
    /// all actions.
    associatedtype Event: Sendable = Never

    /// Reduces the current state by applying an action from outside or an event from an effect.
    ///
    /// This method modifies the state based on the provided message and returns
    /// an effect that may trigger side effects and send actions and events back.
    ///
    /// - Parameters:
    ///   - state: The current state of the application, which will be modified by the message.
    ///   - message: The action or the event to apply to the state.
    /// - Returns: An effect that may trigger further state updates.
    @MainActor
    func reduce(into state: inout State, _ message: Message) -> Effect<Message>
}

extension Reducer {

    /// What `reduce(into:_:)` receives: `.action(Action)` or `.event(Event)`.
    ///
    /// If the app has its own type named `Message`, that type wins inside the reducer.
    /// Spell this one `Self.Message` there.
    public typealias Message = ReducerMessage<Action, Event>
}
