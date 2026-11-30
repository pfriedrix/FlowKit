import os
import Testing
@testable import FlowKit

/// Writes down what a store's trace got, as entries and as short labels to compare.
@MainActor
private final class TraceRecorder<R: Reducer> {
    private(set) var entries: [Trace<R>.Entry] = []
    private(set) var stores: [StoreID] = []

    var trace: Trace<R> {
        Trace { [self] entry, store in
            entries.append(entry)
            stores.append(store)
        }
    }

    var labels: [String] { entries.map(Self.label) }

    var problems: [String] { labels.filter { $0.hasPrefix("problem") } }

    /// The errors of `.run` effects that failed, by type name.
    var failures: [String] {
        entries.compactMap { entry in
            guard case let .problem(.effectFailed(error)) = entry else { return nil }
            return "\(type(of: error))"
        }
    }

    static func label(_ entry: Trace<R>.Entry) -> String {
        switch entry {
        case .created:
            "created"
        case let .received(.action(action), _):
            "action \(action)"
        case let .received(.event(event), _):
            "event \(event)"
        case let .performed(operation, input):
            "perform \(OSTrace<R>.name(of: operation))" + (input.map { "(\($0))" } ?? "")
        case let .asked(operation, input):
            "ask \(OSTrace<R>.name(of: operation))" + (input.map { "(\($0))" } ?? "")
        case let .answered(operation, answer):
            "answer \(OSTrace<R>.name(of: operation)): \(answer)"
        case let .cancelled(id, found):
            "cancel \(id) " + (found ? "found" : "missed")
        case .released:
            "released"
        case let .problem(problem):
            switch problem {
            case .effectFailed: "problem effectFailed"
            case let .handlerStoreGone(operation): "problem handlerStoreGone \(OSTrace<R>.name(of: operation))"
            case let .replyAfterEnd(operation): "problem replyAfterEnd \(OSTrace<R>.name(of: operation))"
            case let .requestsTooDeep(limit): "problem requestsTooDeep \(limit)"
            case .loadFailed: "problem loadFailed"
            case .saveFailed: "problem saveFailed"
            }
        }
    }
}

/// Raised by an effect when it has finished, so a test knows it is over.
private final class Flag: Sendable {
    private let raised = OSAllocatedUnfairLock(initialState: false)
    func raise() { raised.withLock { $0 = true } }
    var isRaised: Bool { raised.withLock { $0 } }
}

/// Keeps what a handler made, for the test to use later.
@MainActor
private final class Holder {
    var reply: Reply<Int>?
    weak var store: Store<TracedReducer>?
}

private struct Failure: Error {}
private struct ControlFailure: Error {}

private struct TracedReducer: Reducer {
    struct State: Equatable, Sendable {
        var count = 0
        var answers: [Answer<Int>] = []
    }

    enum Action: Equatable, Sendable {
        case increment
        case load
        case close
        case remove(Int)
        case pick
        case pickCancellable
        case cancelPick
        case fail
        case failControl
        case failCaught
        case failAfterCancel
        case startLong
        case replaceLong
        case cancelLong
        case nest(Int)
    }

    enum Event: Equatable, Sendable {
        case loaded(Int)
        case picked(Answer<Int>)
        case caught
    }

    struct Requests: Sendable {
        var close: Tell<Void> = .ignore
        var remove: Tell<Int> = .ignore
        var pick: Ask<Void, Int> = .decline
        var nest: Tell<Int> = .ignore
    }

    var finished = Flag()

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.increment):
            state.count += 1
            return .none
        case .action(.load):
            return .run { send in await send(.loaded(7)) }
        case .action(.close):
            return .perform(\.close)
        case let .action(.remove(id)):
            return .perform(\.remove, id)
        case .action(.pick):
            return .ask(\.pick) { .picked($0) }
        case .action(.pickCancellable):
            return .ask(\.pick) { .picked($0) }.cancellable(id: "pick")
        case .action(.cancelPick):
            return .cancel(id: "pick")
        case .action(.fail):
            return .run { _ in throw Failure() }
        case .action(.failControl):
            return .run { _ in throw ControlFailure() }
        case .action(.failCaught):
            return .run(operation: { _ in throw Failure() }, catch: { _, send in await send(.caught) })
        case .action(.failAfterCancel):
            let finished = finished
            return .run { _ in
                defer { finished.raise() }
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    throw Failure()
                }
            }.cancellable(id: "long")
        case .action(.startLong):
            return .run { _ in try await Task.sleep(for: .seconds(10)) }.cancellable(id: "long")
        case .action(.replaceLong):
            return .run { _ in try await Task.sleep(for: .seconds(10)) }.cancellable(id: "long", cancelInFlight: true)
        case .action(.cancelLong):
            return .cancel(id: "long")
        case let .action(.nest(depth)):
            return depth > 0 ? .perform(\.nest, depth - 1) : .none
        case let .event(.loaded(count)):
            state.count = count
            return .none
        case let .event(.picked(answer)):
            state.answers.append(answer)
            return .none
        case .event(.caught):
            return .none
        }
    }
}

