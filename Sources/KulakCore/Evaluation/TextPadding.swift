import Foundation

/// Column padding for terminal tables.
///
/// Exists because `String(format: "%-16s", swiftString)` is undefined behaviour in
/// Swift: `%s` expects a C string pointer and passing a Swift String segfaults.
/// Padding is done here instead of reaching for printf.
public extension String {

    /// Pad or truncate to an exact display width, left aligned.
    func padded(to width: Int) -> String {
        if count == width { return self }
        if count > width { return String(prefix(width)) }
        return self + String(repeating: " ", count: width - count)
    }

    /// Pad or truncate to an exact display width, right aligned.
    func paddedLeft(to width: Int) -> String {
        if count == width { return self }
        if count > width { return String(prefix(width)) }
        return String(repeating: " ", count: width - count) + self
    }
}

public extension Double {
    /// Fixed-decimal string without going through printf.
    func fixed(_ places: Int) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.minimumFractionDigits = places
        f.maximumFractionDigits = places
        f.numberStyle = .decimal
        f.usesGroupingSeparator = false
        return f.string(from: NSNumber(value: self)) ?? "\(self)"
    }
}
