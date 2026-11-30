# arcElm

arcElm is a Swift state-management library that implements Unidirectional Data Flow (UDF) on top of `@Observable` and Swift Concurrency. State, reducers, and effect dispatch are MainActor-isolated; async work runs off-actor and hops back via `Send`.

```
Action → Reducer → State → Effect → (async work) → Action
```

## Requirements

- Swift 6.2 (Xcode 26+), Swift language mode `.v6`
- iOS 17, macOS 14, watchOS 10, tvOS 17
- Strict-concurrency clean: every `State` and `Action` must be `Sendable`
- No dependencies, and no SwiftUI: the library imports Foundation, Observation and os

## Installation

Add arcElm to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/pfriedrix/arcElm", from: "0.5.0")
],
targets: [
    .target(name: "App", dependencies: ["arcElm"])
]
```

Or in Xcode: **File → Add Packages…**, enter `https://github.com/pfriedrix/arcElm`, pick a version, add the **arcElm** product to your target.

## Quick start

```swift
import arcElm
import SwiftUI

struct CounterReducer: Reducer {
    struct State: Equatable, Sendable { var count = 0 }
    enum Action: Sendable { case increment, decrement }

    func reduce(into state: inout State, _ message: Message) -> Effect {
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

`Store` is `@Observable`, so SwiftUI tracks `state` automatically. arcElm itself doesn't import SwiftUI, so a module with no views can depend on it — see [SwiftUI](#swiftui) for bindings and animations.

## Store

```swift
@MainActor
@Observable
public final class Store<R: Reducer> {
    public private(set) var state: State
    public init(initial: State, reducer: R, requests: R.Requests)
    public convenience init(initial: State, reducer: R)   // a reducer that declares no Requests
    public func send(_ action: Action)
}
```

`send(_:)` runs the reducer synchronously on MainActor, commits the new state, then schedules any returned effect. The store keeps track of its in-flight `.run` effects and the requests it waits answers for, and cancels them once nothing holds it — see [When a store stops](#when-a-store-stops).

`requests:` says what each of the reducer's [requests](#talking-to-another-store) does. A reducer that declares none is created without it.

`state` is read-only for callers; change it by sending an action.

`send(_:)` takes the reducer's `Action` and nothing else. What a reducer's effects send back is delivered by the store itself — see [Events](#events).

A second initializer, `init(reducer:default:persistence:)`, restores the state and saves it after every action — see [Persistence](#persistence).

## Reducer

```swift
public protocol Reducer<State, Action>: Sendable {
    associatedtype State: Sendable
    associatedtype Action: Sendable
    associatedtype Event: Sendable = Never
    associatedtype Requests: Sendable = Standalone

    @MainActor
    func reduce(into state: inout State, _ message: Message) -> Effect
}
```

`Action` lists what code that holds the store may send. `reduce` receives each one wrapped in a `Message`, as `.action(...)`, the way the [Quick start](#quick-start) shows.

`Event` is optional. A reducer that doesn't declare it has no events: every message is an action.

`Requests` is optional too. It lists what the reducer may ask of other stores — see [Talking to another store](#talking-to-another-store). A reducer that doesn't declare it gets `Standalone`, which asks nothing.

`Message` and `Effect` are the reducer's own: short names, inside a reducer, for `MessageOf<Self>` and `EffectOf<Self>`. Outside a reducer, write `ItemsReducer.Effect` or `EffectOf<ItemsReducer>`.

A reducer is normally a struct. A class works too if it is `final`.

### Events

A reducer declares a second list, `Event`, for what only its own effects may send, such as the result of a request. Callers can't send what is in it:

```swift
struct ItemsReducer: Reducer {
    struct State: Sendable { var items: [Item] = []; var isLoading = false }

    enum Action: Sendable { case refreshTapped }     // what callers may send
    enum Event: Sendable { case loaded([Item]) }     // what only this reducer's effects send

    let api: ItemsAPI

