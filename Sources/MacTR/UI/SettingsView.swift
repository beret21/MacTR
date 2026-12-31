// SettingsView.swift — Settings window (SwiftUI)
//
// Tabs: General | Display | Device | About

import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var diskVolumes: [DiskVolume] = []
    @State private var diskChoices = DiskSelection.selected

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                generalSettings
            }

            Tab("Display", systemImage: "display") {
                displaySettings
            }

            Tab("Device", systemImage: "cable.connector") {
                deviceSettings
            }

            Tab("About", systemImage: "info.circle") {
                aboutView
            }
        }
        .frame(width: 480, height: 420)
    }

    // MARK: - General Tab

    private var generalSettings: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at Login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        setLaunchAtLogin(newValue)
                    }
                Text("Requires .app bundle to work (not available in debug builds)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Refresh") {
                Picker("Interval", selection: $state.refreshInterval) {
                    Text("0.5s").tag(0.5)
                    Text("1.0s (default)").tag(1.0)
                    Text("2.0s").tag(2.0)
                }
                .onChange(of: state.refreshInterval) {
                    state.applySettings()
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Display Tab

    private var displaySettings: some View {
        Form {
            Section("Display Set") {
                Picker("Active Set", selection: $state.currentSet) {
                    ForEach(DisplaySet.allCases) { set in
                        Text(set.rawValue).tag(set)
                    }
                }
                .onChange(of: state.currentSet) {
                    state.applySettings()
                }
            }

            Section("Brightness") {
                HStack {
                    Slider(value: brightnessBinding, in: 1...10, step: 1) {
                        Text("Level")
                    }
                    Text("\(state.brightness)")
                        .monospacedDigit()
                        .frame(width: 24)
                }
                .onChange(of: state.brightness) {
                    state.applySettings()
                }
                Text("1 = original, 10 = maximum")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Disk") {
                // Checkbox per external volume; display order = order of choosing.
                ForEach(diskVolumes.filter { !$0.isRoot }) { vol in
                    Toggle(diskLabel(vol), isOn: diskBinding(vol.uuid, name: vol.name))
                }
                // Chosen drives that are unplugged stay listed so the choice survives.
                ForEach(diskChoices.filter { c in !diskVolumes.contains { $0.uuid == c.uuid } },
                        id: \.uuid) { c in
                    Toggle("\(c.name) (연결 안 됨)", isOn: diskBinding(c.uuid, name: c.name))
                }
                if diskVolumes.filter({ !$0.isRoot }).isEmpty && diskChoices.isEmpty {
                    Text("연결된 외장 디스크가 없습니다.").foregroundStyle(.secondary)
                }
                Text("내장 디스크는 항상 표시합니다. 외장 1대는 게이지로, 2대는 목록으로 함께 "
                     + "나오고, 3대 이상이면 5초마다 번갈아 보여 줍니다. 연결이 끊기면 "
                     + "'Not connected'로 표시합니다. I/O의 Ext는 고른 외장 디스크의 합계입니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .onAppear { diskVolumes = DiskSelection.availableVolumes() }
            .onReceive(NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.didMountNotification)) { _ in
                diskVolumes = DiskSelection.availableVolumes()
            }
            .onReceive(NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.didUnmountNotification)) { _ in
                diskVolumes = DiskSelection.availableVolumes()
            }
            Section("Rotation") {
                Toggle("Rotate 180°", isOn: $state.rotateDisplay)
                    .onChange(of: state.rotateDisplay) {
                        state.applySettings()
                    }
                Text("Enable if display appears upside down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Device Tab

    private var deviceSettings: some View {
        Form {
            Section("Connection") {
                LabeledContent("Status") {
                    HStack {
                        Circle()
                            .fill(state.isConnected ? .green : .red)
                            .frame(width: 8, height: 8)
                        Text(state.isConnected ? "Connected" : "Disconnected")
                    }
                }

                if let info = state.deviceInfo {
                    LabeledContent("Resolution", value: "\(info.width) × \(info.height)")
                    LabeledContent("PM / SUB / FBL", value: "\(info.pm) / \(info.sub) / \(info.fbl)")
                    LabeledContent("PID", value: String(format: "0x%04X", info.pid))
                }

                if !state.isConnected {
                    Button("Reconnect") {
                        state.connect()
                    }
                }
            }

            Section("Statistics") {
                LabeledContent("Frames Sent", value: "\(state.frameCount)")
                LabeledContent("Last Frame", value: "\(state.lastFrameSize / 1024) KB")
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - About Tab

    private var aboutView: some View {
        VStack(spacing: 12) {
            Image(systemName: "display")
                .font(.system(size: 48))
                .foregroundStyle(.blue)

            Text("MacTR")
                .font(.title)
                .fontWeight(.semibold)

            Text("macOS driver for Thermalright Trofeo Vision 9.16 LCD")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Divider().frame(width: 200)

            VStack(spacing: 4) {
                Text("Built with Swift 6.3 + libusb")
                Text("Protocol: LY Bulk (thermalright-trcc-linux)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Spacer()
        }
        .padding()
    }

    // MARK: - Helpers

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            log("[Settings] Launch at login: \(error.localizedDescription)")
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func diskBinding(_ uuid: String, name: String) -> Binding<Bool> {
        Binding(
            get: { diskChoices.contains { $0.uuid == uuid } },
            set: { on in
                diskChoices.removeAll { $0.uuid == uuid }
                if on { diskChoices.append(.init(uuid: uuid, name: name)) }
                DiskSelection.setSelected(diskChoices)
            })
    }

    private func diskLabel(_ vol: DiskVolume) -> String {
        let size = vol.totalGB >= 1000 ? String(format: "%.1f TB", vol.totalGB / 1000)
                                       : String(format: "%.0f GB", vol.totalGB)
        return "\(vol.name) · \(size)"
    }

    private var brightnessBinding: Binding<Double> {
        Binding(
            get: { Double(state.brightness) },
            set: { state.brightness = Int($0) }
        )
    }
}
