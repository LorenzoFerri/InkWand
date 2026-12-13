import SwiftUI

enum ControlsPosition: String, CaseIterable, Identifiable {
    case top = "Top"
    case bottom = "Bottom"

    var id: String { rawValue }

    /// Shown in the deck picker; the raw value stays stable for storage.
    @MainActor
    var localizedTitle: String {
        switch self {
        case .top:
            return L("Deck at top")
        case .bottom:
            return L("Deck at bottom")
        }
    }

    var symbolName: String {
        switch self {
        case .top:
            return "rectangle.topthird.inset.filled"
        case .bottom:
            return "rectangle.bottomthird.inset.filled"
        }
    }

    var alignment: Alignment {
        switch self {
        case .top:
            return .top
        case .bottom:
            return .bottom
        }
    }
}
