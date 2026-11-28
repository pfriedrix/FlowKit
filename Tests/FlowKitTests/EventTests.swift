import Foundation
import os
import Testing
@testable import FlowKit

@MainActor
extension StoreValues {
    @Inject var eventNotesStore: Store<EventNotesReducer> = Store(initial: EventNotesReducer.State(), reducer: EventNotesReducer())
}

/// Keeps what callers may send (`Action`) apart from what its own effects report (`Event`).
struct EventItemsReducer: Reducer {
    struct State: Equatable, Sendable {
        var items: [String] = []
        var isLoading = false
        var failure: String?
        var steps: [String] = []
    }

    enum Action: Equatable, Sendable {
        case refreshTapped
        case failingRefreshTapped
        case slowRefreshTapped
        case cancelRefreshTapped
        case oneStepTapped
        case threeStepsTapped
        case noteTapped(String)
    }

    enum Event: Equatable, Sendable {
        case loaded([String])
        case failed(String)
        case step(String)
    }

    struct LoadError: Error {}

    func reduce(into state: inout State, _ message: Message) -> Effect<Event> {
        switch message {
        case .action(.refreshTapped):
            state.isLoading = true
            return .run { send in
                await send(.loaded(["a", "b"]))
            }
        case .action(.failingRefreshTapped):
            state.isLoading = true
            return .run { _ in
                throw LoadError()
            } catch: { _, send in
                await send(.failed("load failed"))
            }
        case .action(.slowRefreshTapped):
            state.isLoading = true
            return .run { send in
                try await Task.sleep(nanoseconds: 50_000_000)
                await send(.loaded(["late"]))
            }
            .cancellable(id: "refresh")
        case .action(.cancelRefreshTapped):
            state.isLoading = false
            return .cancel(id: "refresh")
        case .action(.oneStepTapped):
            return .send(.step("one"))
        case .action(.threeStepsTapped):
            return .merge(.step("one"), .step("two"), .step("three"))
        case let .action(.noteTapped(text)):
            return .send(\.eventNotesStore, action: .add(text))
        case let .event(.loaded(items)):
            state.isLoading = false
            state.items = items
            return .none
        case let .event(.failed(reason)):
            state.isLoading = false
            state.failure = reason
            return .none
        case let .event(.step(name)):
            state.steps.append(name)
            return .none
        }
    }
}

/// The store that `EventItemsReducer` sends notes to. It has events of its own, so
/// another store can reach it only through its `Action`.
struct EventNotesReducer: Reducer {
    struct State: Equatable, Sendable {
        var notes: [String] = []
        var stored = 0
    }

    enum Action: Equatable, Sendable {
        case add(String)
        case reset
    }

    enum Event: Equatable, Sendable {
        case stored
    }

    func reduce(into state: inout State, _ message: Message) -> Effect<Event> {
        switch message {
        case let .action(.add(text)):
            state.notes.append(text)
            return .send(.stored)
        case .action(.reset):
            state = .init()
            return .none
        case .event(.stored):
            state.stored += 1
            return .none
        }
    }
}

/// A reducer written the way every reducer was before `Event` existed: one list, and
/// its effect sends an action from that list.
struct SingleListReducer: Reducer {
    struct State: Equatable, Sendable {
        var items: [String] = []
        var isLoading = false
    }

    enum Action: Equatable, Sendable {
        case refreshTapped
        case loaded([String])
    }

    func reduce(into state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case .refreshTapped:
            state.isLoading = true
            return .run { send in
                await send(.loaded(["a", "b"]))
            }
        case let .loaded(items):
            state.isLoading = false
            state.items = items
            return .none
        }
    }
}

@MainActor
struct EventTests {

    // MARK: - Through the store

    @Test func `Result of a run effect reaches the reducer as an event`() async throws {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.refreshTapped)
        #expect(store.state.isLoading)

        try await waitForStateChange(timeout: 5.0) { !store.state.isLoading }
        #expect(store.state.items == ["a", "b"])
    }

    @Test func `Catch handler of a run effect sends an event`() async throws {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.failingRefreshTapped)

        try await waitForStateChange(timeout: 5.0) { !store.state.isLoading }
        #expect(store.state.failure == "load failed")
        #expect(store.state.items == [])
    }

    @Test func `Sent event is delivered before send returns`() {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.oneStepTapped)

        #expect(store.state.steps == ["one"])
    }

    @Test func `Merged events are delivered in order`() {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.threeStepsTapped)

        #expect(store.state.steps == ["one", "two", "three"])
    }

    @Test func `Cancelled effect delivers no event`() async throws {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.slowRefreshTapped)
        store.send(.cancelRefreshTapped)

        // Longer than the effect sleeps, so a send that wasn't cancelled would have landed.
        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(store.state.items == [], "A cancelled effect must not deliver its event")
        #expect(store.tasks.isEmpty)
    }

    @Test func `State is saved after an event as well as after an action`() {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())
        let saved = OSAllocatedUnfairLock(initialState: [[String]]())
        store.willSave = { state in
            saved.withLock { $0.append(state.steps) }
        }

        store.send(.oneStepTapped)

        // Once for the action, which changed nothing, and once for the event it sent.
        #expect(saved.withLock { $0 } == [[], ["one"]])
    }

    // MARK: - Another store

    @Test func `Reducer with events reaches another store through its actions`() {
        let notes = StoreValues.current(\.eventNotesStore)
        notes.send(.reset)
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.noteTapped("hello"))

        #expect(notes.state.notes == ["hello"])
        // The other store ran its own event for the note it was sent.
        #expect(notes.state.stored == 1)
    }

    // MARK: - The reducer on its own

    @Test func `Event can be applied to a reducer directly`() {
        var state = EventItemsReducer.State(isLoading: true)

        let effect = EventItemsReducer().reduce(into: &state, .event(.loaded(["x"])))

        #expect(state.items == ["x"])
        #expect(!state.isLoading)
        #expect(effect == .none)
    }

    @Test func `Reducer with events still takes an action through the action form`() {
        let reducer = EventItemsReducer()
        var viaAction = EventItemsReducer.State()
        var viaMessage = EventItemsReducer.State()

        let actionEffect = reducer.reduce(into: &viaAction, action: .threeStepsTapped)
        let messageEffect = reducer.reduce(into: &viaMessage, .action(.threeStepsTapped))

        #expect(actionEffect == messageEffect)
        #expect(actionEffect == .merge(.step("one"), .step("two"), .step("three")))
        #expect(viaAction == viaMessage)
    }

    // MARK: - Reducers without events

    @Test func `Reducer without events keeps one list for callers and effects`() async throws {
        let store = Store(initial: SingleListReducer.State(), reducer: SingleListReducer())

        store.send(.refreshTapped)
        try await waitForStateChange(timeout: 5.0) { !store.state.isLoading }
        #expect(store.state.items == ["a", "b"])

        // With one list, a caller can still send what the effect sends.
        store.send(.loaded(["c"]))
        #expect(store.state.items == ["c"])
    }

    @Test func `Reducer without events handles either kind of message as an action`() {
        let reducer = SingleListReducer()
        var asAction = SingleListReducer.State()
        var asEvent = SingleListReducer.State()

        let actionEffect = reducer.reduce(into: &asAction, .action(.loaded(["x"])))
        let eventEffect = reducer.reduce(into: &asEvent, .event(.loaded(["x"])))

        #expect(asAction.items == ["x"])
        #expect(asAction == asEvent)
        #expect(actionEffect == .none)
        #expect(eventEffect == .none)
    }
}
