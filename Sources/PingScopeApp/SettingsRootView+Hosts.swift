import AppKit
import PingScopeCore
import SwiftUI

extension SettingsRootView {
    var hosts: some View {
        SettingsPane {
            SettingsSection("Monitored Hosts") {
                HStack(spacing: 10) {
                    Text("\(model.configuredHosts.count) configured")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.hosts.count")
                    Spacer()
                    Button {
                        model.addDefaultGatewayHost()
                    } label: {
                        Label("Default Gateway", systemImage: "network")
                    }
                    .disabled(model.gatewayDetectionText == "Detecting...")
                    Button {
                        model.useStarlinkDishPreset()
                    } label: {
                        Label("Starlink", systemImage: "dot.radiowaves.left.and.right")
                    }
                    Button {
                        model.beginAddingHost()
                    } label: {
                        Label("Add Host", systemImage: "plus")
                    }
                    .keyboardShortcut("n", modifiers: [.command])
                    .accessibilityIdentifier("settings.hosts.add")
                }
                .controlSize(.small)

                if let gateway = model.gatewayDetectionText {
                    Text(gateway)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LiveHostSettingsList(
                    liveDisplay: model.liveDisplay,
                    hosts: model.configuredHosts,
                    selectedHostID: model.editingHostID,
                    primaryHostID: model.configuredPrimaryHostID,
                    onSelect: model.selectHostForEditing,
                    onMakePrimary: model.setPrimaryHost,
                    onDelete: { hostID in
                        pendingDeleteHost = model.configuredHosts.first { $0.id == hostID }
                    }
                )
            }

            if model.isCreatingHost || model.editingHostID != nil {
                SettingsSection(model.editingHostID == nil ? "Add Host" : "Edit Host") {
                    hostEditor.id(model.draftHostID)
                }
            }
        }
    }

    private var hostEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 14) {
                    SettingsField("Name") {
                        TextField("Name", text: $model.draftHostName)
                            .accessibilityIdentifier("settings.hostEditor.name")
                            .frame(maxWidth: .infinity)
                    }
                    SettingsField("Address") {
                        TextField("Address", text: $model.draftHostAddress)
                            .accessibilityIdentifier("settings.hostEditor.address")
                            .frame(maxWidth: .infinity)
                    }
                }

