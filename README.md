# FlowKit

FlowKit is a Swift state-management library that implements Unidirectional Data Flow (UDF) on top of `@Observable` and Swift Concurrency. State, reducers, and effect dispatch are MainActor-isolated; async work runs off-actor and hops back via `Send`.

```
Action → Reducer → State → Effect → (async work) → Action
```

## Requirements

- Swift 6.0 (Xcode 16+), Swift language mode `.v6`
- iOS 17, macOS 14, watchOS 10, tvOS 17
- Strict-concurrency clean: every `State` and `Action` must be `Sendable`

## Installation

Add FlowKit to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/pfriedrix/FlowKit", from: "0.3.2")
],
targets: [
    .target(name: "App", dependencies: ["FlowKit"])
]
```

Or in Xcode: **File → Add Packages…**, enter `https://github.com/pfriedrix/FlowKit`, pick a version, add the **FlowKit** product to your target.

## Quick start

```swift
import FlowKit
import SwiftUI

struct CounterReducer: Reducer {
    struct State: Equatable, Sendable { var count = 0 }
    enum Action: Sendable { case increment, decrement }

    func reduce(into state: inout State, _ message: Message) -> Effect<Event> {
        switch message {
        case .action(.increment): state.count += 1; return .none
        case .action(.decrement): state.count -= 1; return .none
        }
    }
}

struct CounterView: View {
    @State private var store = Store(initial: .init(), reducer: CounterReducer())

    var body: some View {
        VStack {
            Text("\(store.state.count)")
            Button("+") { store.send(.increment) }
            Button("-") { store.send(.decrement) }
        }
    }
}
```

`Store` is `@Observable`, so SwiftUI tracks `state` automatically.

## Store

```swift
@MainActor
@Observable
public final class Store<R: Reducer> {
    public private(set) var state: State
    public required init(initial: State, reducer: R)
    public func send(_ action: Action)
}
```

`send(_:)` runs the reducer synchronously on MainActor, commits the new state, then schedules any returned effect. In-flight `.run` effects are tracked in a per-store registry keyed by UUID and cancelled on `deinit`.

`state` is read-only for callers; change it by sending an action.

