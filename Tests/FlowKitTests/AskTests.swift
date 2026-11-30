import Testing
@testable import FlowKit

/// Writes down what the handlers under test did, and keeps the replies and pickers they made.
@MainActor
private final class AskRecorder {
    var entries: [String] = []
    var replies: [Reply<Int>] = []
    var pickers: [Store<PickerReducer>] = []

    /// The store that asked, read by `end` to see whether its event came first.
    weak var asker: Store<AskingReducer>?
}

/// The store that answers: a picker on screen that reports the number chosen.
private struct PickerReducer: Reducer {
    struct State: Equatable, Sendable {}

    enum Action: Sendable {
        case chose(Int)
    }

    struct Requests: Sendable {
        var done: Tell<Int>
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case let .action(.chose(number)):
            return .perform(\.done, number)
        }
    }
}

/// A store with nothing to do, for `Ask(using:)`.
private struct LayersReducer: Reducer {
    struct State: Equatable, Sendable {}
    enum Action: Sendable { case noop }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        .none
    }
}

private struct AskingReducer: Reducer {
    struct State: Equatable, Sendable {
        var answers: [Answer<Int>] = []
    }

    enum Action: Equatable, Sendable {
        case pickTapped
        case cancellablePickTapped
        case replacingPickTapped
        case cancelPickTapped
        case doubleTapped(Int)
    }

    enum Event: Equatable, Sendable {
        case picked(Answer<Int>)
    }

    struct Requests: Sendable {
        var pick: Ask<Void, Int>
        var double: Ask<Int, Int> = .decline
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.pickTapped):
            return .ask(\.pick) { .picked($0) }
        case .action(.cancellablePickTapped):
            return .ask(\.pick) { .picked($0) }.cancellable(id: "pick")
        case .action(.replacingPickTapped):
            return .ask(\.pick) { .picked($0) }.cancellable(id: "pick", cancelInFlight: true)
        case .action(.cancelPickTapped):
            return .cancel(id: "pick")
        case let .action(.doubleTapped(number)):
            return .ask(\.double, number) { .picked($0) }
        case let .event(.picked(answer)):
            state.answers.append(answer)
            return .none
        }
    }
}

@MainActor
struct AskTests {
    fileprivate let recorder = AskRecorder()

    fileprivate func makeStore(pick: Ask<Void, Int>) -> Store<AskingReducer> {
        let store = Store(initial: .init(), reducer: AskingReducer(), requests: .init(pick: pick))
        recorder.asker = store
        return store
    }

    /// A handler that keeps the reply, to answer it later.
    fileprivate var keepingReply: Ask<Void, Int> {
        Ask { [recorder] _, reply in recorder.replies.append(reply) }
    }

    /// A handler that shows a picker bound to the reply, which the recorder holds.
    fileprivate var showingPicker: Ask<Void, Int> {
        Ask { [recorder] _, reply in
            let picker = Store(initial: .init(), reducer: PickerReducer(), requests: .init(done: reply.tell))
            recorder.pickers.append(picker)
            recorder.replies.append(reply)
            reply.bind(
                to: picker,
                start: { _ in recorder.entries.append("start") },
                end: { _ in recorder.entries.append("end after \(recorder.asker?.state.answers ?? [])") }
            )
        }
    }

    // MARK: - Answers

    @Test func `An answer reaches the reducer as its event`() {
        let store = makeStore(pick: keepingReply)
        store.send(.pickTapped)
        #expect(store.state.answers.isEmpty)

        recorder.replies[0].answer(7)

        #expect(store.state.answers == [.answered(7)])
        #expect(store.openAsks.isEmpty)
    }

    @Test func `Only the first answer counts`() {
        let store = makeStore(pick: keepingReply)
        store.send(.pickTapped)

        recorder.replies[0].answer(1)
        recorder.replies[0].answer(2)
        recorder.replies[0].decline()

        #expect(store.state.answers == [.answered(1)])
    }

    @Test func `Declining gives unanswered`() {
        let store = makeStore(pick: keepingReply)
        store.send(.pickTapped)

        recorder.replies[0].decline()

        #expect(store.state.answers == [.unanswered])
    }

    // MARK: - Unanswered

    @Test func `Closing the bound store gives unanswered`() {
        let store = makeStore(pick: showingPicker)
        store.send(.pickTapped)

        recorder.pickers[0].close()

        #expect(store.state.answers == [.unanswered])
        #expect(recorder.entries == ["start"])
    }

    @Test func `Releasing the bound store gives unanswered`() {
        let store = makeStore(pick: showingPicker)
        store.send(.pickTapped)
        recorder.replies.removeAll()

        recorder.pickers.removeAll()

        #expect(store.state.answers == [.unanswered])
    }

    @Test func `A reply nobody holds gives unanswered`() {
        let store = makeStore(pick: Ask { _, _ in })

        store.send(.pickTapped)

        #expect(store.state.answers == [.unanswered])
        #expect(store.openAsks.isEmpty)
    }

