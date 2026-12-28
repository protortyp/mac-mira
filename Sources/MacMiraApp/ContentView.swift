import SwiftUI
import MacMiraCore

struct ContentView: View {
    @StateObject private var controller = CastingController()
    @State private var previewController = TVPreviewWindowController()
    @State private var showLog = false
    @State private var renamingSinkID: String?
    @State private var renameDraft: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    tvSection
                    sourceSection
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
        .onChange(of: controller.virtualDisplayID) { _, newID in
            if let id = newID {
                Task {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    previewController.show(displayID: id)
                }
            } else {
                previewController.close()
            }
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
                Text("TV")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !controller.tvQuery.isEmpty {
                    Button("Clear") {
                        controller.tvQuery = ""
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Filter by name, IP, hostname, or MAC — or type any TV IP", text: $controller.tvQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )

            VStack(spacing: 0) {
                let rows = controller.filteredSinks
                if rows.isEmpty {
                    if let directIP = controller.directIPCandidate {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(Color.primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Direct IP: \(directIP)")
                                    .font(.system(size: 13, weight: .medium))
                                Text("Auto-detects DLNA or Miracast on \(directIP)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.06))
                    } else if controller.sinks.isEmpty {
                        Text("Searching for DLNA and Miracast TVs on this Wi-Fi...")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    } else {
                        Text("No discovered TV matches \"\(controller.tvQuery)\". Enter a full IP (e.g. 192.168.1.50) to connect directly.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                } else {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, sink in
                        SinkRow(
                            sink: sink,
                            title: controller.displayTitle(for: sink),
                            hasNickname: controller.nickname(for: sink) != nil,
                            isSelected: controller.selectedSinkID == sink.id,
                            isRenaming: renamingSinkID == sink.id,
                            renameDraft: $renameDraft,
                            onSelect: { controller.selectSink(sink.id) },
                            onStartRename: {
                                renameDraft = controller.nickname(for: sink) ?? ""
                                renamingSinkID = sink.id
                            },
                            onCommitRename: {
                                controller.setNickname(renameDraft, for: sink)
                                renamingSinkID = nil
                            },
                            onCancelRename: {
                                renamingSinkID = nil
                            }
                        )
                        if index < rows.count - 1 {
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

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("What to share")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                Spacer()

                Picker("", selection: $controller.shareMode) {
                    ForEach(CastingController.ShareMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 156)
                .onChange(of: controller.shareMode) { _, _ in
                    Task {
                        await controller.refreshSources()
                        await controller.applySelectionChangeLive()
                    }
                }

                Button("Refresh") {
                    Task { await controller.refreshSources() }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                if controller.shareMode == .desktop {
                    desktopRows
                } else {
                    windowRows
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

    @ViewBuilder
    private var desktopRows: some View {
        if controller.displays.isEmpty {
            Text("Grant Screen Recording permission, then click Refresh.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        } else {
            ForEach(Array(controller.displays.enumerated()), id: \.element.id) { index, display in
                DisplayRow(
                    display: display,
                    isSelected: controller.selectedDisplayID == display.id,
                    onSelect: { controller.selectDisplay(display.id) },
                    onPreviewVirtual: display.isVirtual ? { previewController.show(displayID: display.id) } : nil,
                    onRemoveVirtual: display.isVirtual ? {
                        previewController.close()
                        controller.removeVirtualDisplay()
                    } : nil
                )
                if index < controller.displays.count - 1 || !controller.virtualDisplayActive {
                    Divider().padding(.leading, 14)
                }
            }
        }

        if !controller.virtualDisplayActive {
            Button {
                controller.createVirtualDesktop()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Create Extended TV Desktop")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                        Text("Adds a 2nd virtual monitor so you can drag windows to the TV and keep using your Mac")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var windowRows: some View {
        if controller.windows.isEmpty {
            Text("No shareable application windows found.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        } else {
            ForEach(Array(controller.windows.prefix(12).enumerated()), id: \.element.id) { index, win in
                WindowRow(
                    window: win,
                    isSelected: controller.selectedWindowID == win.id,
                    onSelect: { controller.selectWindow(win.id) }
                )
                if index < min(controller.windows.count, 12) - 1 {
                    Divider().padding(.leading, 14)
                }
            }
        }
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stream")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 10) {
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

                HStack {
                    Text("Audio")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $controller.audioMode) {
                        ForEach(CastingController.AudioMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }

                if controller.selectedSink?.transport.isDLNA != true {
                    Divider()

                    Toggle("Send SESSION_REQUEST before SOURCE_READY", isOn: $controller.sendSessionRequestFirst)
                        .font(.system(size: 12))
                        .toggleStyle(.checkbox)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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
                .disabled(!controller.canConnect)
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
    let title: String
    let hasNickname: Bool
    let isSelected: Bool
    let isRenaming: Bool
    @Binding var renameDraft: String
    let onSelect: () -> Void
    let onStartRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if isRenaming {
                TextField("Label (e.g. Room 803)", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit(onCommitRename)
                Button("Save", action: onCommitRename)
                    .buttonStyle(.borderedProminent)
                    .tint(.primary)
                    .controlSize(.small)
                Button("Cancel", action: onCancelRename)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Button(action: onSelect) {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 14))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if hasNickname {
                                    Text(sink.cleanDisplayName)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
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
                }
                .buttonStyle(.plain)

                Button("Rename", action: onStartRename)
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isSelected ? Color.primary.opacity(0.06) : Color.clear)
    }

    private var metadataLine: String {
        var parts: [String] = [sink.transport.label, sink.displayAddress]
        if let host = sink.cleanHostname, host != sink.ipv4 {
            parts.append(host)
        }
        if let mac = sink.displayMAC {
            parts.append(mac)
        }
        return parts.joined(separator: "  ")
    }
}

private struct DisplayRow: View {
    let display: CaptureTarget
    let isSelected: Bool
    let onSelect: () -> Void
    let onPreviewVirtual: (() -> Void)?
    let onRemoveVirtual: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(display.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(display.subtitle)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onPreviewVirtual {
                Button("Preview") {
                    onPreviewVirtual()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if let onRemoveVirtual {
                Button("Remove") {
                    onRemoveVirtual()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isSelected ? Color.primary.opacity(0.06) : Color.clear)
    }
}

private struct WindowRow: View {
    let window: WindowTarget
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(window.displayTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(window.width)x\(window.height)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(isSelected ? Color.primary.opacity(0.06) : Color.clear)
        }
        .buttonStyle(.plain)
    }
}
