import Foundation
@testable import FlowKit

/// Counter reducer scoped to SwiftUI rendering tests.
struct RenderingCounterReducer: Reducer {
    struct State: Equatable {
        var count: Int = 0
    }

    enum Action: Equatable {
        case increment
        case reset
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.increment):
            state.count += 1
            return .none
        case .action(.reset):
            state = .init()
            return .none
        }
    }
}
