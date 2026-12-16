import Foundation

enum DealPlacement {
    /// Shown on priority > 0 listings. Change to "Sponsored" later.
    static let featuredLabel = "Featured"
}

enum USDistanceFormat {
    /// Feet under 0.1 mi; otherwise one decimal mile.
    static func string(meters: Double) -> String {
        let miles = meters / 1609.344
        if miles < 0.1 {
            let feet = Int((meters * 3.28084).rounded())
            return "\(max(1, feet)) ft"
        }
        return String(format: "%.1f mi", miles)
    }
}