/// A store with nothing to do, for handlers that reach another store.
private struct OtherReducer: Reducer {
    struct State: Equatable, Sendable {}
    enum Action: Sendable { case noop }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        .none
    }
}

/// A persistence that fails where it is told to.
private struct FailingPersistence: Persistence {
    var loadFails = false
    var saveFails = false

    func load() throws -> TracedReducer.State? {
        if loadFails { throw Failure() }
        return nil
    }

    func save(_ state: TracedReducer.State) throws {
        if saveFails { throw Failure() }
    }
}

@MainActor
struct TraceTests {
    private let recorder = TraceRecorder<TracedReducer>()

    private func makeStore(_ requests: TracedReducer.Requests = .init()) -> Store<TracedReducer> {
        Store(initial: .init(), reducer: TracedReducer(), requests: requests, trace: recorder.trace)
    }

    // MARK: - What a store did

    @Test func `An action is traced with the state it left`() throws {
        let store = makeStore()

        store.send(.increment)

        #expect(recorder.labels == ["created", "action increment"])
        guard case let .received(_, state) = try #require(recorder.entries.last) else {
            Issue.record("expected .received")
            return
        }
        #expect(state.count == 1)
    }

    @Test func `An event from an effect is traced as an event`() async throws {
        let store = makeStore()

        store.send(.load)
        try await waitForStateChange(timeout: 5.0) { store.state.count == 7 }

        #expect(recorder.labels == ["created", "action load", "event loaded(7)"])
    }

    @Test func `A performed request is traced with its operation and input`() throws {
        let store = makeStore()

        store.send(.close)
        store.send(.remove(42))

        #expect(recorder.labels == ["created", "action close", "perform close", "action remove(42)", "perform remove(42)"])
        guard case let .performed(operation, input) = try #require(recorder.entries.last) else {
            Issue.record("expected .performed")
            return
        }
        #expect(operation == \TracedReducer.Requests.remove)
        #expect(input as? Int == 42)
    }

    @Test func `An answer is traced before its event`() {
        let store = makeStore(.init(pick: .answer(7)))

        store.send(.pick)

        #expect(recorder.labels == [
            "created", "action pick", "ask pick", "answer pick: answered(7)", "event picked(FlowKit.Answer<Swift.Int>.answered(7))",
        ])
    }

    // MARK: - Effects that fail

    @Test func `A run that throws without catch is reported`() async throws {
        let store = makeStore()

        store.send(.fail)
        try await waitForStateChange(timeout: 5.0) { !recorder.problems.isEmpty }

        #expect(recorder.problems == ["problem effectFailed"])
        _ = store
    }

    @Test func `A run whose catch handles the error isn't reported`() async throws {
        let store = makeStore()

        store.send(.failCaught)
        try await waitForStateChange(timeout: 5.0) { recorder.labels.contains("event caught") }

        #expect(recorder.problems.isEmpty)
    }

    @Test func `A cancelled run that throws isn't reported`() async throws {
        let reducer = TracedReducer()
        let store = Store(initial: .init(), reducer: reducer, requests: .init(), trace: recorder.trace)

        store.send(.failAfterCancel)
        store.send(.cancelLong)
        try await waitForStateChange(timeout: 5.0) { reducer.finished.isRaised }
        // A run that fails afterwards is reported, so a report from the cancelled one
        // would have come by then.
        store.send(.failControl)
        try await waitForStateChange(timeout: 5.0) { recorder.failures.contains("ControlFailure") }

        #expect(recorder.failures == ["ControlFailure"])
    }

    // MARK: - Requests that go wrong

    @Test func `A tell whose store is gone is reported`() {
        var other: Store<OtherReducer>? = Store(initial: .init(), reducer: OtherReducer(), trace: .ignore)
        let store = makeStore(.init(
            close: Tell(using: other!) { _, other in other.send(.noop) },
            remove: .send(to: other!) { _ in .noop }
        ))
        other = nil

        store.send(.close)
        store.send(.remove(1))

        #expect(recorder.labels == [
            "created",
            "action close", "perform close", "problem handlerStoreGone close",
            "action remove(1)", "perform remove(1)", "problem handlerStoreGone remove",
        ])
    }

    @Test func `An ask whose store is gone is reported before its answer`() {
        var other: Store<OtherReducer>? = Store(initial: .init(), reducer: OtherReducer(), trace: .ignore)
        let store = makeStore(.init(pick: Ask(using: other!) { _, reply, _ in reply.answer(1) }))
        other = nil

        store.send(.pick)

        #expect(recorder.labels == [
            "created", "action pick", "ask pick", "problem handlerStoreGone pick",
            "answer pick: unanswered", "event picked(FlowKit.Answer<Swift.Int>.unanswered)",
        ])
    }

    @Test func `A second answer is reported`() {
        let store = makeStore(.init(pick: Ask { _, reply in
            reply.answer(1)
            reply.answer(2)
        }))

        store.send(.pick)

        #expect(recorder.labels == [
            "created", "action pick", "ask pick", "answer pick: answered(1)", "event picked(FlowKit.Answer<Swift.Int>.answered(1))",
            "problem replyAfterEnd pick",
        ])
    }

    @Test func `A reply bound after its answer is reported`() {
        let picker = Store(initial: .init(), reducer: OtherReducer(), trace: .ignore)
        let store = makeStore(.init(pick: Ask { _, reply in
            reply.answer(1)
            reply.bind(to: picker, start: { _ in }, end: { _ in })
        }))

        store.send(.pick)

        #expect(recorder.problems == ["problem replyAfterEnd pick"])
    }

    @Test func `An answer after the request was cancelled isn't reported`() {
        let holder = Holder()
        let store = makeStore(.init(pick: Ask { _, reply in holder.reply = reply }))

        store.send(.pickCancellable)
        store.send(.cancelPick)
        holder.reply?.answer(3)

        #expect(recorder.labels == ["created", "action pickCancellable", "ask pick", "action cancelPick", "cancel pick found"])
    }

    @Test func `Requests nested too deep are reported once`() {
        let holder = Holder()
        let store = makeStore(.init(nest: Tell { depth in holder.store?.send(.nest(depth)) }))
        holder.store = store

        store.send(.nest(RequestNesting.limit + 5))

        #expect(recorder.problems == ["problem requestsTooDeep \(RequestNesting.limit)"])
    }

    // MARK: - Cancellation

    @Test func `A cancel that finds nothing is traced as missed`() {
        let store = makeStore()

        store.send(.cancelLong)

        #expect(recorder.labels == ["created", "action cancelLong", "cancel long missed"])
    }

    @Test func `A cancel in flight with nothing in flight isn't traced`() {
        let store = makeStore()

        store.send(.replaceLong)
        store.send(.replaceLong)
        store.send(.cancelLong)

        #expect(recorder.labels == ["created", "action replaceLong", "action replaceLong", "action cancelLong", "cancel long found"])
    }

    // MARK: - The store itself

    @Test func `A released store is traced as released last`() async throws {
        var store: Store<TracedReducer>? = makeStore()
        store?.send(.startLong)

        store = nil
        try await waitForStateChange(timeout: 5.0) { recorder.labels.last == "released" }

        #expect(recorder.labels == ["created", "action startLong", "released"])
    }

    @Test func `Stores of one reducer are told apart by their number`() throws {
        let first = makeStore()
        let second = makeStore()

        let ids = Set(recorder.stores)
        #expect(ids.count == 2)
        let id = try #require(ids.first)
        #expect(id.name == "TracedReducer")
        #expect(id.description == "TracedReducer#\(id.number)")
        _ = (first, second)
    }

    // MARK: - Persistence

    @Test func `A load that fails is reported and the store starts from its default`() {
        let store = Store(
            reducer: TracedReducer(),
            default: .init(count: 5),
            persistence: FailingPersistence(loadFails: true),
            requests: .init(),
            trace: recorder.trace
        )

        #expect(store.state.count == 5)
        #expect(recorder.labels == ["created", "problem loadFailed"])
    }

    @Test func `A save that fails is reported, on init and after an action`() async throws {
        let store = Store(
            reducer: TracedReducer(),
            default: .init(),
            persistence: FailingPersistence(saveFails: true),
            requests: .init(),
            trace: recorder.trace
        )
        #expect(recorder.problems == ["problem saveFailed"])

        store.send(.increment)
        try await waitForStateChange(timeout: 5.0) { recorder.problems.count == 2 }

        #expect(recorder.problems == ["problem saveFailed", "problem saveFailed"])
    }

    // MARK: - Traces

    @Test func `A combined trace hands every entry to each trace`() {
        let second = TraceRecorder<TracedReducer>()
        let store = Store(
            initial: .init(),
            reducer: TracedReducer(),
            requests: .init(),
            trace: .combine(.ignore, recorder.trace, second.trace)
        )

        store.send(.increment)

        #expect(recorder.labels == ["created", "action increment"])
        #expect(second.labels == recorder.labels)
    }

    @Test func `The system log trace splits a case name from its payload`() {
        #expect(OSTrace<TracedReducer>.split("remove(42)") == ("remove", "(42)"))
        #expect(OSTrace<TracedReducer>.split("picked(answered(7))") == ("picked", "(answered(7))"))
        #expect(OSTrace<TracedReducer>.split("increment") == ("increment", ""))
        #expect(OSTrace<TracedReducer>.name(of: \TracedReducer.Requests.close) == "close")
    }

    /// Writes every kind of entry to the system log, private and public. What it wrote
    /// is read with `log show --info --debug --predicate 'subsystem == "flow-kit"'`.
    @Test func `The system log trace writes every kind of entry`() async throws {
        for trace in [Trace<TracedReducer>.os, .os(payloads: .public)] {
            let store = Store(initial: .init(), reducer: TracedReducer(), requests: .init(pick: .answer(7)), trace: trace)
            store.send(.remove(42))
            store.send(.pick)
            store.send(.cancelLong)
            store.send(.fail)
            store.send(.load)
            try await waitForStateChange(timeout: 5.0) { store.state.count == 7 }
        }
    }
}