                HStack(alignment: .top, spacing: 14) {
                    SettingsField("Method") {
                        Picker("Method", selection: Binding(
                            get: { model.draftPreservedForeignMethodRawValue ?? model.draftMethod.rawValue },
                            set: { if let method = PingMethod(rawValue: $0) { model.applyDraftMethod(method) } }
                        )) {
                            if let raw = model.draftPreservedForeignMethodRawValue {
                                Text(model.draftHost.methodDisplayName).tag(raw)
                            }
                            ForEach(model.methodsForCurrentBuild, id: \.self) { method in
                                Text(method.rawValue.uppercased()).tag(method.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(width: model.draftPreservedForeignMethodRawValue == nil ? 100 : 175)
                    }
                    SettingsField("Port") {
                        TextField("Port", value: $model.draftPort, format: .number.grouping(.never))
                            .frame(width: 84)
                            .disabled(model.draftMethod == .icmp)
                    }
                    Toggle("Enabled", isOn: $model.draftIsEnabled)
                        .toggleStyle(.checkbox)
                        .padding(.top, 18)
                    Spacer(minLength: 0)
                }

                SettingsField("Appearance") {
                    HStack(spacing: 10) {
                        ColorPicker("Host Color", selection: displayColorSelection, supportsOpacity: false)
                            .labelsHidden()
                        Circle()
                            .fill(resolvedDraftDisplayColor)
                            .frame(width: 16, height: 16)
                        Text(model.draftDisplayColor == nil ? "Automatic Color" : "Custom Color")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Use Automatic Color") {
                            var editor = displayColorEditor
                            editor.useAutomatic()
                            model.draftDisplayColor = editor.displayColor
                        }
                        .disabled(model.draftDisplayColor == nil)
                    }
                }

                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if model.showsAdvancedHostFields && !model.draftNumberWarnings.isEmpty { return }
                    model.showsAdvancedHostFields.toggle()
                } label: {
                    Label(model.showsAdvancedHostFields ? "Hide Advanced" : "Show Advanced", systemImage: model.showsAdvancedHostFields ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                if model.showsAdvancedHostFields {
                    VStack(alignment: .leading, spacing: 10) {
                        SettingsField("Notifications") {
                            Picker("Notifications", selection: Binding(
                                get: { model.draftNotificationPolicy },
                                set: { model.applyDraftNotificationPolicy($0) }
                            )) {
                                ForEach(HostNotificationPolicy.allCases, id: \.self) { policy in
                                    Text(policy.displayName).tag(policy)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                        }

                        SettingsField("Network role") {
                            Picker("Network role", selection: Binding(
                                get: { model.draftNetworkTier?.rawValue ?? Self.autoNetworkTierSelection },
                                set: { selection in
                                    model.applyDraftNetworkTier(
                                        selection == Self.autoNetworkTierSelection
                                            ? nil
                                            : NetworkTier(rawValue: selection)
                                    )
                            }
                        )) {
                            Text("Auto: \(model.draftHost.effectiveNetworkTier.settingsName)").tag(Self.autoNetworkTierSelection)
                            Divider()
                            ForEach(NetworkTier.allCases, id: \.self) { tier in
                                Text(tier.settingsName).tag(tier.rawValue)
                            }
                        }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                            Text(model.draftHost.effectiveNetworkTier.helpText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 340, alignment: .leading)
                        }

                        HStack(alignment: .top, spacing: 14) {
                            hostNumberField("Ping interval", value: $model.draftIntervalMilliseconds)
                            hostNumberField("Timeout", value: $model.draftTimeoutMilliseconds)
                            hostNumberField("Degraded at", value: $model.draftDegradedThresholdMilliseconds)
                        }

                        Stepper("Down after \(model.draftDownAfterFailures) failures", value: $model.draftDownAfterFailures, in: 1...10)
                            .frame(width: 190, alignment: .leading)
                    }
                }
            }

            if let field = model.draftNumberWarnings.keys.sorted().first,
               let message = model.draftNumberWarnings[field] {
                Text("\(field) needs review. \(message) Edit the field or press Return in it to confirm.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                if let result = model.draftTestResultText {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(result.hasPrefix("Failed") ? .red : .secondary)
                }
                Spacer()
                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    model.testDraftHost()
                } label: {
                    Label("Test", systemImage: "bolt")
                }
                .disabled(!model.canAddDraftHost || !model.draftNumberWarnings.isEmpty || model.isTestingDraftHost)
                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    guard model.draftNumberWarnings.isEmpty else { return }
                    displayColorEditor.save { displayColor in
                        model.draftDisplayColor = displayColor
                        model.addDraftHost()
                    }
                } label: {
                    Label(model.draftActionTitle, systemImage: model.editingHostID == nil ? "plus" : "checkmark")
                }
                .disabled(!model.canAddDraftHost || !model.draftNumberWarnings.isEmpty)
                .accessibilityIdentifier("settings.hostEditor.save")
                Button {
                    displayColorEditor.cancel {
                        model.clearDraftHost()
                    }
                } label: {
                    Label("Cancel", systemImage: "xmark")
                }
            }
            .controlSize(.small)
        }
    }

    private func hostNumberField(_ title: String, value: Binding<Double>) -> some View {
        let draftID = model.draftHostID
        return SettingsField(title) {
            UnitNumberField(value: Binding(
                get: { value.wrappedValue },
                set: { if draftID == model.draftHostID { value.wrappedValue = $0 } }
            ), unit: "ms", width: 78) { warning in
                guard draftID == model.draftHostID else { return }
                model.draftNumberWarnings[title] = warning
            }
        }
    }

    private static let autoNetworkTierSelection = "__auto_network_tier__"

    private var displayColorSelection: Binding<Color> {
        Binding(
            get: { resolvedDraftDisplayColor },
            set: { color in
                var editor = displayColorEditor
                if editor.selectOpaqueSRGB(NSColor(color).cgColor) {
                    model.draftDisplayColor = editor.displayColor
                }
            }
        )
    }

    private var resolvedDraftDisplayColor: Color {
        displayColorEditor.preview.swiftUIColor
    }

    private var displayColorEditor: HostDisplayColorEditorBinding {
        HostDisplayColorEditorBinding(
            hostID: model.draftHostID,
            displayColor: model.draftDisplayColor
        )
    }

}

private struct LiveHostSettingsList: View {
    @ObservedObject var liveDisplay: LiveDisplayModel
    let hosts: [HostConfig]
    let selectedHostID: UUID?
    let primaryHostID: UUID?
    let onSelect: (UUID) -> Void
    let onMakePrimary: (UUID) -> Void
    let onDelete: (UUID) -> Void

    var body: some View {
        LazyVStack(spacing: 8) {
            ForEach(hosts) { host in
                HostSettingsRow(
                    host: host,
                    isSelected: selectedHostID == host.id,
                    isPrimary: primaryHostID == host.id,
                    statusColor: Color(
                        statusColor: liveDisplay.snapshot.healthByHost[host.id]?.status.statusColor ?? .gray
                    ),
                    onSelect: { onSelect(host.id) },
                    onMakePrimary: { onMakePrimary(host.id) },
                    onDelete: { onDelete(host.id) }
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.hosts.row")
            }
        }
    }
}
