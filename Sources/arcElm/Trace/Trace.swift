/// Who reads what a store did.
///
/// The code that creates a store gives its trace, as it gives its persistence and its
/// requests. Without one, the store writes to the system log, ``os``:
///
/// ```swift
/// let clock = Store(initial: .init(), reducer: ClockReducer(), trace: .ignore)
///
/// extension Trace {
///     static var app: Self {
///         .combine(.os, Trace { entry, store in
///             if case .problem = entry { crashReporter.breadcrumb("\(store): \(entry)") }
///         })
///     }
/// }
/// ```
///
/// A trace is called on the main actor, once for each ``Entry``, in the order the store
/// did things. A save that fails on the store's background queue is reported once it is
/// back on the main actor.
public struct Trace<R: Reducer>: Sendable {
    let record: @MainActor @Sendable (Entry, StoreID) -> Void

    /// A trace that hands every entry to `record`, with the store it came from.
    public init(_ record: @escaping @MainActor @Sendable (_ entry: Entry, _ store: StoreID) -> Void) {
        self.record = record
    }

    /// A trace that reads nothing, for a store too noisy to log.
    public static var ignore: Self {
        Trace { _, _ in }
    }

    /// A trace that hands every entry to each of `traces`, left to right.
    public static func combine(_ traces: Self...) -> Self {
        Trace { entry, store in
            for trace in traces { trace.record(entry, store) }
        }
    }

    /// One thing a store did.
    public enum Entry: Sendable {
        /// The store was created with this state, restored or given.
        case created(R.State)

        /// The reducer ran for an action or an event; `state` is what it left.
        case received(MessageOf<R>, state: R.State)

        /// A ``Tell`` of the reducer's ``Reducer/Requests`` was handed to its handler.
        case performed(any PartialKeyPath<R.Requests> & Sendable, input: (any Hashable & Sendable)?)

        /// An ``Ask`` of the reducer's ``Reducer/Requests`` was handed to its handler.
        case asked(any PartialKeyPath<R.Requests> & Sendable, input: (any Hashable & Sendable)?)

        /// An ``Ask`` ended with this answer. Its event is the next entry.
        case answered(any PartialKeyPath<R.Requests> & Sendable, Answer<any Sendable>)

        /// ``EffectOf/cancel(id:)`` ran; `found` is `false` when nothing was in flight
        /// under `id`, such as an effect that has finished already.
        case cancelled(id: any Hashable & Sendable, found: Bool)

        /// Nothing holds the store any more: its effects and requests are cancelled.
        case released

        /// Something went wrong that the app should look at.
        case problem(Problem)
    }

    /// What went wrong around a store.
    public enum Problem: Sendable {
        /// A `.run` effect threw, has no `catch`, and wasn't cancelled.
        case effectFailed(any Error)

        /// The handler of this operation didn't run: a store it reaches is gone. An ``Ask``
        /// is answered ``Answer/unanswered``.
        case handlerStoreGone(any PartialKeyPath<R.Requests> & Sendable)

        /// The reply to this ``Ask`` was answered or bound after the request had ended.
        /// A reply used after the request was cancelled isn't reported.
        case replyAfterEnd(any PartialKeyPath<R.Requests> & Sendable)

        /// Requests are nested deeper than `limit`, most likely in a cycle between stores:
        /// a handler sends to a store whose reducer performs a request back.
        case requestsTooDeep(limit: Int)

        /// The store's ``Persistence`` failed to load; the store started from its default.
        case loadFailed(any Error)

        /// The store's ``Persistence`` failed to save.
        case saveFailed(any Error)
    }
}

/// Which store an entry of a ``Trace`` came from: its reducer's name, and a number
/// that tells apart stores of one reducer, `MemberDetailReducer#2`.
public struct StoreID: Hashable, Sendable, CustomStringConvertible {
    /// The reducer's type name, without its module: `MemberDetailReducer`.
    public let name: String

    /// 1 for the first store of this reducer in the process, 2 for the next one, and so on.
    public let number: Int

    public var description: String { "\(name)#\(number)" }

    init(name: String, number: Int) {
        self.name = name
        self.number = number
    }

    /// The type name of `reducer` without its module or enclosing types.
    static func name(of reducer: Any.Type) -> String {
        let full = String(describing: reducer)
        return full.split(separator: ".").last.map(String.init) ?? full
    }
}

/// Numbers the stores of each reducer in the order they are created.
@MainActor
enum StoreNumbers {
    private static var last: [ObjectIdentifier: Int] = [:]

    static func next(for reducer: Any.Type) -> StoreID {
        let number = last[ObjectIdentifier(reducer), default: 0] + 1
        last[ObjectIdentifier(reducer)] = number
        return StoreID(name: StoreID.name(of: reducer), number: number)
    }
}

extension Answer {
    /// The answer with its value's type erased, for ``Trace/Entry/answered(_:_:)``.
    var erased: Answer<any Sendable> {
        switch self {
        case let .answered(value): .answered(value)
        case .unanswered: .unanswered
        }
    }
}
