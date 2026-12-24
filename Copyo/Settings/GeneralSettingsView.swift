import AppKit
import ServiceManagement
import SwiftUI

// MARK: - 通用

/// 通用页：启动 / 捕获两组照 v2 `Settings-general.dc.html`；「始终以纯文本复制」是既有功能，
/// 设计稿没画，单独成一小组放在捕获之后，不删。
struct GeneralSettingsView: View {
    @AppStorage("plainTextPaste") private var plainTextPaste = false
    @AppStorage(Preferences.showMenuBarIconKey) private var showMenuBarIcon = true
    @AppStorage(Preferences.captureEnabledKey) private var captureEnabled = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// 找回设置那句提示里要印当前快捷键；页面每次切进来都会重建，改完快捷键回来就是新值
    @State private var hotkeyDisplay = HotkeyConfig.load().displayString
    /// 探测出当前组合按下去 Copyo 收不到（被系统快捷键或别的 App 独占）时，这句防锁在门外的提示不能再教用户按它，
    /// 只留「在访达里再次打开」这条路（7.5.1，与菜单栏、面板空态同一口径）
    @State private var hotkeyWorks = (AppDelegate.shared?.hotkeyStatus ?? .active) == .active

    var body: some View {
        SettingsPage {
            SettingsHeader("Startup")
            SettingsGroup {
                SettingsToggleRow(title: Text("Launch Copymunk at login"), isOn: $launchAtLogin) {
                    SettingsTile(hex: "#34C759", symbol: "power")
                }
                SettingsSeparator()
                // 第八节第 11(a) 条：允许关掉菜单栏图标，但必须当场告诉用户怎么回来——
                // 再次打开 App → 面板 → 齿轮，这条路径已经存在
                SettingsToggleRow(title: Text("Show icon in menu bar"),
                                  subtitle: hotkeyWorks
                                      ? Text("When this is off, press \(hotkeyDisplay) or open Copymunk again in Finder to get back to Settings")
                                      : Text("When this is off, open Copymunk again in Finder to get back to Settings"),
                                  isOn: $showMenuBarIcon) {
                    SettingsTile(hex: "#8E8E93", symbol: "menubar.rectangle")
                }
            }

            SettingsHeader("Capture")
            SettingsGroup {
                // 系统不让读剪贴板时，说明换成怎么改回来（ClipboardAccess，与菜单栏、面板同一口径）
                let blocked = AppDelegate.shared?.clipboardAccess.stopsRecording == true
                SettingsToggleRow(title: Text("Record clipboard automatically"),
                                  subtitle: blocked
                                      ? Text(verbatim: ([ClipboardAccess.explanation] + ClipboardAccess.instructions).joinedSentences())
                                      : Text("Copymunk records in the background"),
                                  subtitleButton: blocked
                                      ? SettingsRowButton(title: Text("Open System Settings"), action: ClipboardAccess.openSystemSettings)
                                      : nil,
                                  isOn: $captureEnabled) {
                    if blocked {
                        SettingsTile(color: CopyoTheme.warning, symbol: "exclamationmark.triangle.fill")
                    } else {
                        SettingsTile(color: CopyoTheme.accent, symbol: "doc.on.clipboard")
                    }
                }
                SettingsSeparator()
                // 第八节第 11(b) 条：不做开关。ConcealedType / TransientType 的过滤在 ClipboardMonitor 里
                // 无条件生效，给一个能关的开关等于承诺了一个不存在的行为
                SettingsRow(title: Text("Ignore password managers"),
                            subtitle: Text("Content from 1Password and Keychain is never recorded"),
                            lead: { SettingsTile(hex: "#FF9F0A", symbol: "key.fill") },
                            trailing: { SettingsValue("Always on") })
            }

            SettingsGroup {
                // 第八节第 17 条：纯文本复制以 ⇧↩ 为准，界面只印 ⇧↩。这句原是组下的脚注（「按 ↩ 时生效」），
                // 单击复制之后不止 ↩ 一条路，挪进副标题省出一行，540 × 460 的窗口才放得下整页（2026-10-23）
                SettingsToggleRow(title: Text("Always copy as plain text"),
                                  subtitle: Text("Even when this is off, ⇧↩ copies as plain text"),
                                  isOn: $plainTextPaste) {
                    SettingsTile(hex: "#8E8E93", symbol: "doc.plaintext")
                }
            }

            // 「不代粘贴」这条硬约束的对外说明，不可删、不可改写成粘贴动作的说明（design-spec §04）。
            // 原句写「复制后把焦点交还原来的 App」，单击卡片复制时面板留着，那半句不再成立
            SettingsFooter("Copymunk only writes items back to the system clipboard — you press ⌘V yourself. It never pastes for you.")
        }
        .onChange(of: launchAtLogin) { _, enabled in
            // 回弹到系统实际状态时这里会再进来一次；状态已经一致就什么都不做，免得反复注册
            guard enabled != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 用户可能在系统设置 → 登录项里改过
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
