import Foundation
import os
import Testing
@testable import FlowKit

/// Keeps what callers may send (`Action`) apart from what only its own effects send (`Event`).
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
        case onAppear
        case retryTapped
        case twoTapsTapped
        case tapThenStepTapped
    }

    enum Event: Equatable, Sendable {
        case loaded([String])
        case failed(String)
        case step(String)
    }

    struct LoadError: Error {}

    func reduce(into state: inout State, _ message: Message) -> Effect {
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
        case .action(.onAppear):
            return .send(.refreshTapped)
        case .action(.retryTapped):
            return .run { send in
                await send(.refreshTapped)
            }
        case .action(.twoTapsTapped):
            return .merge(.oneStepTapped, .oneStepTapped)
        case .action(.tapThenStepTapped):
            return .merge(.action(.oneStepTapped), .event(.step("two")))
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

/// Asks another store to keep a note through a request, and has events of its own.
struct EventNotingReducer: Reducer {
    struct State: Equatable, Sendable {
        var sent = 0
    }

    enum Action: Equatable, Sendable {
        case noteTapped(String)
    }

    enum Event: Equatable, Sendable {
        case sent
    }

    struct Requests: Sendable {
        var note: Tell<String>
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case let .action(.noteTapped(text)):
            return .combine(.perform(\.note, text), .send(.sent))
        case .event(.sent):
            state.sent += 1
            return .none
        }
    }
}

/// The store that `EventNotingReducer` sends notes to. It has events of its own, so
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

    func reduce(into state: inout State, _ message: Message) -> Effect {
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

/// Declares no `Event`: every message it gets is an action.
struct EventlessReducer: Reducer {
    struct State: Equatable, Sendable {
        var count = 0
    }

    enum Action: Equatable, Sendable {
        case increment
        case pingTapped
        case incrementTwiceTapped
        case incrementLaterTapped
    }

    let pings: OSAllocatedUnfairLock<Int>

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.increment):
            state.count += 1
            return .none
        case .action(.pingTapped):
            return .run { [pings] _ in
                pings.withLock { $0 += 1 }
            }
        case .action(.incrementTwiceTapped):
            return .merge(.increment, .increment)
        case .action(.incrementLaterTapped):
            return .run { send in
                await send(.increment)
            }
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
        #expect(store.inFlight.isEmpty)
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

    // MARK: - Effects that send the reducer's own actions

    @Test func `Effect can send one of the reducer's own actions`() async throws {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.onAppear)
        // The action the effect sent ran before `send` returned.
        #expect(store.state.isLoading)

        try await waitForStateChange(timeout: 5.0) { !store.state.isLoading }
        #expect(store.state.items == ["a", "b"])
    }

    @Test func `Run effect can send one of the reducer's own actions`() async throws {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.retryTapped)

        try await waitForStateChange(timeout: 5.0) { store.state.items == ["a", "b"] }
        #expect(!store.state.isLoading)
    }

    @Test func `Merged actions are delivered in order`() {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.twoTapsTapped)

        #expect(store.state.steps == ["one", "one"])
    }

    @Test func `Merge can mix actions and events`() {
        let store = Store(initial: EventItemsReducer.State(), reducer: EventItemsReducer())

        store.send(.tapThenStepTapped)

        #expect(store.state.steps == ["one", "two"])
    }

    @Test func `Effect that sends an action equals one built from the wrapped action`() {
        var state = EventItemsReducer.State()

        let effect = EventItemsReducer().reduce(into: &state, .action(.onAppear))

        #expect(effect == .send(.refreshTapped))
        #expect(effect == .send(.action(.refreshTapped)))
    }

    // MARK: - Another store

    @Test func `Reducer with events reaches another store through a request`() {
        let notes = Store(initial: EventNotesReducer.State(), reducer: EventNotesReducer())
        let store = Store(initial: EventNotingReducer.State(), reducer: EventNotingReducer(), requests: .init(
            note: .send(to: notes) { .add($0) }
        ))

        store.send(.noteTapped("hello"))

        #expect(notes.state.notes == ["hello"])
        // The other store ran its own event for the note it was sent.
        #expect(notes.state.stored == 1)
        #expect(store.state.sent == 1)
    }

    // MARK: - The reducer on its own

    @Test func `Event can be applied to a reducer directly`() {
        var state = EventItemsReducer.State(isLoading: true)

        let effect = EventItemsReducer().reduce(into: &state, .event(.loaded(["x"])))

        #expect(state.items == ["x"])
        #expect(!state.isLoading)
        #expect(effect == .none)
    }

    // MARK: - Reducers without events

    @Test func `Reducer that declares no Event has none`() {
        #expect(EventlessReducer.Event.self == Never.self)
    }

    @Test func `Reducer without events handles actions`() {
        let store = Store(initial: EventlessReducer.State(), reducer: EventlessReducer(pings: .init(initialState: 0)))

        store.send(.increment)
        store.send(.increment)

        #expect(store.state.count == 2)
    }

    @Test func `Reducer without events can send its own actions from an effect`() async throws {
        let store = Store(initial: EventlessReducer.State(), reducer: EventlessReducer(pings: .init(initialState: 0)))

        store.send(.incrementTwiceTapped)
        #expect(store.state.count == 2)

        store.send(.incrementLaterTapped)
        try await waitForStateChange(timeout: 5.0) { store.state.count == 3 }
    }

    @Test func `Effect of a reducer without events runs and sends nothing back`() async throws {
        let pings = OSAllocatedUnfairLock(initialState: 0)
        let store = Store(initial: EventlessReducer.State(), reducer: EventlessReducer(pings: pings))

        store.send(.pingTapped)

        try await waitForStateChange(timeout: 5.0) { pings.withLock { $0 } == 1 }
        try await waitForStateChange(timeout: 5.0) { store.inFlight.isEmpty }
        #expect(store.state == EventlessReducer.State())
    }
}
