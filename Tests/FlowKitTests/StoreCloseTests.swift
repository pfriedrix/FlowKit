import Foundation
import os
import Testing
@testable import FlowKit

/// Counts what became of the effects a store under test started.
final class CloseProbe: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (cancelled: 0, finished: 0))

    var cancelled: Int { counts.withLock { $0.cancelled } }
    var finished: Int { counts.withLock { $0.finished } }

    func markCancelled() { counts.withLock { $0.cancelled += 1 } }
    func markFinished() { counts.withLock { $0.finished += 1 } }
}

struct ClosableReducer: Reducer {
    let probe: CloseProbe

    struct State: Equatable, Sendable {
        var count = 0
        var loaded: [String] = []
    }

    enum Action: Sendable {
        case increment
        case loadTapped
        case detachedLoadTapped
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
        case let .event(.loaded(value)):
            state.loaded.append(value)
            return .none
        }
    }
}

@MainActor
struct StoreCloseTests {
    let probe = CloseProbe()

    func makeStore() -> Store<ClosableReducer> {
        Store(initial: .init(), reducer: ClosableReducer(probe: probe))
    }

    @Test func `Closing a store cancels its in-flight effect`() async throws {
        let store = makeStore()
        store.send(.loadTapped)
        #expect(!store.isClosed)
        #expect(store.tasks.count == 1)

        store.close()

        #expect(store.isClosed)
        #expect(store.tasks.isEmpty)
        try await waitForStateChange(timeout: 2) { probe.cancelled == 1 }
        #expect(store.state.loaded == [])
    }

    @Test func `A closed store ignores actions`() {
        let store = makeStore()
        store.send(.increment)
        #expect(store.state.count == 1)

        store.close()
        store.send(.increment)

        #expect(store.state.count == 1)
    }

    @Test func `A closed store ignores what its effects send`() async throws {
        let store = makeStore()
        store.send(.detachedLoadTapped)

        store.close()
        try await waitForStateChange(timeout: 2) { probe.finished == 1 }

        #expect(store.state.loaded == [])
    }

    @Test func `An open store takes what the same effect sends`() async throws {
        let store = makeStore()
        store.send(.detachedLoadTapped)

        try await waitForStateChange(timeout: 2) { store.state.loaded == ["detached"] }
    }

    @Test func `Closing a closed store does nothing`() {
        let store = makeStore()
        store.send(.loadTapped)

        store.close()
        store.close()

        #expect(store.isClosed)
        #expect(store.tasks.isEmpty)
    }

    @Test func `A store that nothing holds any more cancels its in-flight effect`() async throws {
        var store: Store<ClosableReducer>? = makeStore()
        store?.send(.loadTapped)
        #expect(probe.cancelled == 0)

        store = nil

        try await waitForStateChange(timeout: 2) { probe.cancelled == 1 }
    }
}