`send(_:)` takes the reducer's `Action` and nothing else. What a reducer's effects send back is delivered by the store itself — see [Events](#events).

A second initializer, `init(reducer:default:persistence:)`, restores the state and saves it after every action — see [Persistence](#persistence).

## Reducer

```swift
public protocol Reducer<State, Action>: Sendable {
    associatedtype State: Sendable
    associatedtype Action: Sendable
    associatedtype Event: Sendable = Never

    @MainActor
    func reduce(into state: inout State, _ message: Message) -> Effect<Event>
}
```

`Action` lists what code that holds the store may send. `reduce` receives each one wrapped in a `Message`, as `.action(...)`, the way the [Quick start](#quick-start) shows.

`Event` is optional. A reducer that doesn't declare it has no events: every message is an action, and its effects send nothing back.

### Events

A reducer whose effects report back declares a second list, `Event`. Callers can't send what is in it:

```swift
struct ItemsReducer: Reducer {
    struct State: Sendable { var items: [Item] = []; var isLoading = false }

    enum Action: Sendable { case refreshTapped }     // what callers may send
    enum Event: Sendable { case loaded([Item]) }     // what only this reducer's effects send

    let api: ItemsAPI

    func reduce(into state: inout State, _ message: Message) -> Effect<Event> {
        switch message {
        case .action(.refreshTapped):
            state.isLoading = true
            return .run { send in
                await send(.loaded(try await api.items()))
            }
        case let .event(.loaded(items)):
            state.isLoading = false
            state.items = items
            return .none
        }
    }
}

store.send(.refreshTapped)   // compiles
store.send(.loaded([]))      // error: type 'ItemsReducer.Action' has no member 'loaded'
```

`Message` is `.action(Action)` or `.event(Event)`. The store builds it: `send(_:)` wraps an action, and whatever an effect sends arrives as an event. The compiler enforces both directions — a caller can't send an `Event`, and an effect can't send an `Action`. When two entry points do the same work, list them in one branch (`case .action(.refreshTapped), .action(.onAppear):`).

If your app has its own type named `Message`, that type wins inside the reducer; spell the parameter `Self.Message` there.

A reducer with a nested type that happens to be named `Event` is read as declaring events. Rename the nested type if that isn't what you mean.

### Migrating from 0.4

Until 0.4 a reducer had one list, `Action`, and implemented `reduce(into:action:)`. Its effects sent actions from that list, and so could any caller.

```swift
// before
enum Action { case refreshTapped, loaded([Item]) }

func reduce(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case .refreshTapped:
        return .run { send in await send(.loaded(try await api.items())) }
    case let .loaded(items):
        state.items = items
        return .none
    }
}

// after
enum Action { case refreshTapped }
enum Event { case loaded([Item]) }

func reduce(into state: inout State, _ message: Message) -> Effect<Event> {
    switch message {
    case .action(.refreshTapped):
        return .run { send in await send(.loaded(try await api.items())) }
    case let .event(.loaded(items)):
        state.items = items
        return .none
    }
}
```

1. Change the signature to `reduce(into:_:)`, returning `Effect<Event>`, and switch over `message`.
2. Wrap each case in `.action(...)`.
3. Move every case that an effect sends — with `.send`, `.merge`, or `send` inside `.run` — to a new `Event` enum, and wrap it in `.event(...)` instead.
4. A case that both callers and effects send goes in both lists and is handled in one branch: `case .action(.increment), .event(.increment):`.

A reducer whose effects send nothing needs only the first two steps.

## Effect

An `Effect` is the only return type from a reducer. What it sends back is the reducer's `Event`. It carries one of:

- `.none` — no side effect
- `.send(Event)` — deliver a follow-up event
- `.merge(Event...)` — deliver several events in order
- `.run { send in … }` — run an async closure, optionally `throws`, with an optional `catch` handler
- `.cancel(id:)` — cancel an in-flight cancellable run

```swift
case .action(.fetchUser(let id)):
    return .run { send in
        let user = try await api.user(id: id)
        await send(.userLoaded(user))
    } catch: { error, send in
        await send(.userFailed(error))
    }
```

Inside a `.run`, `send` is a `Send<Event>` you call as a function. Each call hops to MainActor and delivers the event to this store. To dispatch into a *different* shared store, pass a key path and one of that store's actions:

```swift
return .run { send in
    let value = await fetchValue()
    await send(\.analyticsStore, action: .track(value))
}
```

If you only need fire-and-forget dispatch into another store from a reducer, use `Effect.send(_:action:)`:

```swift
return .send(\.analyticsStore, action: .screenViewed)
```

### Effect modifiers

```swift
.cancellable(id: SearchID(), cancelInFlight: true)
.animation(.spring())
```

- `.cancellable(id:cancelInFlight:)` — registers the `.run` task in the store's MainActor task registry under `id`. Pair with `Effect.cancel(id:)` to cancel it. Set `cancelInFlight: true` to cancel any prior task with the same id before this one starts.
- `Effect.cancel(id:)` — pure-data effect; cancellation happens synchronously on MainActor when the store handles it, so it's safe to dispatch in the same `send` chain that registered the task.
- `.animation(_:)` — wraps the action dispatches this effect performs in `withAnimation(_:)`. Pass `nil` to clear an inherited animation.

> Cancellation is cooperative. The async body must observe `Task.isCancelled` (e.g. via `try await Task.sleep`, `try Task.checkCancellation()`) for cancellation to actually stop work.

## Persistence

A store persists its state when it is created with a `persistence:`. The code that creates the store picks where the state goes, so the `State` type doesn't need to know where it is kept:

```swift
let store = Store(
    reducer: AppReducer(),
    default: AppState(),
    persistence: .userDefaults(key: "app")
)
```

This restores from `persistence.load()` if available, otherwise starts from `default` and saves it. After every `send(_:)` the new state goes to `persistence.save(_:)` on a per-store serial background queue, so saving stays off MainActor and keeps the order of actions.

### The Persistence protocol

```swift
public protocol Persistence<State>: Sendable {
    associatedtype State
    func load() -> State?
    func save(_ state: State)
}
```

FlowKit ships two:

- `.userDefaults(_:key:)` — keeps a `Codable` state as JSON in `UserDefaults`. It uses `.standard` unless you pass a suite, e.g. `.userDefaults(UserDefaults(suiteName: "group.my.app")!, key: "app")` for an App Group.
- `InMemoryPersistence` — keeps the state in memory, for tests and headless runs.

The key is yours, not derived from the type name: renaming or moving the state type doesn't lose saved data, and two stores with the same `State` persist independently under different keys.

For another backing store (Keychain, files, SwiftData…) conform a small type to `Persistence`:

```swift
struct FilePersistence<State: Codable>: Persistence {
    let url: URL

    func load() -> State? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    func save(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
```

### Testing a persistent store

`InMemoryPersistence` starts a store from any saved state and shows what the store saved, without touching `UserDefaults`:

```swift
let memory = InMemoryPersistence(AppState(isLoggedIn: true))
let store = Store(reducer: AppReducer(), default: AppState(), persistence: memory)

store.send(.logout)

try await waitForStateChange(timeout: 1) {
    memory.value?.isLoggedIn == false
}
```

`memory.value` is the last saved state. Saves arrive from the background queue, so wait for it instead of reading it right after `send(_:)`.

### Migrating from Storable and Persistable

`Storable`, `Persistable` and `Store(reducer:default:)` are deprecated. They still work, but they make the state type decide where it is persisted, so every store with that state shares one place.

```swift
// before
struct AppState: Persistable, Equatable { … }
let store = Store(reducer: AppReducer(), default: AppState())

// after
struct AppState: Codable, Equatable { … }
let store = Store(
    reducer: AppReducer(),
    default: AppState(),
    persistence: .userDefaults(key: "MyApp.AppState")
)
```

`Persistable` saved to `UserDefaults.standard` under `String(reflecting: AppState.self)`. To keep reading that data, print this string once and pass it as the key, written out as a literal. The stored format is the same.

A state that implemented `Storable` by hand moves the bodies of `save()` and `load()` into a `Persistence` type.

## Dependency injection

FlowKit ships a SwiftUI-style task-local registry: `StoreValues` is to stores what `EnvironmentValues` is to environment values.

### @Inject

`@Inject` is the recommended way to register a shared store. Apply it to a typed, initialized property inside `extension StoreValues`:

```swift
extension StoreValues {
    @Inject var counterStore: Store<CounterReducer> = .init(
        initial: .init(),
        reducer: .init()
    )
}
```

The macro expands to:

```swift
extension StoreValues {
    fileprivate struct __Store_counterStore: StoreKey {
        @MainActor static let defaultValue: Store<CounterReducer> =
            .init(initial: .init(), reducer: .init())
    }
    var counterStore: Store<CounterReducer> {
        get { self[__Store_counterStore.self] }
        set { self[__Store_counterStore.self] = newValue }
    }
}
```

### @Shared

Pull a registered store into a SwiftUI view:

```swift
struct CounterView: View {
    @Shared(\.counterStore) var store

    var body: some View {
        Text("\(store.state.count)")
    }
}
```

`@Shared` resolves the store from `StoreValues` once, at init time. The wrapped value is read-only — for test-time overrides use `StoreValues.withValues { ... }`:

```swift
StoreValues.withValues { values in
    values.counterStore = Store(initial: .init(count: 42), reducer: CounterReducer())
} operation: {
    // store reads inside this closure see the override
}
```

A `@Sendable` async overload exists for use inside `Task { … }`.

## SwiftUI bindings

`Store` exposes four `binding(...)` overloads for driving SwiftUI controls:

```swift
// 1. Custom getter and action-returning setter
store.binding(get: { someValue }, set: { .didChange($0) })

// 2. Getter receives the state
store.binding(get: \.someValue, set: { .didChange($0) })

// 3. KeyPath + action factory
store.binding(for: \.username, set: { .usernameChanged($0) })

// 4. KeyPath + a single action dispatched on every change
store.binding(for: \.isPresented, set: .didDismiss)
```

Getters capture the store strongly so SwiftUI never reads through a dangling reference; setters capture weakly so a discarded `Binding` does not extend the store's lifetime.

## Logging

FlowKit logs every action, every event and each resolved state through `os.Logger` (subsystem `flow-kit`, category `store-events`). Configure verbosity and action formatting at process start:

```swift
import os
import FlowKit

Logger.logLevel = .info          // .debug | .info | .error | .fault
Logger.formatStyle = .short      // .full | .short | .abbreviated
```

Both properties are thread-safe.

## Testing

Tests run on `@MainActor` and create stores directly. The test target ships a `waitForStateChange` helper for asserting state after async effects:

```swift
let store = Store(initial: .init(), reducer: CounterReducer())
store.send(.fetchData)

try await waitForStateChange(timeout: 1) {
    store.state.data != nil
}
```

It observes `@Observable` notifications and falls back to short polling, so it returns as soon as the predicate flips.

A store has no public way to take an [event](#events). To test how a reducer handles one, apply it to the reducer directly:

```swift
var state = ItemsReducer.State(isLoading: true)
let effect = ItemsReducer(api: .stub).reduce(into: &state, .event(.loaded([item])))

#expect(state.items == [item])
```

For stores that persist their state, see [Testing a persistent store](#testing-a-persistent-store).

## License

MIT — see [LICENSE](LICENSE).
