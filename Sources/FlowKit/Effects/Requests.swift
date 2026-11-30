extension EffectOf {
    /// Performs one of the reducer's ``Reducer/Requests``, a ``Tell`` with no input:
    /// `.perform(\.close)`.
    public static func perform(_ operation: any KeyPath<R.Requests, Tell<Void>> & Sendable) -> Self {
        Self(operation: .perform(
            operation: operation,
            input: nil,
            perform: { requests in requests[keyPath: operation].perform(()) }
        ))
    }

    /// Performs one of the reducer's ``Reducer/Requests``, a ``Tell``, with `input`:
    /// `.perform(\.memberRemoved, state.id)`.
    ///
    /// The input is `Hashable`, so two effects can be compared in tests.
    public static func perform<Input: Hashable & Sendable>(
        _ operation: any KeyPath<R.Requests, Tell<Input>> & Sendable,
        _ input: Input
    ) -> Self {
        Self(operation: .perform(
            operation: operation,
            input: input,
            perform: { requests in requests[keyPath: operation].perform(input) }
        ))
    }

    /// Asks one of the reducer's ``Reducer/Requests``, an ``Ask`` with no input, and turns
    /// its answer into one of the reducer's events: `.ask(\.pickCircle) { .circlePicked($0) }`.
    ///
    /// The handler starts once this reducer has returned and its new state is in place;
    /// the answer comes later. Make the effect cancellable with
    /// ``cancellable(id:cancelInFlight:)`` to stop waiting with ``cancel(id:)``. Releasing
    /// the store stops waiting too.
    public static func ask<Value: Sendable>(
        _ operation: any KeyPath<R.Requests, Ask<Void, Value>> & Sendable,
        then: @escaping @Sendable (Answer<Value>) -> R.Event
    ) -> Self {
        Self(operation: .ask(Asking(operation: operation, input: nil, then: then) { requests, reply in
            requests[keyPath: operation].start((), reply)
        }))
    }

    /// Asks one of the reducer's ``Reducer/Requests``, an ``Ask``, with `input`:
    /// `.ask(\.newName, id) { .renamed($0) }`.
    public static func ask<Input: Hashable & Sendable, Value: Sendable>(
        _ operation: any KeyPath<R.Requests, Ask<Input, Value>> & Sendable,
        _ input: Input,
        then: @escaping @Sendable (Answer<Value>) -> R.Event
    ) -> Self {
        Self(operation: .ask(Asking(operation: operation, input: input, then: then) { requests, reply in
            requests[keyPath: operation].start(input, reply)
        }))
    }

    /// The event this effect's ``ask(_:then:)`` gives for `answer`, or `nil` if the effect
    /// asks nothing with this type of answer. For tests:
    ///
    /// ```swift
    /// let effect = reducer.reduce(into: &state, .action(.moveTapped))
    /// #expect(effect.event(answering: .answered(circle)) == .circlePicked(.answered(circle)))
    /// ```
    ///
    /// In a ``combine(_:)``, the first `ask` whose answer has this type answers.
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
    /// The operation and its input, for the trace and for comparing two effects.
    let operation: any PartialKeyPath<R.Requests> & Sendable
    let input: (any Hashable & Sendable)?

    /// Set by ``EffectOf/cancellable(id:cancelInFlight:)``.
    var cancellationId: (any Hashable & Sendable)? = nil
    var cancelInFlight = false

    /// Makes the reply, which hands the event for its answer and the answer to `deliver`,
    /// and what went wrong with the request to `report`. Returns the call that cancels the
    /// request and the call that starts the handler; the store registers the request in
    /// between.
    let open: @MainActor @Sendable (
        _ requests: R.Requests,
        _ deliver: @escaping @MainActor (R.Event, Answer<any Sendable>) -> Void,
        _ report: @escaping @MainActor @Sendable (Trace<R>.Problem) -> Void
    ) -> (cancel: @MainActor () -> Void, start: @MainActor () -> Void)

    /// The event for an answer, or `nil` when the answer is of another type.
    let event: @Sendable (Any) -> R.Event?

    init<Value: Sendable>(
        operation: any PartialKeyPath<R.Requests> & Sendable,
        input: (any Hashable & Sendable)?,
        then: @escaping @Sendable (Answer<Value>) -> R.Event,
        start: @escaping @MainActor @Sendable (R.Requests, Reply<Value>) -> HandlerOutcome
    ) {
        self.operation = operation
        self.input = input
        self.open = { requests, deliver, report in
            let reply = Reply<Value>(
                deliver: { answer in deliver(then(answer), answer.erased) },
                usedAfterEnd: { report(.replyAfterEnd(operation)) }
            )
            // Cancelling holds the reply weakly: one that nobody else holds ends as `.unanswered`.
            return ({ [weak reply] in reply?.cancel() }, {
                if start(requests, reply) == .storeGone {
                    report(.handlerStoreGone(operation))
                    reply.decline()
                }
            })
        }
        self.event = { answer in (answer as? Answer<Value>).map(then) }
    }
}
