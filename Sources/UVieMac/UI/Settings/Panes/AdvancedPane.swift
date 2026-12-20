import SwiftUI

// MARK: - Advanced Pane

struct AdvancedPane: View {
    @AppStorage(DefaultsKey.autoDisableOnNonLatinLayout) private var autoDisableOnNonLatinLayout: Bool = false
    @AppStorage(DefaultsKey.inputSourceModeEnabled) private var inputSourceModeFlag: Bool = false
    @AppStorage(DefaultsKey.inputSourceStyle) private var inputSourceStyle: String = "plain"
    @AppStorage(DefaultsKey.engineEnabled) private var vietnameseEnabled = true
    @AppStorage(DefaultsKey.inputMethod) private var inputMethod = "telex"
    @State private var sample = ""
    @StateObject private var launchAtLogin = LaunchAtLoginManager.shared
    @ObservedObject private var inputSourceMode = InputSourceModeController.shared

    /// The toggle writes through the controller: enabling installs and
    /// selects the UVieIM input method, disabling deselects it.
    private var inputSourceToggle: Binding<Bool> {
        Binding(
            get: { inputSourceModeFlag },
            set: { inputSourceMode.setEnabled($0) }
        )
    }

    private var inputSourceStatusText: String {
        switch inputSourceMode.state {
        case .off: return "Đang dùng cách gõ thông thường. Bạn vẫn có thể gõ tiếng Việt với bàn phím ABC."
        case .installing: return "Đang cài và chọn nguồn nhập UVie…"
        case .active:
            return vietnameseEnabled
                ? "Đã chọn UVie và bật tiếng Việt. Để đổi ngôn ngữ, mở menu V/E."
                : "Đã chọn UVie nhưng đang ở chế độ tiếng Anh."
        case .standby: return "macOS đang dùng nguồn nhập khác. Chọn lại UVie để dùng chế độ này."
        case .failed(let message): return message
        case .unavailable: return "Không dùng được trong bản dev"
        }
    }

    private var typingExample: String {
        switch inputMethod {
        case "vni": return "VNI: gõ viet65 để được “việt”."
        case "simpleTelex": return "Simple Telex: gõ vieetj để được “việt”."
        default: return "Telex: gõ vieetj để được “việt”."
        }
    }

    var body: some View {
        PaneScroll {
            inputSourceSection
            PaneSection("Khởi động") {
                SettingsCard {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "power")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .center)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Mở UVie khi đăng nhập")
                                .font(.system(size: 13, weight: .medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(launchAtLogin.isAvailable
                                 ? "UVie tự chạy mỗi khi bạn bật máy."
                                 : "Chỉ dùng được với bản cài đặt chính thức.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Toggle("Mở UVie khi đăng nhập", isOn: $launchAtLogin.isEnabled)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .disabled(!launchAtLogin.isAvailable)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if launchAtLogin.isAvailable {
                            launchAtLogin.isEnabled.toggle()
                        }
                    }
                }
            }

            PaneSection("Bàn phím khác") {
                SettingsCard {
                    SToggleRow("globe",
                                "Tạm nghỉ khi dùng bàn phím không phải chữ Latin",
                                "Khi bạn chuyển sang bàn phím tiếng Nhật, Hàn, Nga..., UVie tự tắt để không làm sai chữ.",
                                $autoDisableOnNonLatinLayout)
                }
            }

            PaneSection("Quyền truy cập") {
                SettingsCard {
                    SActionRow("lock.shield",
                               "Quyền Trợ năng",
                               "Mở Cài đặt hệ thống để xem hoặc cấp lại quyền cho UVie.",
                               trailing: "arrow.up.right.square") {
                        AccessibilityChecker.openPrivacySettings()
                    }
                }
            }
        }
    }

    private var inputSourceSection: some View {
        PaneSection("Nguồn nhập macOS") {
            SettingsCard {
                SToggleRow("keyboard.badge.ellipsis",
                            "Dùng UVie làm nguồn nhập",
                            "Bật để chọn UVie, tắt để về bàn phím trước. Không cần thêm Telex của Apple.",
                            inputSourceToggle)
                SCardDivider()
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: inputSourceMode.state == .active ? "checkmark.circle" : "info.circle")
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    Text(inputSourceStatusText)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if inputSourceMode.canReselect {
                        Button("Chọn UVie") { inputSourceMode.selectIfNeeded() }
                            .fixedSize()
                    } else if inputSourceMode.state == .installing {
                        ProgressView().controlSize(.small)
                    } else if inputSourceMode.state == .active && !vietnameseEnabled {
                        Button("Bật tiếng Việt") { vietnameseEnabled = true }
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                if inputSourceModeFlag {
                    SCardDivider()
                    HStack(spacing: 12) {
                        Image(systemName: "textformat.alt")
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                        Text("Kiểu hiển thị")
                            .font(.system(size: 13, weight: .medium))
                        Spacer()
                        Picker("Kiểu hiển thị", selection: $inputSourceStyle) {
                            Text("Không gạch chân").tag("plain")
                            Text("Có gạch chân").tag("marked")
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 170)
                        .onAppear {
                            if inputSourceStyle == "direct" { inputSourceStyle = "plain" }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    if inputSourceMode.state == .active && vietnameseEnabled {
                        SCardDivider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(typingExample)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            TextField("Gõ thử tại đây", text: $sample)
                                .textFieldStyle(.roundedBorder)
                                .disableAutocorrection(true)
                                .accessibilityHint(Text(typingExample))
                                .onDisappear { sample = "" }
                        }
                        .padding(.leading, 50)
                        .padding(.trailing, 14)
                        .padding(.vertical, 11)
                    }
                } else if inputSourceMode.hasInstalledBundle {
                    SCardDivider()
                    HStack {
                        Spacer()
                        Button("Gỡ nguồn nhập UVie", role: .destructive) {
                            inputSourceMode.uninstall()
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
            }
        }
    }
}
