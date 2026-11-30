import Testing
@testable import FlowKit

/// Writes down what the handlers under test did, and in which order.
@MainActor
private final class RequestRecorder {
    var entries: [String] = []

    /// The store whose requests are recorded, read by handlers to see its state.
    weak var store: Store<RequestingReducer>?
}

/// A store that handlers send to.
private struct TargetReducer: Reducer {
    struct State: Equatable, Sendable {
        var count = 0
    }

    enum Action: Sendable {
        case increment
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.increment):
            state.count += 1
            return .none
        }
    }
}

private struct RequestingReducer: Reducer {
    struct State: Equatable, Sendable {
        var count = 0
    }

    enum Action: Sendable {
        case closeTapped
        case stepsTapped
        case secondStep
    }

    struct Requests: Sendable {
        var close: Tell<Void>
        var log: Tell<String>
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.closeTapped):
            state.count += 1
            return .perform(\.close)
        case .action(.stepsTapped):
            return .combine(.perform(\.log, "first"), .send(.secondStep), .perform(\.log, "third"))
        case .action(.secondStep):
            return .perform(\.log, "second")
        }
    }
}

@MainActor
struct RequestsTests {
    fileprivate let recorder = RequestRecorder()

    fileprivate func makeStore(close: Tell<Void>? = nil) -> Store<RequestingReducer> {
        let store = Store(initial: .init(), reducer: RequestingReducer(), requests: .init(
            close: close ?? Tell { [recorder] in
                recorder.entries.append("close at \(recorder.store?.state.count ?? -1)")
            },
            log: Tell { [recorder] in recorder.entries.append($0) }
        ))
        recorder.store = store
        return store
    }

    @Test func `A performed operation reaches its handler once the state is in place`() {
        let store = makeStore()

        store.send(.closeTapped)

        #expect(recorder.entries == ["close at 1"])
    }

    @Test func `Reducing alone performs nothing`() {
        let store = makeStore()

        let result = store.resolve(store.state, .action(.closeTapped))

        #expect(result.effect == .perform(\.close))
        #expect(result.state.count == 1)
        #expect(recorder.entries.isEmpty)
    }

    @Test func `Effects in combine run left to right`() {
        let store = makeStore()

        store.send(.stepsTapped)

        #expect(recorder.entries == ["first", "second", "third"])
    }

    @Test func `Perform effects are equal when the operation and input match`() {
        let close: EffectOf<RequestingReducer> = .perform(\.close)
        let log: EffectOf<RequestingReducer> = .perform(\.log, "first")

        #expect(close == .perform(\.close))
        #expect(log == .perform(\.log, "first"))
    }

    @Test func `A store sent to through Tell.send is held weakly`() {
        var target: Store<TargetReducer>? = Store(initial: .init(), reducer: TargetReducer())
        weak let released = target
        let store = makeStore(close: .send(to: target!, .increment))

        target = nil

        #expect(released == nil)
        store.send(.closeTapped)
        #expect(store.state.count == 1)
    }

    @Test func `A store passed through Tell(using:) is held weakly`() {
        var target: Store<TargetReducer>? = Store(initial: .init(), reducer: TargetReducer())
        weak let released = target
        _ = makeStore(close: Tell(using: target!) { _, target in target.send(.increment) })

        target = nil

        #expect(released == nil)
    }

    @Test func `Tell(using:) with a released store does nothing`() {
        var target: Store<TargetReducer>? = Store(initial: .init(), reducer: TargetReducer())
        let store = makeStore(close: Tell(using: target!) { [recorder] _, target in
            recorder.entries.append("handled")
            target.send(.increment)
        })
        store.send(.closeTapped)
        #expect(target?.state.count == 1)

        target = nil
        store.send(.closeTapped)

        #expect(recorder.entries == ["handled"])
        #expect(store.state.count == 2)
    }

    @Test func `Tell.ignore does nothing`() {
        let store = makeStore(close: .ignore)

        store.send(.closeTapped)

        #expect(store.state.count == 1)
        #expect(recorder.entries.isEmpty)
    }
}
