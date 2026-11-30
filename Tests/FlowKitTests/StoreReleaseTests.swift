import Foundation
import os
import Testing
@testable import FlowKit

/// Counts what became of the effects a store under test started.
final class ReleaseProbe: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (started: 0, cancelled: 0, finished: 0, delivered: 0))

    var started: Int { counts.withLock { $0.started } }
    var cancelled: Int { counts.withLock { $0.cancelled } }
    var finished: Int { counts.withLock { $0.finished } }
    var delivered: Int { counts.withLock { $0.delivered } }

    func markStarted() { counts.withLock { $0.started += 1 } }
    func markCancelled() { counts.withLock { $0.cancelled += 1 } }
    func markFinished() { counts.withLock { $0.finished += 1 } }
    func markDelivered() { counts.withLock { $0.delivered += 1 } }
}

struct ReleasableReducer: Reducer {
    let probe: ReleaseProbe

    struct State: Equatable, Sendable {
        var count = 0
        var loaded: [String] = []
    }

    enum Action: Sendable {
        case increment
        case loadTapped
        case detachedLoadTapped
        case sendNowTapped
    }

    enum Event: Sendable {
        case loaded(String)
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.increment):
            state.count += 1
            return .none
        case .action(.loadTapped):
            // Observes cancellation: stops as soon as the store cancels it.
            return .run { [probe] send in
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    probe.markCancelled()
                    return
                }
                await send(.loaded("late"))
            }
        case .action(.detachedLoadTapped):
            // Hands its work to a task the store can't cancel, which reports back anyway.
            return .run { [probe] send in
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(50))
                    await send(.loaded("detached"))
                    probe.markFinished()
                }
            }
        case .action(.sendNowTapped):
            return .run { [probe] send in
                probe.markStarted()
                await send(.loaded("now"))
                probe.markFinished()
            }
        case let .event(.loaded(value)):
            probe.markDelivered()
            state.loaded.append(value)
            return .none
        }
    }
}

@MainActor
struct StoreReleaseTests {
    let probe = ReleaseProbe()

    func makeStore() -> Store<ReleasableReducer> {
        Store(initial: .init(), reducer: ReleasableReducer(probe: probe))
    }

    @Test func `A held store takes what a detached effect sends`() async throws {
        let store = makeStore()
        store.send(.detachedLoadTapped)

        try await waitForStateChange(timeout: 2) { store.state.loaded == ["detached"] }
    }

    @Test func `An effect that outlives its store doesn't keep it alive`() async throws {
        var store: Store<ReleasableReducer>? = makeStore()
        weak let released = store
        store?.send(.detachedLoadTapped)

        store = nil

        #expect(released == nil)
        try await waitForStateChange(timeout: 2) { probe.finished == 1 }
    }

    @Test func `A send waiting for MainActor doesn't reach a store released meanwhile`() async throws {
        var store: Store<ReleasableReducer>? = makeStore()
        weak let released = store
        store?.send(.sendNowTapped)
        // Hold MainActor until the effect has sent and waits for it.
        while probe.started == 0 {}
        usleep(20_000)

        store = nil

        #expect(released == nil)
        try await waitForStateChange(timeout: 2) { probe.finished == 1 }
        #expect(probe.delivered == 0)
    }

    @Test func `A store that nothing holds any more cancels its in-flight effect`() async throws {
        var store: Store<ReleasableReducer>? = makeStore()
        store?.send(.loadTapped)
        #expect(probe.cancelled == 0)

        store = nil

        try await waitForStateChange(timeout: 2) { probe.cancelled == 1 }
    }
}
