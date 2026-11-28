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

        func reduce(into state: inout State, _ message: Message) -> Effect {
            .none
        }
    }

    // MARK: - isNone

    @Test func `isNone true for none`() {
        let effect: EffectOf<TestReducer> = .none
        #expect(effect.isNone)
    }

    @Test func `isNone false for send`() {
        let effect: EffectOf<TestReducer> = .send(.a)
        #expect(!effect.isNone)
    }

    @Test func `isNone false for merge`() {
        let effect: EffectOf<TestReducer> = .merge(.a, .b)
        #expect(!effect.isNone)
    }

    @Test func `isNone false for run`() {
        let effect: EffectOf<TestReducer> = .run { _ in }
        #expect(!effect.isNone)
    }

    // MARK: - Equatable

    @Test func `None equals none`() {
        let lhs: EffectOf<TestReducer> = .none
        let rhs: EffectOf<TestReducer> = .none
        #expect(lhs == rhs)
    }

    @Test func `Send equal when actions match`() {
        let lhs: EffectOf<TestReducer> = .send(.payload(7))
        let rhs: EffectOf<TestReducer> = .send(.payload(7))
        #expect(lhs == rhs)
    }

    @Test func `Send unequal when actions differ`() {
        let lhs: EffectOf<TestReducer> = .send(.payload(1))
        let rhs: EffectOf<TestReducer> = .send(.payload(2))
        #expect(lhs != rhs)
    }

    @Test func `Merge equal when actions match`() {
        let lhs: EffectOf<TestReducer> = .merge(.a, .b)
        let rhs: EffectOf<TestReducer> = .merge(.a, .b)
        #expect(lhs == rhs)
    }

    @Test func `Merge unequal when actions differ`() {
        let lhs: EffectOf<TestReducer> = .merge(.a, .b)
        let rhs: EffectOf<TestReducer> = .merge(.a)
        #expect(lhs != rhs)
    }

    @Test func `Run equal when priorities match`() {
        let lhs: EffectOf<TestReducer> = .run(priority: .high) { _ in }
        let rhs: EffectOf<TestReducer> = .run(priority: .high) { _ in }
        #expect(lhs == rhs)
    }

    @Test func `Run unequal when priorities differ`() {
        let lhs: EffectOf<TestReducer> = .run(priority: .high) { _ in }
        let rhs: EffectOf<TestReducer> = .run(priority: .low) { _ in }
        #expect(lhs != rhs)
    }

    @Test func `Cancel equal when ids match`() {
        let lhs: EffectOf<TestReducer> = .cancel(id: "same")
        let rhs: EffectOf<TestReducer> = .cancel(id: "same")
        #expect(lhs == rhs)
    }

    @Test func `Cancel unequal when ids differ`() {
        let lhs: EffectOf<TestReducer> = .cancel(id: "one")
        let rhs: EffectOf<TestReducer> = .cancel(id: "two")
        #expect(lhs != rhs)
    }

    @Test func `Different cases are unequal`() {
        let none: EffectOf<TestReducer> = .none
        let send: EffectOf<TestReducer> = .send(.a)
        let merge: EffectOf<TestReducer> = .merge(.a)
        let run: EffectOf<TestReducer> = .run { _ in }

        #expect(none != send)
        #expect(none != merge)
        #expect(none != run)
        #expect(send != merge)
        #expect(send != run)
        #expect(merge != run)
    }
}
