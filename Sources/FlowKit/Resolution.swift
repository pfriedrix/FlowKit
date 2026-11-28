/// A type that encapsulates the result of a state reduction operation.
///
/// `Resolution` represents the outcome of applying an action or an event to a state through a reducer.
/// It contains both the updated state and any side effects that should be executed as a result
/// of the state change. This type serves as the return value from state reduction operations,
/// providing a clean separation between state updates and effect handling.
///
/// The resolution pattern allows reducers to be pure functions that don't directly execute
/// side effects, while still being able to specify what effects should occur. This maintains
/// the predictability of state changes while enabling complex asynchronous workflows.
///
/// - Parameters:
///   - R: The reducer that produced the state and the effect.
struct Resolution<R: Reducer> {
    
    /// The updated state after the action has been applied.
    ///
    /// This represents the new state that should replace the current state in the store.
    /// The state is computed by the reducer based on the previous state and the dispatched action.
    let state: R.State
    
    /// The effect that should be executed as a result of the state change.
    ///
    /// Effects represent side effects such as network requests, database operations,
    /// or further messages that should be delivered. The effect is handled separately
    /// from the state update to maintain the purity of the reduction process.
    let effect: EffectOf<R>
}
