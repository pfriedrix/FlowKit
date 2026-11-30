extension EffectOf {
    /// Performs one of the reducer's ``Reducer/Requests`` that takes no input.
    ///
    /// The handler given where the store was created runs once this reducer has
    /// returned and its new state is in place:
    ///
    /// ```swift
    /// case .action(.closeTapped):
    ///     return .perform(\.close)
    /// ```
    ///
    /// - Parameter operation: The operation, as a key path into the reducer's `Requests`.
    /// - Returns: An effect that runs the operation's handler.
    public static func perform(_ operation: any KeyPath<R.Requests, Tell<Void>> & Sendable) -> Self {
        Self(operation: .perform(
            operation: operation,
            input: nil,
            perform: { requests in requests[keyPath: operation].perform(()) }
        ))
    }

    /// Performs one of the reducer's ``Reducer/Requests`` with `input`.
    ///
    /// The handler given where the store was created runs once this reducer has
    /// returned and its new state is in place:
    ///
    /// ```swift
    /// case .event(.deleted):
    ///     return .perform(\.memberRemoved, state.id)
    /// ```
    ///
    /// The input is `Hashable`, so two effects can be compared in tests.
    ///
    /// - Parameters:
    ///   - operation: The operation, as a key path into the reducer's `Requests`.
    ///   - input: What the operation is given.
    /// - Returns: An effect that runs the operation's handler with `input`.
    public static func perform<Input: Hashable & Sendable>(
        _ operation: any KeyPath<R.Requests, Tell<Input>> & Sendable,
        _ input: Input
    ) -> Self {
        Self(operation: .perform(
            operation: operation,
            input: AnyHashable(input),
            perform: { requests in requests[keyPath: operation].perform(input) }
        ))
    }

    /// Several effects of one step, handled left to right.
    ///
    /// ```swift
    /// return .combine(.perform(\.memberRemoved, id), .perform(\.close))
    /// ```
    ///
    /// `.none` effects are left out: with none left it is `.none`, with one left it is
    /// that effect.
    ///
    /// - Parameter effects: The effects, in the order they are handled.
    /// - Returns: An effect that handles each of `effects` in turn.
    public static func combine(_ effects: Self...) -> Self {
        let effects = effects.filter { !$0.isNone }
        switch effects.count {
        case 0: return .none
        case 1: return effects[0]
        default: return Self(operation: .combine(effects))
        }
    }
}
