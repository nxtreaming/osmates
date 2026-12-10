import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A size the running guest did not show says why (ADR-0044); 3D acceleration changes only when shut down (ADR-0157),
// and so does HDR (ADR-0206). The number of displays changes at once while the machine runs, and a machine of one
// display says why it has one (ADR-0226). Custom… takes any size the machine's engine and system take, as `osmates vm
// resize` does. Only a machine with a display has the pane (ADR-0219).
struct DisplayPane: View {
    let model: MachineSettingsModel
    let screen: MachineSettingsHost.Screen?
    @State private var custom: CustomDisplaySize?

    // The Size picker's items: a size, or Custom…, which opens its sheet and keeps the size the machine has.
    private enum SizeChoice: Hashable {
        case size(DisplaySpec)
        case custom
    }

    var body: some View {
        if let display = model.configuration?.display {
            Form {
                Section {
                    Picker(selection: size(of: display)) {
                        ForEach(choices.sizes, id: \.self) { size in
                            Text(verbatim: CreatorWords.display(size)).tag(SizeChoice.size(size))
                        }
                        if let screen = choices.screen {
                            Text("This Mac’s Screen (\(CreatorWords.display(screen)))", bundle: .module)
                                .tag(SizeChoice.size(screen))
                        }
                        if let current = choices.current {
                            Text(verbatim: CreatorWords.display(current)).tag(SizeChoice.size(current))
                        }
                        Divider()
                        Text("Custom…", bundle: .module).tag(SizeChoice.custom)
                    } label: {
                        Text(MachineSettingsItem.displaySize.title)
                    }
                    .accessibilityIdentifier("settings.displaySize")
                    .settingsItem(.displaySize)
                    if model.offersRetina {
                        Toggle(
                            isOn: Binding(
                                get: { display.scale == 2 },
                                set: { retina in Task { await model.setRetina(retina) } })
                        ) {
                            Text(MachineSettingsItem.retina.title)
                        }
                        .accessibilityIdentifier("settings.retina")
                        .settingsItem(.retina)
                    }
                    SettingProblem(model.error(of: .display))
                    if let result = model.displayProblem {
                        Label {
                            Text(verbatim: MachineSettingsWords.display(result))
                        } icon: {
                            Image(systemName: Self.symbol(of: result))
                                .symbolRenderingMode(.multicolor)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("settings.displayResult")
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if model.isSuspended {
                            Text("“\(model.name)” is suspended. Resume it to change its display.", bundle: .module)
                        }
                        if model.offersRetina, model.configuration?.operatingSystem == .linux, model.offersDisplayCount
                        {
                            Text(
                                "With Retina, GNOME, KDE Plasma, and Hyprland draw at twice the size. Xfce keeps its size, so it looks small. Each display after the first draws at its screen’s scale, except on Xfce, which keeps one scale for every display.",
                                bundle: .module)
                        } else if model.offersRetina, model.configuration?.operatingSystem == .linux {
                            Text(
                                "With Retina, Hyprland draws at twice the size, and GNOME does with 3D acceleration on. Xfce keeps its size, so it looks small.",
                                bundle: .module)
                        } else if model.offersRetina {
                            Text("Windows takes a new scale the next time someone signs in.", bundle: .module)
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .disabled(model.applying.contains(.display) || model.isSuspended)
                if model.offersDisplayCount {
                    displaysSection
                } else if let reason = model.oneDisplayReason {
                    oneDisplaySection(reason)
                }
                if model.offersHighDynamicRange(screenShowsExtendedRange: screen?.showsExtendedRange == true) {
                    highDynamicRangeSection
                }
                if model.hasAcceleratedGraphics {
                    accelerationSection
                }
                if model.offersAppLaunchers {
                    appLaunchersSection
                }
            }
            .formStyle(.grouped)
            .sheet(isPresented: Binding(get: { custom != nil }, set: { if !$0 { custom = nil } })) {
                if let custom {
                    CustomDisplaySheet(model: model, size: custom)
                }
            }
        }
    }

    private var displaysSection: some View {
        Section {
            Picker(
                selection: Binding(
                    get: { model.displayCount },
                    set: { count in Task { await model.setDisplayCount(count) } })
            ) {
                ForEach(Array(MachineSettingsModel.displayCounts), id: \.self) { count in
                    Text(verbatim: count.formatted()).tag(count)
                }
            } label: {
                Text(MachineSettingsItem.displayCount.title)
            }
            .disabled(!model.isDisplayCountEditable || model.applying.contains(.displayCount))
            .accessibilityIdentifier("settings.displayCount")
            .settingsItem(.displayCount)
            SettingProblem(model.error(of: .displayCount))
        } footer: {
            Text(
                "Each display opens in its own window. A change applies at once while the machine runs.",
                bundle: .module
            )
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.displayCountFooter")
        }
    }

    private func oneDisplaySection(_ reason: OneDisplayReason) -> some View {
        Section {
            LabeledContent {
                Text(verbatim: 1.formatted())
            } label: {
                Text(MachineSettingsItem.displayCount.title)
            }
            .accessibilityIdentifier("settings.displayCount")
            .settingsItem(.displayCount)
        } footer: {
            Text(verbatim: MachineSettingsWords.oneDisplay(reason))
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.displayCountFooter")
        }
    }

    private var appLaunchersSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { model.appLaunchers },
                    set: { on in Task { await model.setAppLaunchers(on) } })
            ) {
                Text(MachineSettingsItem.appLaunchers.title)
            }
            .disabled(model.applying.contains(.appLaunchers))
            .accessibilityIdentifier("settings.appLaunchers")
            .settingsItem(.appLaunchers)
            SettingProblem(model.error(of: .appLaunchers))
        } footer: {
            Text(
                "Each app in the machine’s Start menu gets an app in the Applications folder, with its own Dock icon, that opens it in Mac windows of its own. Turning this off removes them.",
                bundle: .module
            )
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.appLaunchersFooter")
        }
    }

