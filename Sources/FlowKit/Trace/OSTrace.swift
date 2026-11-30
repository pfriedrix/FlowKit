import os

/// `os.Logger` under a name that `Trace.os` doesn't hide: inside an extension of
/// ``Trace``, `os` means the static member.
typealias SystemLogger = os.Logger

extension Trace {
    /// How much of a store's data ``os(payloads:)`` shows outside the debugger.
    public enum Privacy: Sendable {
        /// Names show, data shows as `<private>` outside the debugger: `action load(<private>)`.
        case `private`

        /// Names and data show everywhere. For internal builds: the data may be a person's.
        case `public`
    }

    /// Writes to the system log, with the store's data private. The default trace.
    public static var os: Self {
        .os(payloads: .private)
    }

    /// Writes to the system log: subsystem `flow-kit`, the reducer's name as the category,
    /// and each line starting with the store's number, `#2 action load(id: 42)`.
    ///
    /// Names (actions, events, operations) are public. Data (their payloads, state,
    /// errors) is private unless `payloads` is ``Privacy/public``: outside the debugger
    /// it shows as `<private>`.
    ///
    /// | Entry | Level |
    /// |---|---|
    /// | an action or event, a request, an answer | info |
    /// | the state after the reducer, created, cancelled, released | debug |
    /// | a problem | error, a cycle of requests a fault |
    ///
    /// What the system doesn't keep isn't formatted, except the name of each action and
    /// event.
    public static func os(payloads privacy: Privacy) -> Self {
        let log = OSTrace(
            logger: SystemLogger(subsystem: "flow-kit", category: StoreID.name(of: R.self)),
            privacy: privacy
        )
        return Trace { entry, store in log.write(entry, store: store.number) }
    }
}

/// Writes the entries of a ``Trace/os(payloads:)`` trace.
struct OSTrace<R: Reducer>: Sendable {
    let logger: SystemLogger
    let privacy: Trace<R>.Privacy

    func write(_ entry: Trace<R>.Entry, store: Int) {
        switch entry {
        case let .created(state):
            line(.debug, store, "created ", data: String(describing: state))

        case let .received(message, state):
            let (kind, payload): (String, Any) = switch message {
            case let .action(action): ("action ", action)
            case let .event(event): ("event ", event)
            }
            // Split here, not in the line: a case without a payload would show an empty
            // private value as `refresh<private>`.
            let (name, data) = Self.split(String(describing: payload))
            if data.isEmpty {
                line(.info, store, kind + name)
            } else {
                line(.info, store, kind + name, data: data)
            }
            line(.debug, store, "state ", data: String(describing: state))

        case let .performed(operation, input), let .asked(operation, input):
            if let input {
                line(.info, store, "→ \(Self.name(of: operation))", data: "(\(input))")
            } else {
                line(.info, store, "→ \(Self.name(of: operation))")
            }

        case let .answered(operation, answer):
            switch answer {
            case let .answered(value):
                line(.info, store, "← \(Self.name(of: operation)): answered", data: "(\(value))")
            case .unanswered:
                line(.info, store, "← \(Self.name(of: operation)): unanswered")
            }

        case let .cancelled(id, found):
            line(.debug, store, found ? "cancelled " : "nothing in flight to cancel for ", data: "\(id)")

        case .released:
            line(.debug, store, "released")

        case let .problem(problem):
            write(problem, store: store)
        }
    }

    private func write(_ problem: Trace<R>.Problem, store: Int) {
        switch problem {
        case let .effectFailed(error):
            line(.error, store, "a .run effect threw and has no catch: ", data: "\(error)")
        case let .handlerStoreGone(operation):
            line(.error, store, "→ \(Self.name(of: operation)): not handled, a store its handler uses is gone")
        case let .replyAfterEnd(operation):
            line(.error, store, "← \(Self.name(of: operation)): the reply was used after the request had ended")
        case let .requestsTooDeep(limit):
            line(.fault, store, "requests are nested more than \(limit) deep, likely a cycle between stores")
        case let .loadFailed(error):
            line(.error, store, "failed to load state: ", data: "\(error)")
        case let .saveFailed(error):
            line(.error, store, "failed to save state: ", data: "\(error)")
        }
    }

    /// A line of names only, all public.
    private func line(_ level: OSLogType, _ store: Int, _ text: String) {
        logger.log(level: level, "#\(store) \(text, privacy: .public)")
    }

    /// A line of public names followed by data, private unless ``privacy`` is public.
    /// `data` is formatted only if the system keeps the line.
    private func line(
        _ level: OSLogType,
        _ store: Int,
        _ text: String,
        data: @autoclosure @escaping () -> String
    ) {
        // The privacy of a value in a log message has to be known when compiling.
        switch privacy {
        case .private:
            logger.log(level: level, "#\(store) \(text, privacy: .public)\(data(), privacy: .private)")
        case .public:
            logger.log(level: level, "#\(store) \(text, privacy: .public)\(data(), privacy: .public)")
        }
    }

    /// Splits the description of an action or event into its case name and its payload:
    /// `load(id: 42)` into `load` and `(id: 42)`, `refresh` into `refresh` and nothing.
    static func split(_ description: String) -> (name: String, data: String) {
        guard let open = description.firstIndex(of: "(") else { return (description, "") }
        return (String(description[..<open]), String(description[open...]))
    }

    /// The name of an operation without its root type: `\Requests.navigation.pop`
    /// becomes `navigation.pop`.
    static func name(of operation: AnyKeyPath) -> String {
        let full = String(describing: operation)
        guard let dot = full.firstIndex(of: ".") else { return full }
        return String(full[full.index(after: dot)...])
    }
}
