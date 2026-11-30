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

    /// Asks one of the reducer's ``Reducer/Requests`` that takes no input, and turns its
    /// answer into one of the reducer's events.
    ///
    /// The handler given where the store was created starts once this reducer has returned
    /// and its new state is in place. The answer comes later as the event `then` makes:
    ///
    /// ```swift
    /// case .action(.moveTapped):
    ///     return .ask(\.pickCircle) { .circlePicked($0) }
    /// ```
    ///
    /// Make it cancellable with ``cancellable(id:cancelInFlight:)`` to stop waiting with
    /// ``cancel(id:)``. Closing or releasing the store stops waiting too. A late answer is
    /// then dropped, and no event comes.
    ///
    /// - Parameters:
    ///   - operation: The operation, as a key path into the reducer's `Requests`.
    ///   - then: The event for the answer.
    /// - Returns: An effect that starts the operation's handler.
    public static func ask<Value: Sendable>(
        _ operation: any KeyPath<R.Requests, Ask<Void, Value>> & Sendable,
        then: @escaping @Sendable (Answer<Value>) -> R.Event
    ) -> Self {
        Self(operation: .ask(Asking(operation: operation, input: nil, then: then) { requests, reply in
            requests[keyPath: operation].start((), reply)
        }))
    }

    /// Asks one of the reducer's ``Reducer/Requests`` with `input`, and turns its answer
    /// into one of the reducer's events.
    ///
    /// ```swift
    /// case let .action(.renameTapped(id)):
    ///     return .ask(\.newName, id) { .renamed($0) }
    /// ```
    ///
    /// The input is `Hashable`, so two effects can be compared in tests.
    ///
    /// - Parameters:
    ///   - operation: The operation, as a key path into the reducer's `Requests`.
    ///   - input: What the operation is given.
    ///   - then: The event for the answer.
    /// - Returns: An effect that starts the operation's handler with `input`.
    public static func ask<Input: Hashable & Sendable, Value: Sendable>(
        _ operation: any KeyPath<R.Requests, Ask<Input, Value>> & Sendable,
        _ input: Input,
        then: @escaping @Sendable (Answer<Value>) -> R.Event
    ) -> Self {
        Self(operation: .ask(Asking(operation: operation, input: AnyHashable(input), then: then) { requests, reply in
            requests[keyPath: operation].start(input, reply)
        }))
    }

    /// The event this effect's ``ask(_:then:)`` gives for `answer`, for tests:
    ///
    /// ```swift
    /// let effect = reducer.reduce(into: &state, .action(.moveTapped))
    /// #expect(effect.event(answering: .answered(circle)) == .circlePicked(.answered(circle)))
    /// ```
    ///
    /// In a ``combine(_:)``, the first `ask` whose answer has this type answers.
    ///
    /// - Parameter answer: The answer the handler would give.
    /// - Returns: The event, or `nil` if the effect asks nothing with this type of answer.
    public func event<Value: Sendable>(answering answer: Answer<Value>) -> R.Event? {
        switch operation {
        case let .ask(asking):
            return asking.event(answer)
        case let .combine(effects):
            return effects.lazy.compactMap { $0.event(answering: answer) }.first
        default:
            return nil
        }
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

/// An ``EffectOf/ask(_:then:)`` as the store handles it.
struct Asking<R: Reducer> {
    /// The operation, for logs and for comparing two effects.
    let operation: AnyKeyPath

    /// The operation's input, for logs and for comparing two effects.
    let input: AnyHashable?

    /// Set by ``EffectOf/cancellable(id:cancelInFlight:)``.
    var cancellationId: AnyHashable? = nil
    var cancelInFlight = false

    /// Makes the reply, which hands the event for its answer and the answer's description
    /// to `deliver`, and the call that starts the handler with it. The store keeps the
    /// reply before the handler starts, so an answer given at once finds it.
    let open: @MainActor @Sendable (
        _ requests: R.Requests,
        _ deliver: @escaping @MainActor (R.Event, String) -> Void
    ) -> (reply: any OpenRequest, start: @MainActor () -> Void)

    /// The event for an answer, or `nil` when the answer is of another type.
    let event: @Sendable (Any) -> R.Event?

    init<Value: Sendable>(
        operation: AnyKeyPath,
        input: AnyHashable?,
        then: @escaping @Sendable (Answer<Value>) -> R.Event,
        start: @escaping @MainActor @Sendable (R.Requests, Reply<Value>) -> Void
    ) {
        self.operation = operation
        self.input = input
        self.open = { requests, deliver in
            let reply = Reply<Value> { answer in deliver(then(answer), String(describing: answer)) }
            return (reply, { start(requests, reply) })
        }
        self.event = { answer in (answer as? Answer<Value>).map(then) }
    }
}