    func reduce(into state: inout State, _ message: Message) -> Effect {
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

`Message` is `.action(Action)` or `.event(Event)`. The store builds it: `send(_:)` wraps an action, and what an effect sends arrives as whichever of the two it sent. The compiler keeps a caller from sending an `Event`; the store has no public way to take one.

An effect can send either kind. Sending an action from an effect is the same as a caller sending it, so `return .send(.refreshTapped)` re-runs what the button does. What an effect should report and a caller must not fake belongs in `Event`.

If your app has its own type named `Message` or `Effect`, that type wins inside the reducer; spell them `Self.Message` and `Self.Effect` there.

A reducer with a nested type that happens to be named `Event` is read as declaring events. Rename the nested type if that isn't what you mean.

## Effect

An `Effect` is the only return type from a reducer. An effect belongs to one reducer: what it sends back is one of that reducer's own actions or events. It carries one of:

- `.none` — no side effect
- `.send(...)` — deliver a follow-up action or event
- `.merge(...)` — deliver several actions, or several events, in order
- `.run { send in … }` — run an async closure, optionally `throws`, with an optional `catch` handler
- `.cancel(id:)` — cancel an in-flight cancellable run or request
- `.perform(\.operation)`, `.perform(\.operation, input)` — perform one of the reducer's [requests](#talking-to-another-store) that needs no answer
- `.ask(\.operation) { event }`, `.ask(\.operation, input) { event }` — ask one of its requests; the answer comes back as the event
- `.combine(...)` — several effects of one step, handled left to right

```swift
case .action(.fetchUser(let id)):
    return .run { send in
        let user = try await api.user(id: id)
        await send(.userLoaded(user))
    } catch: { error, send in
        await send(.userFailed(error))
    }
```

Pass the action or the event itself: `.send(.loaded(items))`, `.merge(.increment, .increment)`. To put both kinds in one `merge`, wrap them: `.merge(.action(.reload), .event(.finished))`. If an action and an event share a case name, the bare form is ambiguous; wrap it the same way.

Inside a `.run`, you call `send` as a function with an action or an event. Each call hops to MainActor and delivers it to this store. To reach a different store, send an event back and perform a request where the reducer handles it — see [Talking to another store](#talking-to-another-store).

### Effect modifiers

```swift
.cancellable(id: SearchID(), cancelInFlight: true)
```

- `.cancellable(id:cancelInFlight:)` — registers the `.run` task, or the `.ask` request, in the store's MainActor registry under `id`. Pair with `Effect.cancel(id:)` to cancel it. Set `cancelInFlight: true` to cancel any prior task or request with the same id before this one starts. A cancelled `.ask` drops its late answer, and no event comes.
- `Effect.cancel(id:)` — pure-data effect; cancellation happens synchronously on MainActor when the store handles it, so it's safe to dispatch in the same `send` chain that registered the task.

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
    func load() throws -> State?
    func save(_ state: State) throws
}
```

An error either one throws goes to the store's [trace](#logging), as `.loadFailed` or `.saveFailed`; a store whose load failed starts from `default`. A type that can't fail may leave out `throws`.

arcElm ships two:

- `.userDefaults(_:key:)` — keeps a `Codable` state as JSON in `UserDefaults`. It uses `.standard` unless you pass a suite, e.g. `.userDefaults(UserDefaults(suiteName: "group.my.app")!, key: "app")` for an App Group.
- `InMemoryPersistence` — keeps the state in memory, for tests and headless runs.

The key is yours, not derived from the type name: renaming or moving the state type doesn't lose saved data, and two stores with the same `State` persist independently under different keys.

For another backing store (Keychain, files, SwiftData…) conform a small type to `Persistence`:

```swift
struct FilePersistence<State: Codable>: Persistence {
    let url: URL

    func load() throws -> State? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
    }

    func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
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

## Talking to another store

A reducer doesn't hold other stores and doesn't know their actions. It declares what it may ask of them as `Requests`, and the code that creates its store says what each request does. The compiler checks both sides: a reducer performs only what it declared, and a store can't be created without a handler for each request.

```swift
struct MemberDetailReducer: Reducer {
    let id: Member.ID
    let members: MembersService                      // a service comes through init

    struct State: Sendable { var circle: Circle.ID?; var isMoving = false }
    enum Action: Sendable { case moveTapped, deleteTapped }
    enum Event: Equatable, Sendable { case circlePicked(Answer<Circle.ID>), deleted }

    struct Requests: Sendable {
        var close: Tell<Void>
        var memberRemoved: Tell<Member.ID>
        var pickCircle: Ask<Void, Circle.ID>
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case .action(.moveTapped):
            state.isMoving = true
            return .ask(\.pickCircle) { .circlePicked($0) }
        case let .event(.circlePicked(.answered(circle))):
            state.isMoving = false
            state.circle = circle
            return .none
        case .event(.circlePicked(.unanswered)):
            state.isMoving = false
            return .none
        case .action(.deleteTapped):
            return .run { [members, id] send in
                try await members.delete(id)
                await send(.deleted)
            }
        case .event(.deleted):
            return .combine(.perform(\.memberRemoved, id), .perform(\.close))
        }
    }
}
```

Where the store is created, every request gets its handler:

```swift
let detail = Store(
    initial: .init(),
    reducer: MemberDetailReducer(id: id, members: members),
    requests: .init(
        close: .send(to: stack, .pop),
        memberRemoved: .send(to: people) { .memberRemoved($0) },
        pickCircle: Ask(using: layers) { _, reply, layers in
            let picker = Store(initial: .init(), reducer: CirclePickerReducer(),
                               requests: .init(done: reply.tell))
            reply.bind(to: picker,
                       start: { layers.send(.present($0)) },
                       end:   { layers.send(.dismiss($0)) })
        }
    )
)
```

`stack`, `people` and `layers` are stores of the app. The detail screen knows none of them.

### Tell: no answer

A `Tell<Input>` asks another store to do something. The reducer performs it with `.perform(\.close)`, or `.perform(\.memberRemoved, id)` when it takes input. The input is `Hashable`, so two effects can be compared in tests.

The handler runs on MainActor once the reducer has returned and its new state is in place, in the order of the effects. Handlers:

- `.send(to: store, action)`, or `.send(to: store) { action(for: $0) }` — send an action to a store
- `Tell(using: stores…) { input, stores… in … }` — do more with one or several stores
- `Tell { input in … }` — anything else
- `.ignore` — nothing, for tests and previews

### Ask: an answer now, later or never

An `Ask<Input, Value>` waits for an answer, such as a choice on another screen. The reducer asks with `.ask(\.pickCircle) { .circlePicked($0) }`, and the answer comes back as that event: `.answered(value)` or `.unanswered`. A reducer that asks needs an `Event`.

The handler gets a `Reply`. It answers with `reply.answer(value)` or `reply.decline()`, or gives `reply.tell` to the requests of the store that answers. Only the first answer counts.

The request always ends, and the reducer always learns how. `.unanswered` comes when:

- the handler declines;
- the store bound with `reply.bind(to:start:end:)` is released before answering, such as a sheet swiped away;
- a store given to `Ask(using:)` is gone when the request comes;
- the reply is released without an answer, so nobody can answer any more.

`bind(to:start:end:)` runs `start` at once, to show the store that answers, and `end` exactly once when the request ends while that store is still alive, to take it away. The store that asked gets its event before `end` runs. If the bound store is gone already, `end` doesn't run.

The request is cancelled when the store that asked is released, or returns `.cancel(id:)` for an `.ask` made `.cancellable(id:)`; `cancelInFlight: true` cancels the previous one. The late answer is dropped, no event comes, and the reply runs `end`, or `onCancel` for a handler whose answer doesn't come from a store, such as a system photo picker.

A handler that answers at once is delivered at once, nested like any synchronous message. `Ask.answer(value)` and `Ask.decline` answer at once, for tests and previews.

### Rules

- **Reach a store in a handler through `using:` or `.send(to:)`.** They hold it weakly and pass it to the handler as a parameter. A store used directly in a plain `Tell { }` or `Ask { }` closure is held strongly, and two stores that hold each other this way are never released. Name the parameter like the store, so the outer one can't be captured by mistake.
- **Keep shared data in a service.** When several stores need one fact, such as the signed-in user, keep it in a service that each reducer takes through its initializer and follows from `.run`. Requests ask another store to do something; they don't watch its state.
- **Pass services, not stores, to a reducer's initializer.** A `Store` passed there works, but bypasses requests: the link no longer shows where the stores are created, and the compiler checks nothing. Network, storage and analytics are services: they don't go in `Requests`.
- **Don't persist that a reducer waits for an answer.** After a relaunch no answer comes, and a button would wait forever. The same goes for a loading flag set before a `.run`.
- **A nested type named `Requests` declares requests.** As with `Event`, a reducer with a nested type that happens to have this name needs `requests:` to create its store. Rename the type if that isn't what you mean.

## When a store stops

A store works while something holds it. Once nothing does, it stops and ends what it was part of:

- the effects it has in flight are cancelled;
- the requests it asked and still waits answers for are cancelled: a late answer is dropped, and each reply runs its `end` or `onCancel`;
- a request whose reply is bound to it with `bind(to:start:end:)` gets `.unanswered`.

Neither an effect nor a `.send(to:)` or `using:` handler keeps a store alive, so a screen's store stops once the app lets go of the screen, such as when it is popped.

> Cancellation is cooperative, here as in `.cancel(id:)`. An effect that doesn't observe it runs to its end, but what it sends afterwards goes nowhere.

## SwiftUI

arcElm has no SwiftUI code of its own. A view holds its store as a property, `@State` when it creates the store and `let` when it is given one, and reads `store.state`.

A control that needs a `Binding` gets one from SwiftUI, reading the state and sending an action:

```swift
TextField("Name", text: Binding(
    get: { store.state.name },
    set: { store.send(.nameChanged($0)) }
))
```

Animate a change where the view shows it, or where the action is sent:

```swift
List(store.state.items) { item in
    ItemRow(item: item)
}
.animation(.spring(), value: store.state.items)

Button("Clear") {
    withAnimation { store.send(.clearTapped) }
}
```

`withAnimation` covers what the action changes right away. A change that arrives later, from a `.run` effect, is animated by `.animation(_:value:)` on the view.

## Logging

A store reports what it does to a `Trace`: every action and event with the state it left, every request and answer, a cancel, its release, and what went wrong. The code that creates the store picks who reads it, as it picks the persistence and the requests. Without a `trace:`, it is `.os`, the system log:

```swift
let detail = Store(initial: .init(), reducer: MemberDetailReducer(), requests: requests)   // trace: .os
let clock = Store(initial: .init(), reducer: ClockReducer(), trace: .ignore)              // too noisy to log
```

### The system log

`.os` writes under subsystem `arcelm`, with the reducer's name as the category, so one reducer's stores can be filtered in Console (`category == "MemberDetailReducer"`). Each line starts with the store's number, which tells apart two stores of one reducer:

```
#2 action load(id: 42)
#2 state State(member: nil, isLoading: true)
#2 → pickCircle
#2 ← pickCircle: answered(7)
#2 a .run effect threw and has no catch: URLError(.notConnectedToInternet)
```

| Entry | Level |
|---|---|
| an action or event, a request, an answer | info |
| the state after the reducer, created, cancelled, released | debug |
| a problem | error; a cycle of requests is a fault |

Names (actions, events, operations) are public. Data (payloads, state, errors) is private: outside the debugger, such as in Console on a device or in a sysdiagnose, `#2 action load(<private>)`. For an internal build, `.os(payloads: .public)` shows the data everywhere; it may be a person's. Which levels are kept is the system's to decide, such as the level filter in Xcode's console; what it doesn't keep isn't formatted, except the name of each action and event.

### Your own reader

A trace is a closure that gets each entry and the store's id (`MemberDetailReducer#2`), on the main actor, in the order the store did things. `.combine` hands entries to several:

```swift
extension Trace {
    static var app: Self {
        .combine(.os, Trace { entry, store in
            if case let .problem(problem) = entry {
                crashReporter.breadcrumb("\(store): \(problem)")
            }
        })
    }
}

let detail = Store(initial: .init(), reducer: MemberDetailReducer(), requests: requests, trace: .app)
```

The entries are typed by the reducer, so a test can check what a store did:

```swift
@MainActor final class Problems { var all: [Trace<LoaderReducer>.Problem] = [] }

let problems = Problems()
let store = Store(initial: .init(), reducer: LoaderReducer(api: .failing), trace: Trace { entry, _ in
    if case let .problem(problem) = entry { problems.all.append(problem) }
})
store.send(.refreshTapped)
try await waitForStateChange(timeout: 5) { !problems.all.isEmpty }
```

### Problems

| Problem | When |
|---|---|
| `.effectFailed(error)` | a `.run` threw, has no `catch`, and wasn't cancelled |
| `.handlerStoreGone(operation)` | a request's handler didn't run: a store it reaches through `using:` or `.send(to:)` is gone |
| `.replyAfterEnd(operation)` | a reply was answered or bound after its request had ended, but not cancelled |
| `.requestsTooDeep(limit:)` | requests are nested more than 64 deep, most likely a cycle: a handler sends to a store whose reducer performs a request back |
| `.loadFailed(error)`, `.saveFailed(error)` | the store's `Persistence` threw |

A `.cancel(id:)` that finds nothing in flight is an entry, not a problem: `.cancelled(id:found: false)`. The effect may have finished already.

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

A reducer that [talks to another store](#talking-to-another-store) needs no other store in a test. Applied directly, it performs nothing; the effect it returns says what it asks, and `event(answering:)` says which event an answer becomes:

```swift
let reducer = MemberDetailReducer(id: 42, members: .stub)
var state = MemberDetailReducer.State()

let removed = reducer.reduce(into: &state, .event(.deleted))
#expect(removed == .combine(.perform(\.memberRemoved, 42), .perform(\.close)))

let move = reducer.reduce(into: &state, .action(.moveTapped))
#expect(move.event(answering: .answered(circle)) == .circlePicked(.answered(circle)))
```

A store under test gets ready-made handlers:

```swift
let store = Store(initial: .init(), reducer: MemberDetailReducer(id: 42, members: .stub), requests: .init(
    close: .ignore,
    memberRemoved: .ignore,
    pickCircle: .answer(circle)          // or .decline for .unanswered
))
```

For stores that persist their state, see [Testing a persistent store](#testing-a-persistent-store).

## Migrating from 0.4

### FlowKit is now arcElm

The package, its product and its module are renamed, and so is the repository. GitHub redirects the old URL, but point the dependency at the new one:

| Before | After |
|---|---|
| `.package(url: "https://github.com/pfriedrix/FlowKit", from: "0.4.0")` | `.package(url: "https://github.com/pfriedrix/arcElm", from: "0.5.0")` |
| `.product(name: "FlowKit", package: "FlowKit")` or `"FlowKit"` | `.product(name: "arcElm", package: "arcElm")` or `"arcElm"` |
| `import FlowKit` | `import arcElm` |
| subsystem `flow-kit` in Console | subsystem `arcelm` |

What is saved with `.userDefaults(key:)` or `Persistable` stays where it is: neither key contains the library's name.

### Swift 6.2

The package needs Swift 6.2 (Xcode 26). The minimum OS versions are the same.

### Actions and events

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

func reduce(into state: inout State, _ message: Message) -> Effect {
    switch message {
    case .action(.refreshTapped):
        return .run { send in await send(.loaded(try await api.items())) }
    case let .event(.loaded(items)):
        state.items = items
        return .none
    }
}
```

1. Change the signature to `reduce(into:_:)`, returning `Effect`, and switch over `message`.
2. Wrap each case in `.action(...)`.

That is enough to compile: effects keep sending the same cases, which are still actions, and callers can still send them too.

3. To stop callers from sending a case, move it to an `Event` enum and wrap it in `.event(...)` instead. Do this for whatever only an effect should send, such as the result of a request.

### Stores are passed, not registered

The global registry is removed: `StoreValues`, `StoreKey`, `@Inject`, `@Shared`, `shared(_:)` in a reducer, and sending with a key path. A store is created by the code that assembles the app, which also says what each reducer's requests do.

| Before | After |
|---|---|
| `extension StoreValues { @Inject var cartStore … }` | create the store where the app is assembled, and pass it on |
| `@Shared(\.cartStore) var store` in a view | `let store: Store<CartReducer>` on the view |
| `.send(\.cartStore, action: .clear)` | `var clearCart: Tell<Void>` in `Requests`, `.perform(\.clearCart)` in the reducer, and `clearCart: .send(to: cart, .clear)` where its store is created |
| `await send(\.cartStore, action: .clear)` in `.run` | send an event back from `.run`, and return `.perform(\.clearCart)` for it |
| `shared(\.cartStore)` in a reducer | keep the data in a service each reducer takes through `init`, and follow it from `.run` |
| `StoreValues.withValues { … }` in a test | give the test's handlers in `requests:`, such as `.ignore` or `.answer(value)` |

```swift
// before
extension StoreValues {
    @Inject var cartStore: Store<CartReducer> = .init(initial: .init(), reducer: .init())
}

struct CheckoutReducer: Reducer {
    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case let .event(.orderPlaced(order)):
            state.order = order
            return .send(\.cartStore, action: .clear)
        }
    }
}

let checkout = Store(initial: .init(), reducer: CheckoutReducer())

// after
struct CheckoutReducer: Reducer {
    struct Requests: Sendable {
        var clearCart: Tell<Void>
    }

    func reduce(into state: inout State, _ message: Message) -> Effect {
        switch message {
        case let .event(.orderPlaced(order)):
            state.order = order
            return .perform(\.clearCart)
        }
    }
}

let cart = Store(initial: .init(), reducer: CartReducer())
let checkout = Store(initial: .init(), reducer: CheckoutReducer(), requests: .init(
    clearCart: .send(to: cart, .clear)
))
```

A reducer that reached no other store keeps `Store(initial:reducer:)`.

One thing behaves differently. `.send(\.cartStore, action:)` delivered the action while `reduce` was still running, before this store's new state was in place. A request's handler runs after. See [Talking to another store](#talking-to-another-store).

The package no longer depends on swift-syntax.

### Logging

`Logger`, `Logger.logLevel`, `Logger.formatStyle` and `ActionFormatter` are removed. A store reports to the `Trace` it was created with; see [Logging](#logging).

| Before | After |
|---|---|
| `Logger.logLevel = .error` at app start | the level filter of Xcode's console or Console; `trace: .ignore` for a store too noisy to log |
| `Logger.formatStyle = .abbreviated` | outside the debugger only names show; `trace: .os(payloads: .public)` shows data everywhere |
| a filter on category `store-events` | subsystem `arcelm`, category = the reducer's name |

`Persistence.load()` and `save(_:)` are now `throws`, so a failure reaches the store's trace. A conforming type that doesn't throw still conforms. A direct call to `UserDefaultsPersistence.load()` or `save(_:)` needs `try`.

### Bindings

`Store.binding(...)` is removed. Build the `Binding` in the view:

```swift
// before
TextField("Name", text: store.binding(for: \.name, set: { .nameChanged($0) }))

// after
TextField("Name", text: Binding(
    get: { store.state.name },
    set: { store.send(.nameChanged($0)) }
))
```

An app with many bindings can keep its call sites by adding the helper to its own UI module:

```swift
import arcElm
import SwiftUI

extension Store {
    func binding<Value>(
        for keyPath: KeyPath<State, Value> & Sendable,
        set action: @escaping @Sendable (Value) -> Action
    ) -> Binding<Value> {
        Binding(
            get: { self.state[keyPath: keyPath] },
            set: { [weak self] in self?.send(action($0)) }
        )
    }
}
```

### Animations

`.animation(_:)` on an effect is removed. Animate in the view instead:

```swift
// before, in the reducer
return .send(.loaded(items)).animation(.spring())

// after, in the view
List(store.state.items) { item in
    ItemRow(item: item)
}
.animation(.spring(), value: store.state.items)
```

See [SwiftUI](#swiftui).

## License

MIT — see [LICENSE](LICENSE).
