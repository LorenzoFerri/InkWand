import SwiftUI

extension View {
    @ViewBuilder
    func inkWandGlass(cornerRadius: CGFloat, tint: Color? = nil, interactive: Bool = false) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill((tint ?? .white).opacity(tint == nil ? 0.06 : 0.18))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(.white.opacity(0.12), lineWidth: 1)
                }
                .allowsHitTesting(false)
        }
    }
}
