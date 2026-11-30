/// Formats a dispatched action for the log, in the style set by ``Logger/formatStyle``.
public struct ActionFormatter: Sendable {
    
    /// Formats an action string according to `style`:
    /// ```
    /// Original: "updateUser(name: \"John\", age: 30)"
    ///
    /// .full:        "Dispatching action: updateUser(name: \"John\", age: 30)"
    /// .short:       "Dispatching action: updateUser(name: \"John\", age: 30)"
    /// .abbreviated: "Dispatching action: updateUser"
    /// ```
    public func format(action: String, style: FormatStyle) -> String {
        switch style {
        case .full:
            return "Dispatching action: \(action)"
            
        case .short:
            // Extract action name (portion before first parenthesis)
            let abbreviation = action.split(separator: "(").first ?? Substring(action)
            let prefix = "Dispatching action: \(abbreviation)"

            // Limit additional content to prevent log spam
            let maxAdditionalLength = 32
            let remainingContent = action.dropFirst(abbreviation.count).prefix(maxAdditionalLength)
            
            let result = "\(prefix)\(remainingContent)"
            
            if action.count > abbreviation.count + maxAdditionalLength {
                return result + "..."
            }
            return result
            
        case .abbreviated:
            let abbreviation = action.split(separator: "(").first ?? Substring(action)
            return "Dispatching action: \(abbreviation)"
        }
    }
    
    /// Defines the available formatting styles for action logging.
    public enum FormatStyle: Sendable {
        /// Shows the complete action string including all parameters.
        case full
        
        /// Shows action name with truncated parameters (maximum 32 additional characters, then "...").
        case short
        
        /// Shows only the action name without any parameters.
        case abbreviated
    }
}
