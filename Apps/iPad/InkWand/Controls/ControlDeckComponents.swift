import InkWandCore
import SwiftUI

enum ControlDeckMetrics {
    static let outerRadius: CGFloat = 24
    static let innerRadius: CGFloat = 16
    static let optionsButtonWidth: CGFloat = 84
    /// Tappable shape of one deck button. The glass is drawn as a background, so without
    /// an explicit content shape SwiftUI only hit-tests the icon/text inside the frame.
    static let buttonShape = RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
}

struct PadButton: View {
    let systemName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 64, maxHeight: .infinity)
                .contentShape(ControlDeckMetrics.buttonShape)
                .inkWandGlass(cornerRadius: ControlDeckMetrics.innerRadius, interactive: true)
        }
        .buttonStyle(.plain)
        .contentShape(ControlDeckMetrics.buttonShape)
    }
}

struct ToolPadButton: View {
    let systemName: String
    let label: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        button
            .buttonStyle(.plain)
    }

    private var button: some View {
        Button(action: action) {
            VStack(spacing: 16) {
                Image(systemName: systemName)
                    .font(.system(size: 18, weight: .semibold))
                    .frame(height: 20)

                Circle()
                    .fill(isActive ? .cyan.opacity(0.86) : .white.opacity(0.18))
                    .frame(width: 5, height: 5)
            }
            .foregroundStyle(isActive ? .white : .white.opacity(0.72))
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 64, maxHeight: .infinity)
            .contentShape(ControlDeckMetrics.buttonShape)
            .inkWandGlass(
                cornerRadius: ControlDeckMetrics.innerRadius,
                tint: isActive ? .cyan.opacity(0.42) : nil,
                interactive: true
            )
            .accessibilityLabel(label)
        }
        .contentShape(ControlDeckMetrics.buttonShape)
    }
}

struct StatusOptionsModule: View {
    let color: Color
    let stateText: String
    let transport: String

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(height: 18)

                Text(L("OPTIONS"))
                    .font(.system(size: 7, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)

                Capsule()
                    .fill(.cyan.opacity(0.78))
                    .frame(width: 22, height: 2)
            }
            .foregroundStyle(.white.opacity(0.82))
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 5, height: 5)
                    .shadow(color: color.opacity(0.55), radius: 3)

                Text(transport)
                    .font(.system(size: 7, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
            }
            .frame(maxWidth: .infinity)
            .padding(.all, 8)
        }
        .frame(width: ControlDeckMetrics.optionsButtonWidth)
        .frame(minHeight: 64, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(format: L("%@, %@, options"), stateText, transport))
    }
}

struct ReadoutPanel: View {
    let title: String
    let value: String
    let footnote: String?
    let progress: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white.opacity(0.54))

            Text(value)
                .font(.system(size: 18, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(1)

            if let footnote {
                Text(footnote)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.64))
                    .lineLimit(1)
            }

            AccentMeter(progress: progress)
        }
        .frame(width: 76, alignment: .leading)
        .frame(minHeight: 64, maxHeight: .infinity)
        .padding(.horizontal, 10)
        .inkWandGlass(cornerRadius: ControlDeckMetrics.innerRadius, tint: .black.opacity(0.4))
    }
}

