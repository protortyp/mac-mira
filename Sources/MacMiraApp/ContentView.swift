import SwiftUI
import MacMiraCore

struct ContentView: View {
    @StateObject private var controller = CastingController()
    @State private var showManualIP = false
    @State private var showLog = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    tvSection
                    if showManualIP {
                        manualAddressSection
                    }
                    settingsSection
                    if showLog {
                        logSection
                    }
                }
                .padding(20)
            }

            Divider()
            footerBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            controller.startDiscovery()
        }
        .onDisappear {
            controller.stopDiscovery()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("MacMira")
                    .font(.system(size: 17, weight: .semibold))
                Text(controller.phase.label)
                    .font(.system(size: 12))
                    .foregroundStyle(statusColor)
            }

            Spacer()

            if case .streaming = controller.phase {
                Text(formattedStats)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Button("Rescan") {
                controller.startDiscovery()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var tvSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Nearby TVs")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(showManualIP ? "Hide IP entry" : "Enter IP") {
                    showManualIP.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                if controller.sinks.isEmpty {
                    Text("Searching for Miracast over Infrastructure displays on this Wi-Fi...")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(controller.sinks.enumerated()), id: \.element.id) { index, sink in
                        SinkRow(
                            sink: sink,
                            isSelected: controller.selectedSinkID == sink.id
                        ) {
                            controller.selectedSinkID = sink.id
                        }
                        if index < controller.sinks.count - 1 {
                            Divider().padding(.leading, 14)
                        }
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
        }
    }

    private var manualAddressSection: some View {
        HStack(spacing: 10) {
            TextField("TV IP address (e.g. 10.40.1.50)", text: $controller.manualHost)
                .textFieldStyle(.roundedBorder)
                .onChange(of: controller.manualHost) { _, newValue in
                    if !newValue.isEmpty {
                        controller.selectedSinkID = nil
                    }
                }
            TextField("Port", text: $controller.manualPort)
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
        }
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stream")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 10) {
                HStack {
                    Text("Display")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $controller.selectedDisplayID) {
                        if controller.displays.isEmpty {
                            Text("Primary Display").tag(UInt32?.none)
                        }
                        ForEach(controller.displays) { display in
                            Text(display.title).tag(Optional(display.id))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                }

                Divider()

                HStack {
                    Text("Resolution")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $controller.prefer1080p) {
                        Text("1080p").tag(true)
                        Text("720p").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                }

                Divider()

                HStack {
                    Text("Bitrate")
                        .font(.system(size: 13))
                    Spacer()
                    Text("\(controller.bitrateMbps) Mbps")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .trailing)
                    Slider(
                        value: Binding(
                            get: { Double(controller.bitrateMbps) },
                            set: { controller.bitrateMbps = Int($0.rounded()) }
                        ),
                        in: 2...16,
                        step: 1
                    )
                    .frame(width: 140)
                }

                Divider()

                Toggle("Share system audio", isOn: $controller.shareAudio)
                    .font(.system(size: 13))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                Divider()

                Toggle("Send SESSION_REQUEST before SOURCE_READY", isOn: $controller.sendSessionRequestFirst)
                    .font(.system(size: 12))
                    .toggleStyle(.checkbox)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Protocol log")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(controller.logs.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(height: 150)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                )
                .onChange(of: controller.logs.count) { _, count in
                    if count > 0 {
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            Button(showLog ? "Hide log" : "Show log") {
                showLog.toggle()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)

            Spacer()

            if controller.phase.isActive {
                Button("Stop sharing") {
                    controller.stopCasting()
                }
                .buttonStyle(.borderedProminent)
                .tint(.primary)
            } else {
                Button("Share screen") {
                    showLog = true
                    controller.connectToSelected()
                }
                .buttonStyle(.borderedProminent)
                .tint(.primary)
                .disabled(controller.selectedSinkID == nil && controller.manualHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var statusColor: Color {
        switch controller.phase {
        case .error: return .red
        case .streaming: return .primary
        default: return .secondary
        }
    }

    private var formattedStats: String {
        let mins = controller.elapsedSeconds / 60
        let secs = controller.elapsedSeconds % 60
        return String(format: "%02d:%02d  %.1f MB  %llu pkts", mins, secs, controller.megabytesSent, controller.packetsSent)
    }
}

private struct SinkRow: View {
    let sink: MiracastSink
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(sink.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(metadataLine)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if !sink.sessionAvailable {
                    Text("Busy")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(isSelected ? Color.primary.opacity(0.06) : Color.clear)
        }
        .buttonStyle(.plain)
    }

    private var metadataLine: String {
        var parts: [String] = [sink.displayAddress]
        if let mac = sink.p2pMAC {
            parts.append(mac)
        }
        if let ver = sink.protocolVersion {
            parts.append("v\(ver)")
        }
        return parts.joined(separator: "  ")
    }
}
