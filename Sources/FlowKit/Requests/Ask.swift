/// An operation a reducer asks another store to do, with an answer that comes now,
/// later or never.
///
/// Declare it as a property of the reducer's ``Reducer/Requests`` and ask it from
/// `reduce`. The answer comes back as one of the reducer's events:
///
/// ```swift
/// struct MemberDetailReducer: Reducer {
///     struct Requests: Sendable {
///         var pickCircle: Ask<Void, Circle.ID>
///     }
///
///     func reduce(into state: inout State, _ message: Message) -> Effect {
///         switch message {
///         case .action(.moveTapped):
///             return .ask(\.pickCircle) { .circlePicked($0) }
///         case let .event(.circlePicked(.answered(circle))):
///             state.circle = circle
///             return .none
///         case .event(.circlePicked(.unanswered)):
///             return .none
///         // ...
///         }
///     }
/// }
/// ```
///
/// The code that creates the store gives the handler. It gets the input and a ``Reply``
/// to answer through, now or later:
///
/// ```swift
/// pickCircle: Ask(using: layers) { _, reply, layers in
///     let picker = Store(initial: .init(), reducer: CirclePickerReducer(),
///                        requests: .init(done: reply.tell))
///     reply.bind(to: picker,
///                start: { layers.send(.present($0)) },
///                end:   { layers.send(.dismiss($0)) })
/// }
/// ```
public struct Ask<Input: Sendable, Value: Sendable>: Sendable {
    let start: @MainActor @Sendable (Input, Reply<Value>) -> Void

    /// A handler that runs `start` with the operation's input and the reply to answer through.
    ///
    /// Reach other stores through ``init(using:start:)``, which holds them weakly. A store
    /// used here directly is held strongly, and two stores that hold each other this way
    /// are never released.
    ///
    /// - Parameter start: What the operation does, given its input and the reply.
    public init(_ start: @escaping @MainActor @Sendable (Input, Reply<Value>) -> Void) {
        self.start = start
    }

    /// A handler that gets `stores` as parameters, after the operation's input and the reply.
    ///
    /// The stores are held weakly. If any of them is gone when the operation comes, the
    /// handler doesn't run and the answer is ``Answer/unanswered``.
    ///
    /// - Parameters:
    ///   - stores: The stores the handler works with.
    ///   - start: What the operation does, given its input, the reply and the stores.
    public init<each S: Reducer>(
        using stores: repeat Store<each S>,
        start: @escaping @MainActor @Sendable (Input, Reply<Value>, repeat Store<each S>) -> Void
    ) {
        let boxes = (repeat WeakBox(each stores))
        self.start = { input, reply in
            guard let alive = try? (repeat (each boxes).unwrap()) else {
                Logger.shared.info("a request was not answered: a store its handler uses is gone")
                reply.decline()
                return
            }
            start(input, reply, repeat each alive)
        }
    }

    /// A handler that answers `value` at once, for tests and previews.
    public static func answer(_ value: Value) -> Self {
        Ask { _, reply in reply.answer(value) }
    }

    /// A handler that gives ``Answer/unanswered`` at once, for tests and previews.
    public static var decline: Self {
        Ask { _, reply in reply.decline() }
    }
}

/// How an ``Ask`` ended.
public enum Answer<Value: Sendable>: Sendable {
    /// The handler answered with a value.
    case answered(Value)
    /// No answer will come: the handler declined, the store bound to the reply was closed
    /// or released, or the reply was released without an answer.
    case unanswered
}

extension Answer: Equatable where Value: Equatable {}
extension Answer: Hashable where Value: Hashable {}

/// What the handler of an ``Ask`` answers through.
///
/// One answer counts: the first one. A later answer is ignored and logged. The answer
/// reaches the store that asked as one of its events.
///
/// A request ends in exactly one way:
/// - an answer, through ``answer(_:)`` or ``tell``;
/// - ``Answer/unanswered``, through ``decline()``, when the store bound with
///   ``bind(to:start:end:)`` is closed or released, or when the reply is released
///   without an answer;
/// - cancellation, when the store that asked is closed or released, or cancels the
///   request by its id. A late answer is then dropped, and no event comes.
@MainActor
public final class Reply<Value: Sendable>: Sendable {
    /// Hands the answer to the store that asked. Cleared once the request has ended.
    private var deliver: (@MainActor (Answer<Value>) -> Void)?

    private var hasEnded = false
    private var wasCancelled = false

    /// Runs `end` of ``bind(to:start:end:)`` if the bound store is still alive.
    private var end: (@MainActor () -> Void)?