struct ControlOptionsPanel: View {
    @ObservedObject var connection: TabletConnection
    @Binding var mode: TabletConnectionMode
    @Binding var deviceMode: DeviceMode
    @Binding var showsControls: Bool
    @Binding var controlsPosition: ControlsPosition
    @ObservedObject private var language = LanguageStore.shared
    @State private var showsComputerManager = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlOptionsRow(
                title: L("Connection"),
                subtitle: L("Transport mode"),
                systemName: "antenna.radiowaves.left.and.right"
            ) {
                Picker(L("Connection"), selection: $mode) {
                    ForEach(TabletConnectionMode.allCases) { mode in
                        Label(mode.rawValue, systemImage: mode.symbolName)
                            .tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            ControlOptionsRow(
                title: L("Mode"),
                subtitle: L("Tablet or screen"),
                systemName: "rectangle.on.rectangle"
            ) {
                Picker(L("Mode"), selection: $deviceMode) {
                    ForEach(DeviceMode.allCases, id: \.self) { mode in
                        Label(deviceModeTitle(mode), systemImage: deviceModeSymbol(mode))
                            .tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            ControlOptionsRow(
                title: L("Computer"),
                subtitle: selectedComputerSubtitle,
                systemName: "desktopcomputer"
            ) {
                Button(L("Manage")) {
                    showsComputerManager = true
                }
            }

            ControlOptionsRow(
                title: L("Controls"),
                subtitle: showsControls ? L("Visible") : L("Hidden"),
                systemName: showsControls ? "rectangle.topthird.inset.filled" : "rectangle.topthird.inset"
            ) {
                Toggle(L("Show Controls"), isOn: $showsControls)
                    .labelsHidden()
            }

            ControlOptionsRow(
                title: L("Position"),
                subtitle: L("Deck placement"),
                systemName: "rectangle.3.group"
            ) {
                Picker(L("Position"), selection: $controlsPosition) {
                    ForEach(ControlsPosition.allCases) { position in
                        Label(position.localizedTitle, systemImage: position.symbolName)
                            .tag(position)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            ControlOptionsRow(
                title: L("Language"),
                subtitle: language.currentName,
                systemName: "globe"
            ) {
                Picker(L("Language"), selection: $language.code) {
                    ForEach(language.choices) { choice in
                        Text(choice.name).tag(choice.code)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        }
        .padding(16)
        .sheet(isPresented: $showsComputerManager) {
            ComputerManagerSheet(connection: connection)
        }
    }

    private var selectedComputerSubtitle: String {
        guard let selectedServerID = connection.selectedServerID else {
            return L("Not selected")
        }
        return connection.trustedServerName(id: selectedServerID) ?? L("Selected")
    }

    private func deviceModeTitle(_ mode: DeviceMode) -> String {
        switch mode {
        case .graphicsTablet:
            return L("Graphics tablet")
        case .graphicsDisplay:
            return L("Graphics screen")
        }
    }

    private func deviceModeSymbol(_ mode: DeviceMode) -> String {
        switch mode {
        case .graphicsTablet:
            return "pencil.tip"
        case .graphicsDisplay:
            return "rectangle.on.rectangle"
        }
    }
}

struct ComputerManagerSheet: View {
    @ObservedObject var connection: TabletConnection
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(L("Authorized Computers")) {
                    if connection.trustedServers.isEmpty {
                        Text(L("No computers authorized yet."))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(connection.trustedServers) { server in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label(server.name, systemImage: selectedIcon(for: server))
                                    Spacer()
                                    if connection.selectedServerID == server.peerID {
                                        Text(L("Selected"))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                HStack {
                                    Button(L("Connect")) {
                                        connection.reconnectToTrustedServer(id: server.peerID)
                                        dismiss()
                                    }
                                    .buttonStyle(.borderedProminent)

                                    Button(L("Forget"), role: .destructive) {
                                        connection.forgetTrustedServer(id: server.peerID)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section(L("Nearby Computers")) {
                    if connection.discoveredServers.isEmpty {
                        Text(L("No InkWand Server found on this Wi-Fi network."))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(connection.discoveredServers) { server in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(server.name)
                                    Text(connection.isTrusted(server) ? L("Already authorized") : L("Tap to request access"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(connection.isTrusted(server) ? L("Connect") : L("Request")) {
                                    connection.connectToServer(server)
                                    dismiss()
                                }
                            }
                        }
                    }
                }

                if !connection.trustedServers.isEmpty {
                    Section {
                        Button(L("Forget All Computers"), role: .destructive) {
                            connection.forgetAllTrustedServers()
                        }
                    }
                }
            }
            .navigationTitle(L("Computers"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Done")) {
                        dismiss()
                    }
                }
            }
        }
    }

    private func selectedIcon(for server: TrustedPeer) -> String {
        connection.selectedServerID == server.peerID ? "checkmark.circle.fill" : "desktopcomputer"
    }
}

struct ControlOptionsRow<Control: View>: View {
    let title: String
    let subtitle: String
    let systemName: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.cyan.opacity(0.86))
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            control()
        }
        .frame(minHeight: 38)
    }
}

struct AccentMeter: View {
    let progress: Double

    var body: some View {
        let clampedProgress = min(max(progress, 0), 1)

        ZStack(alignment: .leading) {
            Capsule()
                .fill(.white.opacity(0.22))
            Capsule()
                .fill(.cyan.opacity(0.82))
                .frame(width: max(4, 58 * clampedProgress))
        }
        .frame(width: 58, height: 2)
    }
}

struct DeckDivider: View {
    let color: Color
    let width: CGFloat

    init(color: Color = .white.opacity(0.08), width: CGFloat = 0.5) {
        self.color = color
        self.width = width
    }

    var body: some View {
        color
            .frame(width: width)
    }
}

#Preview("Pad buttons") {
    HStack(spacing: 12) {
        PadButton(systemName: "arrow.uturn.backward") {}
        ToolPadButton(systemName: "pencil.tip", label: "PEN", isActive: true) {}
        ToolPadButton(systemName: "eraser", label: "ERASE", isActive: false) {}
        StatusOptionsModule(color: .green, stateText: "Connected", transport: "Wi-Fi")
    }
    .frame(width: 380, height: 84)
    .padding()
    .background(Color.black)
    .preferredColorScheme(.dark)
}

#Preview("Readout panel") {
    ReadoutPanel(
        title: "PRESSURE",
        value: "74%",
        footnote: "TILT 18°",
        progress: 0.74
    )
    .padding()
    .background(Color.black)
    .preferredColorScheme(.dark)
}

#Preview("Options row") {
    VStack(alignment: .leading, spacing: 14) {
        ControlOptionsRow(
            title: L("Connection"),
            subtitle: L("Transport mode"),
            systemName: "antenna.radiowaves.left.and.right"
        ) {
            Picker("Connection", selection: .constant(TabletConnectionMode.auto)) {
                ForEach(TabletConnectionMode.allCases) { mode in
                    Label(mode.rawValue, systemImage: mode.symbolName)
                        .tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
        }

        ControlOptionsRow(
            title: L("Controls"),
            subtitle: L("Visible"),
            systemName: "rectangle.topthird.inset.filled"
        ) {
            Toggle("Show Controls", isOn: .constant(true))
                .labelsHidden()
        }
    }
    .padding()
    .frame(width: 420)
    .preferredColorScheme(.dark)
}
