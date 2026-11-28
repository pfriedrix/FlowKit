import Testing
@testable import FlowKit

@MainActor
struct StorageTests {

    struct MockReducer: Reducer {
        struct State: Equatable {
            var value: Int
        }

        enum Action {
            case increment
            case decrement
        }

        func reduce(into state: inout State, _ message: Message) -> Effect<Message> {
            switch message {
            case .action(.increment):
                state.value += 1
            case .action(.decrement):
                state.value -= 1
            }
            return .none
        }
    }

    // Test that state is saved after sending an action
    @MainActor
    @Test func `State saving`() async throws {
        // Given
        let memory = InMemoryPersistence<MockReducer.State>()
        let initialState = MockReducer.State(value: 0)
        let reducer = MockReducer()

        // When
        let store = Store(reducer: reducer, default: initialState, persistence: memory)
        store.send(.increment)

        // Then
        try await waitForStateChange(timeout: 5.0) { memory.value?.value == 1 }
        #expect(memory.value?.value == 1)
    }

    // Test that state is loaded from storage when initializing the store
    @Test func `State loading`() {
        // Given
        let memory = InMemoryPersistence(MockReducer.State(value: 42))
        let reducer = MockReducer()

        // When
        let store = Store(reducer: reducer, default: MockReducer.State(value: 0), persistence: memory)

        // Then
        #expect(store.state.value == 42)
    }

    // Test that state is correctly updated and saved after multiple actions
    @MainActor
    @Test func `Dispatch and save`() async throws {
        // Given
        let recording = RecordingPersistence<MockReducer.State>()
        let initialState = MockReducer.State(value: 0)
        let reducer = MockReducer()

        // When
        let store = Store(reducer: reducer, default: initialState, persistence: recording)
        store.send(.increment)  // +1
        store.send(.increment)  // +1
        store.send(.decrement)  // -1

        // Then: one save for the default state, then one per action
        try await waitForStateChange(timeout: 5.0) { recording.saves.count == 4 }
        #expect(recording.saves.last?.value == 1)
    }

    // Test that state defaults to the provided initial state if no saved state exists
    @Test func `State not loaded if no saved state exists`() {
        // Given
        let memory = InMemoryPersistence<MockReducer.State>()
        let reducer = MockReducer()

        // When
        let store = Store(reducer: reducer, default: MockReducer.State(value: 10), persistence: memory)

        // Then
        #expect(store.state.value == 10)  // Default state should be used
    }

    @MainActor
    @Test func `State saving after multiple actions`() async throws {
        // Given
        let recording = RecordingPersistence<MockReducer.State>()
        let initialState = MockReducer.State(value: 0)
        let reducer = MockReducer()

        // When
        let store = Store(reducer: reducer, default: initialState, persistence: recording)
        store.send(.increment)  // +1
        store.send(.increment)  // +1
        store.send(.decrement)  // -1

        // Then: one save for the default state, then one per action
        try await waitForStateChange(timeout: 5.0) { recording.saves.count == 4 }
        #expect(recording.saves.last?.value == 1)  // 1 = 0 + 1 + 1 - 1
    }

    @MainActor
    @Test func `State loading and further dispatch`() async throws {
        // Given
        let memory = InMemoryPersistence(MockReducer.State(value: 10))  // Simulate a saved state
        let reducer = MockReducer()

        // When
        let store = Store(reducer: reducer, default: MockReducer.State(value: 0), persistence: memory)
        store.send(.decrement)  // 10 -> 9

        // Then
        try await waitForStateChange(timeout: 5.0) { memory.value?.value == 9 }
        #expect(memory.value?.value == 9)
    }

    @MainActor
    @Test func `Effect handling in reducer`() async throws {
        struct EffectReducer: Reducer {
            struct State: Equatable {
                var value: Int
            }

            enum Action {
                case increment
            }

            enum Event {
                case triggerDecrement
                case decrement
            }

            func reduce(into state: inout State, _ message: Message) -> Effect<Message> {
                switch message {
                case .action(.increment):
                    state.value += 1
                    return .send(.triggerDecrement)
                case .event(.triggerDecrement):
                    return .send(.decrement)
                case .event(.decrement):
                    state.value -= 1
                    return .none
                }
            }
        }

        // Given
        let recording = RecordingPersistence<EffectReducer.State>()
        let initialState = EffectReducer.State(value: 0)
        let reducer = EffectReducer()

        // When
        let store = Store(reducer: reducer, default: initialState, persistence: recording)
        store.send(.increment)  // +1, then trigger decrement -> -1

        // Then: one save for the default state, then one for the action and each event it leads to
        try await waitForStateChange(timeout: 5.0) { recording.saves.count == 4 }
        #expect(recording.saves.last?.value == 0)  // Final value should be 0 after both increment and decrement
    }

    @MainActor
    @Test func `No negative state values`() async throws {
        struct NonNegativeReducer: Reducer {
            struct State: Equatable {
                var value: Int
            }

            enum Action {
                case decrement
            }

            func reduce(into state: inout State, _ message: Message) -> Effect<Message> {
                switch message {
                case .action(.decrement):
                    if state.value > 0 {
                        state.value -= 1
                    }
                    return .none
                }
            }
        }

        // Given
        let recording = RecordingPersistence<NonNegativeReducer.State>()
        let initialState = NonNegativeReducer.State(value: 0)
        let reducer = NonNegativeReducer()

        // When
        let store = Store(reducer: reducer, default: initialState, persistence: recording)
        store.send(.decrement)  // Try to decrement below zero

        // Then: one save for the default state, one for the action
        try await waitForStateChange(timeout: 5.0) { recording.saves.count == 2 }
        #expect(recording.saves.last?.value == 0)  // Value should remain 0
    }

    @MainActor
    @Test func `Async effect handling updates in-memory state`() async throws {
        let memory = InMemoryPersistence<AsyncEffectReducer.State>()
        let store = Store(reducer: AsyncEffectReducer(), default: .init(value: 0), persistence: memory)
        store.send(.increment)

        try await waitForStateChange(timeout: 5.0) {
            store.state.value == 2
        }

        #expect(store.state.value == 2)
    }

    @MainActor
    @Test func `Async effect handling persists final state`() async throws {
        let memory = InMemoryPersistence<AsyncEffectReducer.State>()
        let store = Store(reducer: AsyncEffectReducer(), default: .init(value: 0), persistence: memory)
        store.send(.increment)

        try await waitForStateChange(timeout: 5.0) {
            memory.value?.value == 2
        }

        #expect(memory.value?.value == 2)
    }
}

private struct AsyncEffectReducer: Reducer {
    struct State: Equatable {
        var value: Int
    }

    enum Action {
        case increment
    }

    enum Event {
        case delayedIncrement
    }

    func reduce(into state: inout State, _ message: Message) -> Effect<Message> {
        switch message {
        case .action(.increment):
            state.value += 1
            return .run(priority: .medium) { send in
                try await Task.sleep(nanoseconds: 500_000_000)
                await send(.delayedIncrement)
            }
        case .event(.delayedIncrement):
            state.value += 1
            return .none
        }
    }
}
