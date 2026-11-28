import Testing
@testable import FlowKit

@MainActor
struct EffectEquatableTests {
    enum TestAction: Equatable, Sendable {
        case a
        case b
        case payload(Int)
    }

    /// An effect belongs to a reducer, so these tests need one to stand in.
    struct TestReducer: Reducer {
        struct State: Sendable {}
        typealias Action = TestAction

        func reduce(into state: inout State, _ message: Message) -> Effect<Self> {
            .none
        }
    }

    // MARK: - isNone

    @Test func `isNone true for none`() {
        let effect: Effect<TestReducer> = .none
        #expect(effect.isNone)
    }

    @Test func `isNone false for send`() {
        let effect: Effect<TestReducer> = .send(.a)
        #expect(!effect.isNone)
    }

    @Test func `isNone false for merge`() {
        let effect: Effect<TestReducer> = .merge(.a, .b)
        #expect(!effect.isNone)
    }

    @Test func `isNone false for run`() {
        let effect: Effect<TestReducer> = .run { _ in }
        #expect(!effect.isNone)
    }

    // MARK: - Equatable

    @Test func `None equals none`() {
        let lhs: Effect<TestReducer> = .none
        let rhs: Effect<TestReducer> = .none
        #expect(lhs == rhs)
    }

    @Test func `Send equal when actions match`() {
        let lhs: Effect<TestReducer> = .send(.payload(7))
        let rhs: Effect<TestReducer> = .send(.payload(7))
        #expect(lhs == rhs)
    }

    @Test func `Send unequal when actions differ`() {
        let lhs: Effect<TestReducer> = .send(.payload(1))
        let rhs: Effect<TestReducer> = .send(.payload(2))
        #expect(lhs != rhs)
    }

    @Test func `Merge equal when actions match`() {
        let lhs: Effect<TestReducer> = .merge(.a, .b)
        let rhs: Effect<TestReducer> = .merge(.a, .b)
        #expect(lhs == rhs)
    }

    @Test func `Merge unequal when actions differ`() {
        let lhs: Effect<TestReducer> = .merge(.a, .b)
        let rhs: Effect<TestReducer> = .merge(.a)
        #expect(lhs != rhs)
    }

    @Test func `Run equal when priorities match`() {
        let lhs: Effect<TestReducer> = .run(priority: .high) { _ in }
        let rhs: Effect<TestReducer> = .run(priority: .high) { _ in }
        #expect(lhs == rhs)
    }

    @Test func `Run unequal when priorities differ`() {
        let lhs: Effect<TestReducer> = .run(priority: .high) { _ in }
        let rhs: Effect<TestReducer> = .run(priority: .low) { _ in }
        #expect(lhs != rhs)
    }

    @Test func `Cancel equal when ids match`() {
        let lhs: Effect<TestReducer> = .cancel(id: "same")
        let rhs: Effect<TestReducer> = .cancel(id: "same")
        #expect(lhs == rhs)
    }

    @Test func `Cancel unequal when ids differ`() {
        let lhs: Effect<TestReducer> = .cancel(id: "one")
        let rhs: Effect<TestReducer> = .cancel(id: "two")
        #expect(lhs != rhs)
    }

    @Test func `Different cases are unequal`() {
        let none: Effect<TestReducer> = .none
        let send: Effect<TestReducer> = .send(.a)
        let merge: Effect<TestReducer> = .merge(.a)
        let run: Effect<TestReducer> = .run { _ in }

        #expect(none != send)
        #expect(none != merge)
        #expect(none != run)
        #expect(send != merge)
        #expect(send != run)
        #expect(merge != run)
    }
}