    /// Stops the bound store from reporting that it is gone.
    private var unbind: (@MainActor () -> Void)?

    /// The body given to ``onCancel(_:)``.
    private var cancelled: (@MainActor () -> Void)?

    init(deliver: @escaping @MainActor (Answer<Value>) -> Void) {
        self.deliver = deliver
    }

    /// Answers the request with `value`. Only the first answer counts.
    public func answer(_ value: Value) {
        finish(.answered(value))
    }

    /// Says that no answer will come: the store that asked gets ``Answer/unanswered``.
    public func decline() {
        finish(.unanswered)
    }

    /// Ties the request to the store that answers it, such as a picker on screen.
    ///
    /// `start` runs at once, with the store, to show it. `end` runs exactly once, when the
    /// request ends with an answer, ``Answer/unanswered`` or cancellation while the store is
    /// still alive, to take it away. The store that asked gets its event before `end` runs.
    ///
    /// The store is held weakly and comes to both closures as a parameter. If it is closed
    /// or released before answering, the answer is ``Answer/unanswered`` and `end` doesn't
    /// run: the store is gone already, such as a sheet swiped away.
    ///
    /// ```swift
    /// reply.bind(to: picker,
    ///            start: { layers.send(.present($0)) },
    ///            end:   { layers.send(.dismiss($0)) })
    /// ```
    ///
    /// Bind a reply once, before it ends. A reply that has ended doesn't run `start`.
    ///
    /// - Parameters:
    ///   - store: The store that answers the request.
    ///   - start: Shows the store.
    ///   - end: Takes the store away once the request has ended.
    public func bind<Other: Reducer>(
        to store: Store<Other>,
        start: @MainActor (Store<Other>) -> Void,
        end: @escaping @MainActor (Store<Other>) -> Void
    ) {
        guard !hasEnded else {
            Logger.shared.info("a reply was bound after its request ended; nothing was shown")
            return
        }
        guard !store.isClosed else {
            finish(.unanswered)
            return
        }
        unbind?()
        let box = WeakBox(store)
        let token = store.whenGone { [weak self] in self?.boundStoreGone() }
        unbind = { box.value?.stopWhenGone(token) }
        self.end = { if let store = box.value { end(store) } }
        start(store)
    }

    /// Runs `body` when the store that asked is closed or released, or cancels the request,
    /// before an answer.
    ///
    /// For a handler whose answer doesn't come from a store, such as a system photo picker:
    /// `body` takes it away. If the request was cancelled already, `body` runs at once.
    ///
    /// - Parameter body: What to do once nobody waits for the answer.
    public func onCancel(_ body: @escaping @MainActor () -> Void) {
        if wasCancelled {
            body()
        } else if !hasEnded {
            cancelled = body
        }
    }

    /// A handler that answers this request with its input, for the requests of the store
    /// that answers:
    ///
    /// ```swift
    /// let picker = Store(initial: .init(), reducer: CirclePickerReducer(),
    ///                    requests: .init(done: reply.tell))
    /// ```
    ///
    /// The handler holds the reply, so the reply lives as long as that store.
    public var tell: Tell<Value> {
        Tell { [self] value in answer(value) }
    }

    /// Ends the request with `answer`, unless it has ended already.
    private func finish(_ answer: Answer<Value>) {
        guard !hasEnded else {
            Logger.shared.info("a request has ended already; ignored \(String(describing: answer))")
            return
        }
        hasEnded = true
        cancelled = nil
        let deliver = self.deliver
        self.deliver = nil
        deliver?(answer)
        runEnd()
    }

    /// The bound store was closed or released before answering: `.unanswered`, without `end`.
    private func boundStoreGone() {
        guard !hasEnded else { return }
        end = nil
        unbind = nil
        finish(.unanswered)
    }

    /// Unbinds the store and runs `end` if it is still alive.
    private func runEnd() {
        let end = self.end
        self.end = nil
        unbind?()
        unbind = nil
        end?()
    }

    /// Gives ``Answer/unanswered`` if the request is still open: nobody can answer it any more.
    isolated deinit {
        if !hasEnded { finish(.unanswered) }
    }
}

extension Reply: OpenRequest {
    /// The store that asked stopped waiting: drops the answer and runs `end` or `onCancel`.
    func cancel() {
        guard !hasEnded else { return }
        hasEnded = true
        wasCancelled = true
        deliver = nil
        let cancelled = self.cancelled
        self.cancelled = nil
        runEnd()
        cancelled?()
    }
}

/// A request a store waits an answer for, which the store can cancel.
@MainActor
protocol OpenRequest: AnyObject {
    /// Stops waiting: a late answer is dropped.
    func cancel()
}