    @Test func `Ask(using:) with a released store gives unanswered`() {
        var layers: Store<LayersReducer>? = Store(initial: .init(), reducer: LayersReducer())
        let store = makeStore(pick: Ask(using: layers!) { [recorder] _, reply, _ in
            recorder.entries.append("handled")
            reply.answer(1)
        })

        layers = nil
        store.send(.pickTapped)

        #expect(store.state.answers == [.unanswered])
        #expect(recorder.entries.isEmpty)
    }

    // MARK: - Binding

    @Test func `Binding runs start at once`() {
        let store = makeStore(pick: showingPicker)

        store.send(.pickTapped)

        #expect(recorder.entries == ["start"])
        #expect(store.state.answers.isEmpty)
    }

    @Test func `An answer runs end once, after the event reaches the asker`() {
        let store = makeStore(pick: showingPicker)
        store.send(.pickTapped)

        recorder.pickers[0].send(.chose(3))
        recorder.pickers[0].send(.chose(4))
        recorder.pickers[0].close()

        #expect(store.state.answers == [.answered(3)])
        #expect(recorder.entries == ["start", "end after [FlowKit.Answer<Swift.Int>.answered(3)]"])
    }

    @Test func `A bound store released before answering does not run end`() {
        let store = makeStore(pick: showingPicker)
        store.send(.pickTapped)
        let reply = recorder.replies.removeFirst()

        recorder.pickers.removeAll()
        reply.answer(5)

        #expect(store.state.answers == [.unanswered])
        #expect(recorder.entries == ["start"])
    }

    // MARK: - Cancellation

    @Test func `Closing the asking store runs end and drops a late answer`() {
        let store = makeStore(pick: showingPicker)
        store.send(.pickTapped)

        store.close()
        recorder.pickers[0].send(.chose(5))

        #expect(recorder.entries == ["start", "end after []"])
        #expect(store.state.answers.isEmpty)
        #expect(store.openAsks.isEmpty)
    }

    @Test func `Releasing the asking store runs onCancel when nothing is bound`() {
        var store: Store<AskingReducer>? = makeStore(pick: Ask { [recorder] _, reply in
            recorder.replies.append(reply)
            reply.onCancel { recorder.entries.append("cancelled") }
        })
        store?.send(.pickTapped)
        #expect(recorder.entries.isEmpty)

        store = nil

        #expect(recorder.asker == nil)
        #expect(recorder.entries == ["cancelled"])
    }

    @Test func `Cancelling an ask by id runs end and drops a late answer`() {
        let store = makeStore(pick: showingPicker)
        store.send(.cancellablePickTapped)

        store.send(.cancelPickTapped)
        recorder.pickers[0].send(.chose(5))

        #expect(recorder.entries == ["start", "end after []"])
        #expect(store.state.answers.isEmpty)
        #expect(store.openAsks.isEmpty)
    }

    @Test func `cancelInFlight cancels the unfinished ask before the new one starts`() {
        let store = makeStore(pick: Ask { [recorder] _, reply in
            let number = recorder.replies.count + 1
            recorder.entries.append("start \(number)")
            reply.onCancel { recorder.entries.append("cancel \(number)") }
            recorder.replies.append(reply)
        })

        store.send(.replacingPickTapped)
        store.send(.replacingPickTapped)
        recorder.replies[0].answer(1)
        recorder.replies[1].answer(2)

        #expect(recorder.entries == ["start 1", "cancel 1", "start 2"])
        #expect(store.state.answers == [.answered(2)])
    }

    // MARK: - Answers given at once

    @Test func `An answer given at once is delivered at once`() {
        let store = makeStore(pick: Ask { _, reply in reply.answer(4) })

        store.send(.pickTapped)

        #expect(store.state.answers == [.answered(4)])
        #expect(store.openAsks.isEmpty)
    }

    @Test func `Ask.answer answers at once and Ask.decline gives unanswered at once`() {
        let answering = makeStore(pick: .answer(9))
        let declining = makeStore(pick: .decline)

        answering.send(.pickTapped)
        declining.send(.pickTapped)

        #expect(answering.state.answers == [.answered(9)])
        #expect(declining.state.answers == [.unanswered])
    }

    // MARK: - Testing a reducer

    @Test func `event(answering:) shows which event an answer becomes`() {
        let reducer = AskingReducer()
        var state = AskingReducer.State()

        let pick = reducer.reduce(into: &state, .action(.pickTapped))
        let double = reducer.reduce(into: &state, .action(.doubleTapped(2)))
        let combined: EffectOf<AskingReducer> = .combine(.cancel(id: "x"), pick)

        #expect(pick.event(answering: Answer<Int>.answered(3)) == .picked(.answered(3)))
        #expect(pick.event(answering: Answer<Int>.unanswered) == .picked(.unanswered))
        #expect(pick.event(answering: Answer<String>.answered("3")) == nil)
        #expect(double == .ask(\.double, 2) { .picked($0) })
        #expect(combined.event(answering: Answer<Int>.answered(1)) == .picked(.answered(1)))
        #expect(EffectOf<AskingReducer>.none.event(answering: Answer<Int>.answered(1)) == nil)
    }
}
