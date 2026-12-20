import SwiftUI

// MARK: - Popover View

struct MenuBarPopoverView: View {
    @ObservedObject var controller: MenuBarController
    @StateObject private var updateChecker = UpdateChecker.shared
    @AppStorage(DefaultsKey.inputMethod)        private var inputMethod: String = "telex"
    @AppStorage(DefaultsKey.smartSwitchKey)     private var smartSwitchKey: Bool = true
    @AppStorage(DefaultsKey.uppercaseFirstChar) private var uppercaseFirstChar: Bool = false
    @AppStorage(DefaultsKey.macroEnabled)       private var macroEnabled: Bool = false
    @AppStorage(DefaultsKey.relaxedCoda)        private var relaxedCoda: Bool = false
    @AppStorage(DefaultsKey.modernOrthography)  private var modernOrthography: Bool = false
    @AppStorage(DefaultsKey.autoDisableOnNonLatinLayout) private var autoDisableOnNonLatinLayout: Bool = true
    @StateObject private var layoutMonitor = KeyboardLayoutMonitor.shared
    @ObservedObject private var sourceMode = InputSourceModeController.shared

    var body: some View {
        VStack(spacing: 0) {
            popoverHeader
            Divider()
            if updateChecker.hasUpdate {
                updateRow
                Divider().padding(.horizontal, 12)
            }
            languageToggle
            if sourceMode.canReselect {
                Button {
                    if controller.isVietnamese { sourceMode.selectIfNeeded() }
                    else { controller.toggle() }
                } label: {
                    Label("Chọn nguồn nhập UVie", systemImage: "keyboard")
                }
                .controlSize(.small)
                .padding(.bottom, 10)
            }
            Divider().padding(.horizontal, 12)
            inputMethodRow
            Divider().padding(.horizontal, 12)
            featureRows
            Divider()
            popoverFooter
        }
        .frame(width: 280)
        .tint(UVieTheme.accent)
    }

    // MARK: Header

    private var popoverHeader: some View {
        HStack(spacing: 8) {
            Text("UVie for Mac")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            Text(layoutMonitor.isUVieInputSourceActive ? "Nguồn nhập: UVie" : "v\(AppVersion.version)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(AppVersion.fullVersion)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: Update Row

    /// Shown only when a newer release exists, so updating does not require a
    /// detour through Settings → About.
    private var updateRow: some View {
        HStack(spacing: 8) {
            Text("Có bản mới v\(updateChecker.latestVersion ?? "")")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button { controller.startUpdate() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Cập nhật")
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(UVieTheme.accent, in: Capsule())
                .foregroundStyle(.white)
                .fixedSize()
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: Language Toggle

    private var languageToggle: some View {
        HStack(spacing: 8) {
            PopoverLangButton(label: "Tiếng Việt", flag: "VI", active: controller.isVietnamese) {
                if !controller.isVietnamese { controller.toggle() }
                else if sourceMode.canReselect { sourceMode.selectIfNeeded() }
            }
            PopoverLangButton(label: "English", flag: "EN", active: !controller.isVietnamese) {
                if controller.isVietnamese { controller.toggle() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: Input Method

    private var inputMethodRow: some View {
        HStack {
            Text("Kiểu gõ")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 1) {
                imPill("Telex", "telex")
                imPill("VNI",   "vni")
                imPill("Simple", "simpleTelex")
            }
            .padding(2)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func imPill(_ label: String, _ tag: String) -> some View {
        let active = inputMethod == tag
        return Button { inputMethod = tag } label: {
            Text(label)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .frame(width: 46, height: 22)
                .background(active ? UVieTheme.accent : .clear,
                             in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .disabled(!controller.isVietnamese)
    }

    // MARK: Feature Rows

    private var featureRows: some View {
        VStack(spacing: 0) {
            rowLabel("Tính năng")
            toggleRow("brain",                     "Nhớ ngôn ngữ từng ứng dụng",  $smartSwitchKey)
            toggleRow("textformat",                  "Viết hoa đầu câu",           $uppercaseFirstChar)
            toggleRow("character.textbox",           "Đặt dấu kiểu mới",            $modernOrthography)
            rowLabel("Gõ nhanh")
            toggleRow("g.circle",                    "Viết tắt phụ âm cuối",        $relaxedCoda)
            toggleRow("doc.text",                    "Gõ tắt",                      $macroEnabled)

            // Show when non-Latin layout detected
            if autoDisableOnNonLatinLayout && layoutMonitor.isNonLatinLayout {
                rowLabel("Bàn phím")
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
                        .frame(width: 16)
                    Text("Bàn phím không phải Latin, UVie tạm nghỉ")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
        }
    }

    private func rowLabel(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 9)
        .padding(.bottom, 2)
    }

    private func toggleRow(_ icon: String, _ label: String, _ binding: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(label)
                .font(.system(size: 12))
            Spacer()
            Toggle(label, isOn: binding)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture { binding.wrappedValue.toggle() }
    }

    // MARK: Footer

    private var popoverFooter: some View {
        HStack(spacing: 0) {
            footerBtn("gearshape", "Cài đặt") { controller.openSettings() }
            Divider().frame(height: 18)
            footerBtn("power", "Thoát")        { controller.quit() }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func footerBtn(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11))
                Text(label).font(.system(size: 12))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }
}