    private var highDynamicRangeSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { model.highDynamicRange },
                    set: { on in Task { await model.setHighDynamicRange(on) } })
            ) {
                Text(MachineSettingsItem.highDynamicRange.title)
            }
            .disabled(!model.isHardwareEditable || model.applying.contains(.highDynamicRange))
            .accessibilityIdentifier("settings.highDynamicRange")
            .settingsItem(.highDynamicRange)
            SettingProblem(model.error(of: .highDynamicRange))
        } footer: {
            Text(
                "Shows the guest’s HDR picture on this Mac’s screen in its full brightness. Shut the machine down to change this.",
                bundle: .module
            )
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.highDynamicRangeFooter")
        }
    }

    private var accelerationSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { model.acceleratedGraphics },
                    set: { on in Task { await model.setAcceleratedGraphics(on) } })
            ) {
                Text(MachineSettingsItem.acceleratedGraphics.title)
            }
            .disabled(
                !model.isHardwareEditable || model.applying.contains(.acceleratedGraphics)
                    || model.acceleratedGraphicsNeedsMacOS == .off
            )
            .accessibilityIdentifier("settings.acceleratedGraphics")
            .settingsItem(.acceleratedGraphics)
            SettingProblem(model.error(of: .acceleratedGraphics))
            if let note = model.acceleratedGraphicsNeedsMacOS {
                MacOSRefusal(MachineSettingsWords.acceleratedGraphics(note, desktop: model.isLinuxDesktop))
                    .accessibilityIdentifier("settings.acceleratedGraphicsNote")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if model.isWindows {
                        Text(
                            "Runs Direct3D 11 and Vulkan on the Mac’s GPU. Suspending the machine or taking a snapshot with memory restarts the GPU, and most open apps quit, as Windows’ own apps draw with it too. Turn it off if Windows shows a black or frozen screen; Windows then draws with its processors.",
                            bundle: .module
                        )
                    } else {
                        Text(
                            "Draws the display with the Mac’s GPU, with OpenGL ES 3.0. A machine with it on can’t be suspended or keep its memory in a snapshot.",
                            bundle: .module
                        )
                    }
                }
                .accessibilityIdentifier("settings.acceleratedGraphicsFooter")
                if let waits = MachineSettingsWords.accelerationWaits(model) {
                    Text(verbatim: waits)
                }
            }
            .foregroundStyle(.primary)
        }
    }

    private var choices: MachineSettingsModel.DisplayChoices {
        let screen =
            screen ?? MachineSettingsHost.Screen(width: 1440, height: 900, visibleWidth: 1440, visibleHeight: 875)
        return model.displayChoices(
            screenWidth: screen.width, screenHeight: screen.height, fittingWidth: screen.visibleWidth,
            fittingHeight: screen.visibleHeight)
    }

    // The choice of the machine's size, which the picker lists once.
    private func size(of display: DisplaySpec) -> Binding<SizeChoice> {
        let choices = self.choices
        let all = choices.sizes + [choices.screen, choices.current].compactMap(\.self)
        return Binding(
            get: { .size(all.first { $0.sameSize(as: display) } ?? display) },
            set: { choice in
                switch choice {
                case .size(let size):
                    Task { await model.setDisplay(width: size.width, height: size.height, scale: size.scale) }
                case .custom:
                    custom = model.customDisplaySize
                }
            })
    }

    private static func symbol(of result: DisplayResizeResult) -> String {
        if case .failed = result.outcome { "xmark.octagon.fill" } else { "exclamationmark.triangle.fill" }
    }
}

// Width and height in the machine's pixels, which say the sizes it takes; Change is off until they give one it takes
// and does not have.
public struct CustomDisplaySheet: View {
    private let model: MachineSettingsModel
    @State private var size: CustomDisplaySize
    @Environment(\.dismiss) private var dismiss

    public init(model: MachineSettingsModel, size: CustomDisplaySize) {
        self.model = model
        _size = State(initialValue: size)
    }

    public var body: some View {
        Form {
            Section {
                TextField(text: $size.width) {
                    Text("Width", bundle: .module)
                }
                .accessibilityIdentifier("settings.customDisplay.width")
                .onSubmit(change)
                TextField(text: $size.height) {
                    Text("Height", bundle: .module)
                }
                .accessibilityIdentifier("settings.customDisplay.height")
                .onSubmit(change)
                if let problem = size.problem, !size.width.isEmpty, !size.height.isEmpty {
                    Label {
                        Text(verbatim: MachineSettingsWords.customDisplay(problem))
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.customDisplay.problem")
                }
            } header: {
                Text("Custom Size", bundle: .module)
            } footer: {
                Text(verbatim: MachineSettingsWords.customDisplayLimits(size))
                    .foregroundStyle(.primary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 320, idealWidth: 400)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(action: change) {
                    Text("Change", bundle: .module)
                }
                .disabled(!size.canChange)
                .accessibilityIdentifier("settings.customDisplay.change")
            }
        }
        .accessibilityIdentifier("settings.customDisplay")
    }

    private func change() {
        guard size.canChange else { return }
        let size = size
        dismiss()
        Task { await model.setDisplay(size) }
    }
}
