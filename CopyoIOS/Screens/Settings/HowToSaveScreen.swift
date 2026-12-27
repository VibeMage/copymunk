import SwiftUI

/// 怎样保存剪贴板（设计 04c）：三条平台允许的通道，各一张卡片。
struct HowToSaveScreen: View {
    /// 用 `item:` 推，不用 `isPresented:`，理由见 `HistoryScreen` 的 `guide`
    @State private var guide: Guide?
    private enum Guide { case quickSave }

    var body: some View {
        GuideScroll(spacing: 14) {
            GuideParagraph(text: String(localized: "iOS won't let apps read the clipboard in the background, so Copymunk only saves at these three moments."))
                .padding(.bottom, 6)

            // 设计 04c 画的是带横线的剪贴板。`doc.on.clipboard` 是历史页横幅的符号，
            // 这里再用一次会让两处看起来是同一件事
            GuideChannelCard(symbol: "list.clipboard",
                             symbolColor: CopyoTheme.accent,
                             tileBackground: CopyoTheme.tintBlue,
                             title: String(localized: "When you open Copymunk"),
                             message: String(localized: "Every time you open or come back to Copymunk it reads the current clipboard and saves it to your history. “Paste from Other Apps” has to be set to Allow.")) {
                // 先进 04d 的说明页而不是直接跳系统设置：没弹过授权框的用户在系统设置里
                // 找不到「从其他 App 粘贴」这一行（iOS 要 App 先请求过一次才显示），
                // 04d 讲清了这件事，页里也有跳系统设置的按钮
                NavigationLink {
                    AllowPasteGuideScreen()
                } label: {
                    InlineActionPill(title: String(localized: "Go to Settings"))
                }
                .buttonStyle(.plain)
            }

            GuideChannelCard(symbol: "square.and.arrow.up",
                             symbolColor: CopyoTheme.accent,
                             tileBackground: CopyoTheme.tintBlue,
                             title: String(localized: "Share sheet"),
                             // 分享面板里那一格显示的是扩展的 CFBundleDisplayName「Copyo」，
                             // 「保存到 Copyo」只是点进去之后的标题——照设计稿写，用户在面板里找不到这个名字
                             message: String(localized: "Select text or an image in any app, tap Share, then tap “Copymunk”. You can pick a Pinboard on the way in."))

            GuideChannelCard(symbol: "bolt.fill",
                             symbolColor: CopyoTheme.Brand.red,
                             tileBackground: CopyoTheme.tintRed,
                             title: String(localized: "Quick Save"),
                             message: quickSaveMessage) {
                Button {
                    guide = .quickSave
                } label: {
                    InlineActionPill(title: String(localized: "Set Up Quick Save"))
                }
                .buttonStyle(.plain)
            }

            GuideParagraph(text: String(localized: "Anything you copy on your Mac needs no action at all — it arrives here through iCloud."),
                           footnote: true)
                .padding(.top, 4)
        }
        .navigationTitle(String(localized: "How Copymunk Saves Clips"))
        .navigationDestination(item: $guide) { _ in
            QuickSaveGuideScreen()
        }
    }

    /// iPad 没有操作按钮，也没有轻点背面，一键保存那页在 iPad 上只剩控制中心一段，这里跟着说
    private var quickSaveMessage: String {
        UIDevice.current.userInterfaceIdiom == .pad
            ? String(localized: "After copying, tap the “Save Clipboard” button in Control Center. Copymunk opens and shows “Saved”.")
            : String(localized: "After copying, press the Action Button, double-tap the back of your iPhone, or tap the Control Center button. Copymunk opens and shows “Saved”.")
    }
}
