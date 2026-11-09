import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A size the running guest did not show says why (ADR-0044); 3D acceleration changes only when shut down (ADR-0157).
struct DisplayPane: View {
    let model: MachineSettingsModel
    let screen: MachineSettingsHost.Screen?

    var body: some View {
        if let display = model.configuration?.display {
            Form {
                Section {
                    Picker(selection: size(of: display)) {
                        ForEach(choices.sizes, id: \.self) { size in
                            Text(verbatim: CreatorWords.display(size)).tag(size)
                        }
                        if let screen = choices.screen {
                            Text("This Mac’s Screen (\(CreatorWords.display(screen)))", bundle: .module).tag(screen)
                        }
                        if let current = choices.current {
                            Text(verbatim: CreatorWords.display(current)).tag(current)
                        }
                    } label: {
                        Text("Size", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.displaySize")
                    if model.offersRetina {
                        Toggle(
                            isOn: Binding(
                                get: { display.scale == 2 },
                                set: { retina in Task { await model.setRetina(retina) } })
                        ) {
                            Text("Retina", bundle: .module)
                        }
                        .accessibilityIdentifier("settings.retina")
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
                        if model.offersRetina, model.configuration?.operatingSystem == .linux {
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
                if model.hasAcceleratedGraphics {
                    accelerationSection
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView {
                Label {
                    Text("No Display", bundle: .module)
                } icon: {
                    Image(systemName: "display")
                }
            } description: {
                Text("This machine has no display. Reach it with SSH.", bundle: .module)
            }
            .accessibilityIdentifier("settings.noDisplay")
        }
    }

    private var accelerationSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { model.acceleratedGraphics },
                    set: { on in Task { await model.setAcceleratedGraphics(on) } })
            ) {
                Text("3D Acceleration", bundle: .module)
            }
            .disabled(!model.isHardwareEditable || model.applying.contains(.acceleratedGraphics))
            .accessibilityIdentifier("settings.acceleratedGraphics")
            SettingProblem(model.error(of: .acceleratedGraphics))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    "Draws the display with the Mac’s GPU, with OpenGL ES 3.0. A machine with it on can’t be suspended or keep its memory in a snapshot.",
                    bundle: .module
                )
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
    private func size(of display: DisplaySpec) -> Binding<DisplaySpec> {
        let choices = self.choices
        let all = choices.sizes + [choices.screen, choices.current].compactMap(\.self)
        return Binding(
            get: { all.first { $0.sameSize(as: display) } ?? display },
            set: { size in
                Task { await model.setDisplay(width: size.width, height: size.height, scale: size.scale) }
            })
    }

    private static func symbol(of result: DisplayResizeResult) -> String {
        if case .failed = result.outcome { "xmark.octagon.fill" } else { "exclamationmark.triangle.fill" }
    }
}
