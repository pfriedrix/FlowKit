public import os

/// A shared logging system for FlowKit state management operations, on top of `os.Logger`.
///
/// ```swift
/// Logger.logLevel = .info
/// Logger.formatStyle = .short
/// ```
public struct Logger {
    
    public static let shared = Logger()
   
    private static let configLock = OSAllocatedUnfairLock(initialState: LoggerConfig())
        
    private let formatter = ActionFormatter()
    
    private let logger: os.Logger
    
    /// The current log level that determines which messages are actually logged.
    /// Thread-safe; can be changed at runtime.
    public static var logLevel: OSLogType {
       get {
           configLock.withLock { config in
               config.logLevel
           }
       }
       set {
           configLock.withLock { config in
               config.logLevel = newValue
           }
       }
   }
   
   /// The formatting style used for action logging. Thread-safe; can be changed at runtime.
   public static var formatStyle: ActionFormatter.FormatStyle {
       get {
           configLock.withLock { config in
               config.formatStyle
           }
       }
       set {
           configLock.withLock { config in
               config.formatStyle = newValue
           }
       }
   }
    
    private init() {
        logger = os.Logger(subsystem: "flow-kit", category: "store-events")
    }
    
    /// Logs an action dispatch event with configurable formatting.
    func action(_ action: @autoclosure () -> String) {
        let type = OSLogType.debug
        guard type.rawValue >= Self.logLevel.rawValue else {
            return
        }
        
        let message = formatter.format(action: action(), style: Self.formatStyle)
        logger.log(level: type, "\(message)")
    }
    
    /// Logs a debug-level message.
    func debug(_ message: @autoclosure () -> String) {
        let type = OSLogType.debug
        guard type.rawValue >= Self.logLevel.rawValue else {
            return
        }
        
        let msg = message()
        logger.log(level: type, "\(msg)")
    }
    
    /// Logs an informational message.
    func info(_ message: @autoclosure () -> String) {
        let type = OSLogType.info
        guard type.rawValue >= Self.logLevel.rawValue else {
            return
        }
        
        let msg = message()
        logger.log(level: type, "\(msg)")
    }
    
    /// Logs an error-level message.
    func error(_ message: @autoclosure () -> String) {
        let type = OSLogType.error
        guard type.rawValue >= Self.logLevel.rawValue else {
            return
        }
        
        let msg = message()
        logger.log(level: type, "\(msg)")
    }
    
    /// Logs a fault-level message.
    func fault(_ message: @autoclosure () -> String) {
        let type = OSLogType.fault
        guard type.rawValue >= Self.logLevel.rawValue else {
            return
        }
        
        let msg = message()
        logger.log(level: type, "\(msg)")
    }
}

extension Logger: Sendable { }
