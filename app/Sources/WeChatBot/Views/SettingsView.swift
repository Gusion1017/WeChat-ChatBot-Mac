import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 设置：通用 / 外观 / 更新 / Hook / OneBot / 数据与备份 / 关于。
struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(ToastCenter.self) private var toast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var category: SettingsCategory = .general
    @State private var hookAction: HookAction?
    @State private var showToken = false
    @State private var isWorking = false
    /// 最近一次 Hook 安装失败；用于把 App 管理权限等问题变成可操作提示。
    @State private var installFailure: HookError?
    /// 最近一次从备份还原失败；还原同样要写微信 App，App 管理拒绝时给同一条可操作提示。
    @State private var restoreFailure: HookError?
    @State private var progress: Double?
    @State private var progressMessage: String?
    @State private var sleepCenter = SleepPreventionCenter.shared
    /// 更新状态（可用更新徽标 / 深链到「更新」分类）。
    @State private var updateCenter = UpdateCenter.shared
    /// Hook 安装所需的 Xcode Command Line Tools 状态（值由环境检查卡回填）。
    @State private var commandLineToolsStatus: CommandLineToolsStatus?
    /// 登录项真实状态（从 LaunchAgent + launchd 读取，而不是只信配置里的偏好）。
    @State private var launchAtLoginStatus: LaunchAtLoginStatus?
    @State private var isUpdatingLaunchAtLogin = false
    @State private var launchAtLoginError: String?
    /// 导出配置前确认：默认隐藏 OneBot Token，避免误分享。
    @State private var isConfirmingConfigExport = false

    // 数据与备份：微信官方备份 / 数据占用统计 / 导出 / 清理
    @State private var backupService = BackupService()
    @State private var weChatBackupSnapshot: WeChatBackupSnapshot?
    @State private var dataStorageBreakdown: DataStorageBreakdown?
    @State private var runtimeLogCleanupPlan: BackupCleanupPlan?
    @State private var temporaryFilesCleanupPlan: BackupCleanupPlan?
    @State private var isScanningBackupData = false
    @State private var isWeChatBackupRunning = false
    @State private var isBackupCleanupRunning = false
    @State private var commandLineToolsReady: Bool?
    @State private var weChatBackupError: String?
    @State private var backupMaintenanceError: String?
    @State private var pendingWeChatBackupDelete: WeChatBackupEntry?
    @State private var pendingBackupCleanup: BackupCleanupPrompt?

    enum SettingsCategory: String, CaseIterable, Identifiable {
        case general
        case appearance
        case updates
        case hook
        case onebot
        case data
        case about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: "通用"
            case .appearance: "外观"
            case .updates: "更新"
            case .hook: "Hook"
            case .onebot: "OneBot"
            case .data: "数据与备份"
            case .about: "关于"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "paintbrush"
            case .updates: "arrow.triangle.2.circlepath"
            case .hook: "link"
            case .onebot: "network"
            case .data: "externaldrive"
            case .about: "info.circle"
            }
        }

        var tint: Color {
            switch self {
            case .general: .secondary
            case .appearance: Theme.violet
            case .updates: Theme.success
            case .hook: Theme.info
            case .onebot: Theme.accent
            case .data: Theme.info
            case .about: .secondary
            }
        }
    }

    private enum HookAction: String, Identifiable {
        case install
        case restore

        var id: String { rawValue }
    }

    /// 清理确认弹窗的三种来源；共用同一个 sheet(item:)。
    private struct BackupCleanupPrompt: Identifiable {
        enum Kind {
            case weChat(WeChatBackupCleanupPlan)
            case runtimeLogs(BackupCleanupPlan)
            case temporaryFiles(BackupCleanupPlan)
        }

        let id = UUID()
        let kind: Kind
    }

    var body: some View {
        VStack(spacing: 0) {
            GlassToolbar(title: "设置", subtitle: Lf("WeChat AI %@ · 配置保存在本机", appVersion)) { EmptyView() }

            if let persistError = store.lastPersistError {
                InlineNotice(
                    kind: .danger,
                    title: "设置未能保存",
                    message: Lf("%@。修改可能只在当前运行中生效，请检查磁盘空间与目录权限。", persistError)
                )
                .padding(.horizontal, Theme.pagePadding)
                .padding(.top, 8)
            }

            HStack(spacing: 0) {
                categorySidebar
                    .frame(width: 196)
                    .background(.ultraThinMaterial)

                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1)
                    .accessibilityHidden(true)

                ScrollView {
                    content
                        .padding(Theme.pagePadding)
                        .frame(maxWidth: 780, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(PageBackground())
        .onAppear {
            // 侧边栏 / 菜单栏 / 更新提示点「有新版本」后直接落到「更新」分类。
            if updateCenter.consumeUpdatePageFocus() {
                category = .updates
            }
            Task { await refreshLaunchAtLoginState() }
        }
        .onChange(of: updateCenter.wantsUpdatePageFocus) { _, wantsFocus in
            guard wantsFocus, updateCenter.consumeUpdatePageFocus() else { return }
            category = .updates
        }
        .confirmationDialog(
            "导出配置",
            isPresented: $isConfirmingConfigExport
        ) {
            Button(L("导出并隐藏 Token")) { exportConfiguration(includeToken: false) }
            Button(L("导出（含 Token）")) { exportConfiguration(includeToken: true) }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("配置文件包含通道与 OneBot 连接信息；分享给他人时请隐藏 Token。"))
        }
        .sheet(item: $hookAction) { action in
            switch action {
            case .install:
                ConfirmSheet(
                    title: "备份并安装 Hook",
                    message: "会修改官方微信的应用包并重新签名。请先完全退出微信。",
                    details: [
                        "先完整备份 /Applications/WeChat.app，再注入 Frida Gadget 并 ad-hoc 重签。",
                        "微信更新后需重新安装；小程序、自动更新等功能可能受影响。",
                        "只在本机运行，不改微信服务器数据；可从备份还原。",
                        "安装约需 1–2 分钟，期间请勿打开微信；完成后重新打开微信。"
                    ],
                    confirmTitle: "备份并安装"
                ) {
                    installHook()
                }
            case .restore:
                ConfirmSheet(
                    title: "还原官方微信",
                    message: "将使用安装 Hook 时创建的完整备份替换当前微信，并重新签名。",
                    details: [
                        "机器人会先停止，微信会被退出。",
                        "还原后需要重启微信；Hook 与 bridge 将不可用。",
                        "若备份不存在，操作会失败且不会修改微信。"
                    ],
                    confirmTitle: "还原备份"
                ) {
                    restoreBackup()
                }
            }
        }
        .sheet(item: $pendingWeChatBackupDelete) { entry in
            ConfirmSheet(
                title: "删除微信备份",
                message: Lf(
                    "将删除 %@ 的官方微信备份。",
                    entry.versionDisplay.isEmpty ? L("未知版本") : entry.versionDisplay
                ),
                details: [
                    Lf("文件 %@，占用 %@。", entry.fileName, BackupFormatting.bytes(entry.byteCount)),
                    "删除后无法用该版本备份还原微信；需要时可重新备份。"
                ],
                confirmTitle: "删除"
            ) {
                deleteWeChatBackup(entry)
            }
        }
        .sheet(item: $pendingBackupCleanup) { prompt in
            backupCleanupSheet(prompt)
        }
    }

    // MARK: Sidebar

    private var categorySidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            sidebarGroup("应用", items: [.general, .appearance, .updates])
            sidebarGroup("集成", items: [.hook, .onebot])
            sidebarGroup("数据", items: [.data, .about])
            Spacer()
            HStack(spacing: 5) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8))
                Text(L("配置、记忆与日志保存在本机"))
                    .font(.system(size: 9))
            }
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .padding(.top, 14)
        .padding(.horizontal, 8)
    }

    private func sidebarGroup(_ title: String, items: [SettingsCategory]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(title))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.leading, 8)
                .padding(.bottom, 2)
            ForEach(items) { item in
                Button {
                    category = item
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 16)
                            .foregroundStyle(category == item ? Color.accentColor : Color.secondary)
                        Text(L(item.title))
                            .font(.system(size: 12.5, weight: category == item ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 2)
                        if item == .updates, updateCenter.hasAvailableUpdate {
                            Text(L("新"))
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Theme.accent, in: Capsule())
                                .accessibilityLabel(L("有可用更新"))
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .background(
                        category == item ? Color.accentColor.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(category == item ? [.isSelected] : [])
            }
        }
    }

    // MARK: Content router

    @ViewBuilder
    private var content: some View {
        switch category {
        case .general: generalSettings
        case .appearance: appearanceSettings
        case .updates: SettingsUpdateSection()
        case .hook: hookSettings
        case .onebot: oneBotSettings
        case .data: dataSettings
        case .about: aboutSettings
        }
    }

    // MARK: General

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            SettingsSection(
                title: "启动与窗口",
                help: "启动时显示主窗口；关闭窗口后 App 继续在菜单栏运行；Dock 图标只在主窗口打开期间出现，菜单栏图标始终保留。"
            ) {
                SettingsRow(
                    title: "登录时启动",
                    subtitle: launchAtLoginSubtitle,
                    symbol: "power",
                    tint: launchAtLoginError == nil ? .secondary : Theme.warning
                ) {
                    if isUpdatingLaunchAtLogin {
                        ProgressView().controlSize(.mini)
                    } else {
                        Toggle(
                            L("登录时启动"),
                            isOn: Binding(
                                get: {
                                    launchAtLoginStatus?.isEnabled
                                        ?? store.settings.general.launchAtLogin
                                },
                                set: { setLaunchAtLogin($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!(launchAtLoginStatus?.isSupported ?? false))
                        .help(L("登录项由系统管理，可在「系统设置 → 通用 → 登录项」中关闭。"))
                    }
                }
                if let launchAtLoginError {
                    InlineNotice(kind: .warning, title: "登录项设置失败", message: launchAtLoginError)
                        .padding(12)
                } else if launchAtLoginStatus?.isStale == true {
                    InlineNotice(
                        kind: .info,
                        title: "登录项指向旧位置",
                        message: "App 已移动或重新安装。重新开启「登录时启动」即可更新路径。"
                    )
                    .padding(12)
                }
                SettingsDivider()
                SettingsRow(
                    title: "退出前确认",
                    subtitle: "机器人或 bridge 运行中退出时先确认",
                    symbol: "exclamationmark.circle",
                    tint: Theme.warning
                ) {
                    Toggle(L("退出前确认"), isOn: bind(\.general.confirmBeforeQuit))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            SettingsSection(
                title: "节能与睡眠",
                footer: "仅阻止系统空闲睡眠，不阻止合盖或手动睡眠。",
                help: "机器人运行期间生效；未运行时修改会提示「启动机器人后生效」。不会保持显示器常亮。"
            ) {
                SettingsRow(
                    title: "防止系统睡眠",
                    subtitle: "机器人运行期间阻止系统空闲睡眠",
                    symbol: "moon.zzz",
                    tint: Theme.violet
                ) {
                    VStack(alignment: .trailing, spacing: 5) {
                        Picker(L("防止系统睡眠"), selection: sleepPreventionBinding) {
                            ForEach(SleepPreventionMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 330)

                        Text(L(store.settings.general.sleepPrevention.detail))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 330, alignment: .trailing)
                    }
                }
                SettingsDivider()
                SettingsRow(
                    title: "当前状态",
                    subtitle: sleepStatusDetail,
                    symbol: "powerplug",
                    tint: sleepStatusTint
                ) {
                    PillLabel(text: sleepStatusText, color: sleepStatusTint, symbol: sleepStatusSymbol)
                }
            }

            if let lastError = sleepCenter.lastError {
                InlineNotice(kind: .warning, title: "防睡眠未生效", message: lastError)
            }

            SettingsSection(title: "语言 / Language") {
                SettingsRow(
                    title: "界面语言",
                    subtitle: "跟随系统，或强制使用简体中文 / English",
                    symbol: "character.bubble",
                    tint: Theme.info
                ) {
                    Picker(L("界面语言"), selection: languageBinding) {
                        ForEach(AppLanguage.allCases) { language in
                            Text(language.displayName).tag(language.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }
            }

            SettingsSection(title: "首次启动") {
                SettingsRow(
                    title: "重新打开首次启动向导",
                    subtitle: "检测微信、安装 Hook、配置 AI 与启动机器人",
                    symbol: "sparkles.rectangle.stack",
                    tint: Theme.accent
                ) {
                    Button(L("打开向导")) {
                        // Settings 是独立 scene，向导 sheet 挂在主窗口 RootView 上：
                        // 先唤回/打开主窗口，再置位，避免点了按钮却什么都不发生。
                        MainWindowRegistry.showOrOpen()
                        store.isOnboardingPresented = true
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }
        }
        .onAppear {
            // Re-assert the persisted preference when the page appears (launch already
            // did this, but the settings window can outlive external config edits).
            sleepCenter.apply(mode: store.settings.general.sleepPrevention)
        }
    }

    // MARK: Launch at login

    private var launchAtLoginSubtitle: String {
        guard let status = launchAtLoginStatus else { return L("正在检测登录项…") }
        if !status.isSupported { return L("仅安装后的 App 支持；源码运行不可用") }
        if status.isStale { return L("登录项指向旧位置；重新开启可修复") }
        if status.isDisabled { return L("已在系统设置中关闭；重新开启可恢复") }
        if status.isEnabled { return L("登录后自动启动；可在系统设置 → 通用 → 登录项中关闭") }
        return L("登录后不会自动启动")
    }

    private func refreshLaunchAtLoginState() async {
        let status = await LaunchAtLoginService.status()
        guard !Task.isCancelled else { return }
        launchAtLoginStatus = status
        launchAtLoginError = nil
        // 配置里的偏好跟随真实状态，避免系统设置里关闭后界面仍显示开启。
        if status.isSupported, store.settings.general.launchAtLogin != status.isEnabled {
            store.settings.general.launchAtLogin = status.isEnabled
            store.persist()
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard !isUpdatingLaunchAtLogin else { return }
        isUpdatingLaunchAtLogin = true
        launchAtLoginError = nil
        Task {
            do {
                let status = try await LaunchAtLoginService.setEnabled(enabled)
                launchAtLoginStatus = status
                store.settings.general.launchAtLogin = status.isEnabled
                store.persist()
                if status.isEnabled {
                    toast.show("已开启登录时启动", tone: .success, symbol: "power")
                } else if enabled {
                    launchAtLoginError = L("登录项已写入，但系统尚未启用。请到「系统设置 → 通用 → 登录项」允许 WeChat AI 在后台运行。")
                } else {
                    toast.show("已关闭登录时启动", tone: .info, symbol: "power")
                }
            } catch {
                launchAtLoginStatus = await LaunchAtLoginService.status()
                launchAtLoginError = error.localizedDescription
                toast.show(Lf("登录项设置失败：%@", error.localizedDescription), tone: .error, symbol: "power")
            }
            isUpdatingLaunchAtLogin = false
        }
    }

    // MARK: Sleep prevention

    private var sleepPreventionBinding: Binding<SleepPreventionMode> {
        Binding(
            get: { store.settings.general.sleepPrevention },
            set: { newValue in
                store.settings.general.sleepPrevention = newValue
                sleepCenter.apply(mode: newValue)
                store.persist()
                // 防睡眠只在机器人运行期间生效：未运行时修改不会立刻生效，
                // 必须明确提示，避免用户以为设置没生效。
                if newValue != .never, !sleepCenter.isRuntimeActive {
                    toast.show("已保存，启动机器人后生效", tone: .info, symbol: "bolt.slash")
                }
            }
        )
    }

    private var sleepStatusText: String {
        switch store.settings.general.sleepPrevention {
        case .never:
            "已关闭"
        default:
            if sleepCenter.isPreventingSleep {
                "已生效（阻止空闲睡眠）"
            } else if !sleepCenter.isRuntimeActive {
                "未生效（机器人未运行）"
            } else if !sleepCenter.isOnExternalPower {
                "未生效（使用电池）"
            } else {
                "未生效"
            }
        }
    }

    private var sleepStatusDetail: String {
        switch store.settings.general.sleepPrevention {
        case .never:
            "未启用防睡眠"
        default:
            if sleepCenter.isPreventingSleep {
                "防睡眠已生效，Mac 不会因空闲自动睡眠"
            } else if !sleepCenter.isRuntimeActive {
                "启动机器人后生效"
            } else if !sleepCenter.isOnExternalPower {
                "当前使用电池，按设置不阻止睡眠"
            } else {
                "未能生效，请查看下方错误信息"
            }
        }
    }

    private var languageBinding: Binding<String> {
        Binding(
            get: { store.settings.general.language },
            set: { store.setLanguage($0) }
        )
    }

    private var sleepStatusTint: Color {
        switch store.settings.general.sleepPrevention {
        case .never:
            .secondary
        default:
            if sleepCenter.isPreventingSleep {
                Theme.success
            } else if !sleepCenter.isRuntimeActive {
                .secondary
            } else {
                Theme.warning
            }
        }
    }

    private var sleepStatusSymbol: String {
        switch store.settings.general.sleepPrevention {
        case .never:
            "minus"
        default:
            if sleepCenter.isPreventingSleep {
                "checkmark"
            } else if !sleepCenter.isRuntimeActive {
                "pause"
            } else {
                "exclamationmark"
            }
        }
    }

    // MARK: Appearance

    private var appearanceSettings: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            SettingsSection(
                title: "外观模式",
                footer: "选择「跟随系统」时，App 会实时响应 macOS 的浅色/深色切换。"
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(L("外观模式"), selection: bind(\.general.appearance)) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360)

                    HStack(spacing: 10) {
                        ForEach(AppearanceMode.allCases) { mode in
                            appearancePreview(mode)
                        }
                    }
                }
                .padding(14)
            }

            SettingsSection(title: "辅助功能") {
                SettingsRow(
                    title: "减少动态效果",
                    subtitle: "由系统「辅助功能 → 显示」控制，App 会自动降级动画",
                    symbol: "waveform.path",
                    tint: Theme.violet
                ) {
                    PillLabel(
                        text: reduceMotion ? "已开启" : "未开启",
                        color: reduceMotion ? Theme.success : .secondary,
                        symbol: reduceMotion ? "checkmark" : "minus"
                    )
                }
                SettingsDivider()
                SettingsRow(
                    title: "动态字体",
                    subtitle: "界面使用语义字体，跟随系统文字大小设置",
                    symbol: "textformat.size",
                    tint: Theme.info
                ) {
                    PillLabel(text: "已支持", color: Theme.success, symbol: "checkmark")
                }
            }

            SettingsSection(title: "设计说明") {
                VStack(alignment: .leading, spacing: 7) {
                    Label(L("Liquid Glass 卡片、半透明侧边栏与系统材质。"), systemImage: "circle.lefthalf.filled")
                    Label(L("SF Symbols 图标与 SF Pro / 苹方系统字体。"), systemImage: "textformat")
                    Label(L("中文排版：语义行距与宽松留白。"), systemImage: "character.textbox")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(14)
            }
        }
    }

    private func appearancePreview(_ mode: AppearanceMode) -> some View {
        let isSelected = store.settings.general.appearance == mode
        let background: Color = {
            switch mode {
            case .light: Color(white: 0.96)
            case .dark: Color(white: 0.13)
            case .system: Color(white: 0.55)
            }
        }()
        return Button {
            store.settings.general.appearance = mode
            store.persist()
        } label: {
            VStack(spacing: 5) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(background)
                        .frame(height: 48)
                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(.white.opacity(0.14))
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 3) {
                            RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.28)).frame(width: 34, height: 4)
                            RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.18)).frame(width: 46, height: 4)
                        }
                        .padding(.leading, 7)
                        Spacer()
                    }
                    .frame(height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isSelected ? Theme.accent : Theme.hairline, lineWidth: isSelected ? 2 : 1)
                }
                Text(mode.label)
                    .font(.caption2)
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            }
            .frame(width: 108)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: Hook

    private var hookSettings: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            SettingsSection(title: "微信与 Hook 状态") {
                hookStatusRow("微信版本", value: weChatVersionText, symbol: "iphone")
                if let alternate = alternateWeChatPath {
                    SettingsDivider()
                    SettingsRow(title: "检测路径", symbol: "folder", tint: Theme.info) {
                        Text(UIFormat.compactPath(alternate))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 320, alignment: .trailing)
                    }
                }
                SettingsDivider()
                hookStatusRow(
                    "微信进程",
                    value: store.hookStatus.wechatRunning ? "运行中" : "未运行",
                    symbol: "checkmark.seal",
                    tint: store.hookStatus.wechatRunning ? Theme.success : .secondary
                )
                SettingsDivider()
                hookStatusRow(
                    "Gadget",
                    value: store.hookStatus.gadgetInstalled ? "已安装" : "未安装",
                    symbol: "link",
                    tint: store.hookStatus.gadgetInstalled ? Theme.success : Theme.warning
                )
                SettingsDivider()
                hookStatusRow(
                    "bridge",
                    value: store.hookStatus.bridgeRunning
                        ? "运行中\(store.hookStatus.bridgePID > 0 ? " · PID \(store.hookStatus.bridgePID)" : "")"
                        : "未运行",
                    symbol: "arrow.triangle.branch",
                    tint: store.hookStatus.bridgeRunning ? Theme.success : .secondary
                )
                SettingsDivider()
                hookStatusRow(
                    "网关连接",
                    value: store.hookStatus.gatewayConnected ? "已连接" : "未连接",
                    symbol: "network",
                    tint: store.hookStatus.gatewayConnected ? Theme.success : .secondary
                )
                SettingsDivider()
                hookStatusRow(
                    "版本匹配",
                    value: store.hookStatus.matchedVersion ? "已匹配" : "未匹配",
                    symbol: "checkmark.shield",
                    tint: store.hookStatus.matchedVersion ? Theme.success : Theme.warning
                )
                SettingsDivider()
                hookStatusRow(
                    "适配验证",
                    value: store.hookStatus.matchedVersion
                        ? (store.hookStatus.versionConfigVerified ? "已验证" : "未验证")
                        : "缺少版本表",
                    symbol: "checkmark.seal",
                    // 缺少版本表时 versionConfigVerified 仍是默认 true，不能据此显示成功色。
                    tint: (store.hookStatus.matchedVersion && store.hookStatus.versionConfigVerified)
                        ? Theme.success
                        : Theme.warning
                )
                SettingsDivider()
                hookStatusRow(
                    "微信签名",
                    value: store.hookStatus.signatureValid ? "有效" : "无效",
                    symbol: "signature",
                    tint: store.hookStatus.signatureValid ? Theme.success : Theme.danger
                )
                SettingsDivider()
                hookStatusRow(
                    "当前版本备份",
                    value: store.hookStatus.backupExists ? "已就绪" : "缺失",
                    symbol: "archivebox",
                    tint: store.hookStatus.backupExists ? Theme.success : Theme.warning
                )
                if SnsWriteGate.showsReadOnlyUI(version: store.hookStatus.wechatVersion) {
                    SettingsDivider()
                    hookStatusRow(
                        "朋友圈写链路",
                        value: "仅只读（适配中）",
                        symbol: "eye",
                        tint: Theme.warning
                    )
                }
                if store.hookStatus.r3Active || store.hookStatus.r3Seeded || !store.settings.hook.enableNativeSend {
                    SettingsDivider()
                    hookStatusRow(
                        "R3 原生发送",
                        value: store.hookStatus.r3Seeded
                            ? "句柄就绪"
                            : (store.hookStatus.r3Active ? "等待句柄" : (store.settings.hook.enableNativeSend ? "待启动" : "已关闭")),
                        symbol: "paperplane",
                        tint: store.hookStatus.r3Seeded ? Theme.success : Theme.warning
                    )
                }
                if !store.hookStatus.detail.isEmpty {
                    SettingsDivider()
                    SettingsRow(title: "详情", symbol: "info.circle", tint: .secondary) {
                        Text(L(store.hookStatus.detail))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .frame(maxWidth: 320, alignment: .trailing)
                    }
                }
            }

            if let warning = versionSupportWarning {
                InlineNotice(kind: .warning, title: "微信版本未适配", message: warning)
            }

            if let alternate = alternateWeChatPath {
                VStack(alignment: .leading, spacing: 8) {
                    InlineNotice(
                        kind: .info,
                        title: "检测到另一个微信",
                        message: Lf("当前运行/检测到的微信位于 %@，与设置路径不同。Hook 状态按这个 App 判断。", alternate)
                    )
                    Button(L("使用检测路径")) {
                        applyDetectedWeChatPath(alternate)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .padding(.leading, 2)
                }
            }

            if store.hookStatus.matchedVersion, !store.hookStatus.versionConfigVerified {
                InlineNotice(
                    kind: .warning,
                    title: "Hook 地址表未验证，已禁止启动",
                    message: "当前微信版本的版本表标记为未真机验证；启动机器人会注入错误地址并导致微信崩溃，因此已阻止启动。请换回已验证的微信版本（如 4.2.1.5），或等待该版本适配完成。"
                )
            }

            if let failure = installFailure ?? restoreFailure, failure.isAppManagementPermissionDenied {
                AppManagementPermissionNotice()
            }

            if isWorking {
                ProgressPanel(
                    title: "正在处理微信 Hook",
                    detail: progressMessage ?? "备份、注入与重签中…",
                    progress: progress
                )
            } else if store.isHookOperationInFlight {
                InlineNotice(
                    kind: .info,
                    title: "正在处理微信 Hook",
                    message: "安装或还原在其它页面发起，仍在进行；完成后状态会自动刷新。"
                )
            }

            SettingsSection(
                title: "安装与恢复",
                help: "安装流程：完整备份 → 注入 Frida Gadget → ad-hoc 重签 → 校验，约需 1–2 分钟。还原使用安装时创建的完整备份。"
            ) {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 8) {
                        Button {
                            Task { await store.refreshStatus() }
                        } label: {
                            Label(L("刷新状态"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.glass)
                        .disabled(isWorking || store.isHookOperationInFlight)

                        Button {
                            hookAction = .install
                        } label: {
                            Label(L("安装 Hook"), systemImage: "wrench.and.screwdriver")
                        }
                        .buttonStyle(.glassProminent)
                        .tint(Theme.warning)
                        .disabled(isWorking || store.isHookOperationInFlight || installDisabledReason != nil)
                        .help(L(installDisabledReason ?? "备份当前微信并注入 Frida Gadget"))

                        Button {
                            hookAction = .restore
                        } label: {
                            Label(L("还原官方微信"), systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.glass)
                        .tint(Theme.danger)
                        .disabled(isWorking || store.isHookOperationInFlight)
                        Spacer()
                    }

                    if let reason = installDisabledReason {
                        Label(L(reason), systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(L("安装前请退出微信。"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(14)
            }

            CommandLineToolsCard(onStatusChange: { status in
                commandLineToolsStatus = status
            })

            InlineNotice(
                kind: .warning,
                title: "风险提示",
                message: "修改官方微信可能导致无法启动、无法更新或触发安全检查；请了解风险后使用，并保留备份。"
            )

            SettingsSection(title: "路径与参数") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        FormField(label: "微信路径") {
                            TextField("/Applications/WeChat.app", text: bind(\.hook.wechatPath))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                        }
                        Button(L("选择…")) { chooseWeChatApp() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                    FormField(label: "版本配置文件", help: "留空时按微信版本自动匹配 hook/versions 中的配置。") {
                        HStack(spacing: 8) {
                            TextField(L("自动匹配"), text: bind(\.hook.versionConfigPath))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                            Button(L("选择…")) { chooseVersionConfig() }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                        }
                    }
                    SettingsRow(
                        title: "Gadget 端口",
                        subtitle: "Hook 监听端口；修改后需重新安装 Hook 才会生效，bridge 会连接该端口",
                        symbol: "number",
                        tint: .secondary
                    ) {
                        Stepper("\(store.settings.hook.gadgetPort)", value: bind(\.hook.gadgetPort), in: 1024...65_535)
                            .font(.caption)
                            .frame(width: 106)
                    }
                    SettingsDivider()
                    SettingsRow(title: "自动启动 bridge", subtitle: "机器人启动时自动拉起 OneBot bridge 进程", symbol: "arrow.triangle.branch", tint: .secondary) {
                        Toggle(L("自动启动 bridge"), isOn: bind(\.hook.autoStartBridge))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingsDivider()
                    SettingsRow(
                        title: "R3 原生发送",
                        subtitle: "首次使用需在本机微信手动发一条消息，以捕获发送句柄。",
                        symbol: "paperplane",
                        tint: .secondary,
                        help: "支持微信 4.2.1.12 / 4.2.1.9 / 4.2.1.5 / 4.2.1.3 / 4.2.0.17 / 4.2.0.12 / 4.2.0.9 / 4.2.0.5。捕获后排队消息会自动重发；仅支持文本。"
                    ) {
                        HStack(spacing: 8) {
                            Button(L("查看捕获步骤…")) {
                                // 设置是独立 scene；先唤回主窗口再弹统一捕获弹窗。
                                MainWindowRegistry.showOrOpen()
                                store.presentCaptureSetupPrompt()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .help(L("查看文字/语音/朋友圈发送句柄的捕获步骤"))

                            Toggle(L("R3 原生发送"), isOn: bind(\.hook.enableNativeSend))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                    SettingsDivider()
                    PathRow(label: "最近备份", path: store.settings.hook.lastBackupPath, revealInFinder: true)
                }
                .padding(14)
            }
        }
    }

    private func hookStatusRow(_ title: String, value: String, symbol: String, tint: Color = .secondary) -> some View {
        SettingsRow(title: title, symbol: symbol, tint: tint) {
            Text(L(value))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var weChatVersionText: String {
        let display = WeChatStatusPresentation.versionDisplay(store.hookStatus)
        return display.isEmpty ? "未检测" : "微信 \(display)"
    }

    private var alternateWeChatPath: String? {
        WeChatStatusPresentation.alternateDetectedPath(
            status: store.hookStatus,
            configuredPath: store.settings.hook.wechatPath
        )
    }

    /// 版本/build 不在已知适配列表时的说明（含受支持版本）。
    private var versionSupportWarning: String? {
        guard !store.hookStatus.wechatVersion.isEmpty,
              !store.hookStatus.wechatVersionKnown
        else { return nil }
        // 安装脚本按 version/build 硬校验（tools/install_gadget.sh），自定义版本配置文件
        // 只能让「已安装」的微信尝试启动，不能绕过安装门禁；文案不要承诺自定义配置可安装。
        return Lf(
            "当前微信 %@ 不在适配列表（%@）。安装会被阻止，请换回受支持版本；若已安装 Hook，可在下方「版本配置文件」指定自定义配置后尝试启动。",
            WeChatStatusPresentation.versionDisplay(store.hookStatus),
            WeChatVersionSupport.compactList()
        )
    }

    /// 安装按钮不可用的原因；nil 表示可安装。
    private var installDisabledReason: String? {
        if commandLineToolsStatus?.isReady != true {
            return "需要安装 Command Line Tools"
        }
        if store.hookStatus.wechatVersion.isEmpty {
            return "未检测到微信版本；请先确认微信路径并刷新状态"
        }
        if !store.hookStatus.wechatVersionKnown {
            return "当前微信版本不在适配列表，安装会失败"
        }
        return nil
    }

    /// 把检测到的微信路径写回设置并重新检测，解决「装在其它目录/换了副本」的错配。
    private func applyDetectedWeChatPath(_ path: String) {
        store.settings.hook.wechatPath = path
        store.persist()
        Task {
            await store.refreshStatus()
            toast.show("已应用检测到的微信路径", tone: .success, symbol: "checkmark.circle.fill")
        }
    }

    // MARK: OneBot

    /// bridge 默认只应监听回环地址；改成局域网地址时明确提示风险，而不是继续写「仅监听本机」。
    private var oneBotHostIssue: String? {
        let host = store.settings.onebot.host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if host.isEmpty {
            return L("Host 不能为空；bridge 需要监听地址。")
        }
        let loopback = ["127.0.0.1", "localhost", "::1"]
        guard !loopback.contains(host) else { return nil }
        return Lf(
            "当前 Host 为 %@，bridge 会监听非回环地址，同一局域网内可访问。请只在可信网络使用，并保留 Token 鉴权。",
            host
        )
    }

    private var oneBotPortIssue: String? {
        (1...65_535).contains(store.settings.onebot.port)
            ? nil
            : L("端口必须在 1–65535 之间，否则 bridge 无法启动。")
    }

    /// 端口输入即时夹到合法范围，避免持久化一个启动必失败的配置。
    private var oneBotPortBinding: Binding<Int> {
        Binding(
            get: { store.settings.onebot.port },
            set: { newValue in
                store.settings.onebot.port = min(max(newValue, 1), 65_535)
                store.persist()
            }
        )
    }

    private var oneBotSettings: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            if let notice = store.oneBotRestartNotice {
                InlineNotice(kind: .warning, title: "配置待生效", message: notice)
            }
            SettingsSection(
                title: "连接参数",
                footer: "默认仅监听 127.0.0.1；修改 Host 会改变监听范围。启动机器人后自动连接，Token 只保存在本机配置中。"
            ) {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 12) {
                        FormField(label: "Host") {
                            TextField("127.0.0.1", text: bind(\.onebot.host))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 150)
                        }
                        FormField(label: "Port") {
                            TextField("58080", value: oneBotPortBinding, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 100)
                        }
                        Spacer()
                    }

                    if let issue = oneBotHostIssue {
                        InlineNotice(kind: .warning, title: "监听地址", message: issue)
                    }
                    if let issue = oneBotPortIssue {
                        InlineNotice(kind: .warning, title: "端口无效", message: issue)
                    }

                    FormField(label: "Token") {
                        HStack(spacing: 7) {
                            Group {
                                if showToken {
                                    TextField("token", text: bind(\.onebot.token))
                                } else {
                                    SecureField("token", text: bind(\.onebot.token))
                                }
                            }
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))

                            Button {
                                showToken.toggle()
                            } label: {
                                Image(systemName: showToken ? "eye.slash" : "eye")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.glass)
                            .help(L(showToken ? "隐藏 Token" : "显示 Token"))
                            .accessibilityLabel(L(showToken ? "隐藏 Token" : "显示 Token"))
                            CopyButton(text: store.settings.onebot.token, accessibilityText: "复制 Token")
                        }
                    }


                    FormField(
                        label: "图片临时目录",
                        hint: "仅未识别账号时使用；留空自动探测。",
                        help: "已识别微信账号时始终使用当前账号的媒体目录。"
                    ) {
                        TextField(L("自动探测"), text: bind(\.onebot.imagePath))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                    }

                    HStack(spacing: 8) {
                        Text(L("WS 地址"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(wsURL)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        CopyButton(text: wsURL, accessibilityText: "复制 WS 地址")
                        Spacer()
                        Text(L(store.gatewayConnected ? "已连接" : "未连接"))
                            .font(.caption2)
                            .foregroundStyle(store.gatewayConnected ? Theme.success : Color.secondary)
                    }
                }
                .padding(14)
            }

            InlineNotice(
                kind: .info,
                title: "安全",
                message: "仅监听 127.0.0.1，不暴露到局域网。请勿将端口转发到公网；更换 Token 后需同步更新 bridge。"
            )
        }
    }

    private var wsURL: String {
        "ws://\(store.settings.onebot.host):\(store.settings.onebot.port)/ws"
    }

    // MARK: Data

    private var dataSettings: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            if let diagnostics = store.lastLoadDiagnostics {
                InlineNotice(
                    kind: .warning,
                    title: "配置文件损坏",
                    message: loadDiagnosticsMessage(diagnostics)
                )
            }

            SettingsSection(
                title: "当前微信账号",
                help: "账号 ID 由微信登录数据识别，界面只显示脱敏结果；配置、记忆与日志都保存在本机。"
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(L("账号"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .leading)
                        Text(currentAccountLabel)
                            .font(.callout.weight(.medium))
                            .textSelection(.enabled)
                        if store.activeAccountIsUnassigned {
                            PillLabel(text: "临时档案", color: Theme.warning)
                        } else {
                            PillLabel(text: "当前", color: Theme.success, symbol: "checkmark")
                        }
                        Spacer(minLength: 0)
                    }
                    PathRow(label: "账号数据目录", path: AppPaths.accountDirectory.path, revealInFinder: true)
                    PathRow(label: "账号配置", path: AppPaths.profileFile.path, revealInFinder: true)
                    PathRow(label: "记忆数据库", path: AppPaths.databaseFile.path, revealInFinder: true)
                    PathRow(label: "记忆卡目录", path: AppPaths.charactersDirectory.path, revealInFinder: true)
                    PathRow(label: "媒体目录", path: AppPaths.mediaDirectory.path, revealInFinder: true)
                    SettingsDivider()
                    PathRow(label: "全局配置", path: AppPaths.configFile.path, revealInFinder: true)
                    PathRow(label: "备份目录", path: AppPaths.backupsDirectory.path, revealInFinder: true)
                    PathRow(label: "运行日志", path: CrashReporter.logsDirectory.path, revealInFinder: true)
                    SettingsDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            refreshWeChatAccount()
                        } label: {
                            HStack(spacing: 6) {
                                if store.isSwitchingAccount {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                                Text(L("重新检测微信账号"))
                            }
                        }
                        .buttonStyle(.glass)
                        .disabled(store.isSwitchingAccount)
                        Text(store.isSwitchingAccount
                             ? L("正在检测微信登录账号并切换数据…")
                             : (store.activeAccountIsUnassigned
                                ? L("尚未识别到微信账号，请先登录微信后点此检测。")
                                : L("检测当前微信登录账号，有变化时切换到该账号数据。")))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
            }

            InlineNotice(
                kind: .info,
                title: "数据隔离",
                message: "会话、记忆、人格与定时任务随微信账号切换；AI 模型、Hook、OneBot、语音与备份全局共享。"
            )

            SettingsSection(
                title: "已保存的账号",
                footer: "换微信账号后自动切到对应数据，不会删除其他账号的记录。",
                help: "账号档案保存在 accounts/ 目录，按最近使用时间排序。"
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    if store.savedWeChatAccounts.isEmpty {
                        Text(L("还没有账号档案。登录微信并启动机器人后会自动建立。"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(14)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(Array(store.savedWeChatAccounts.enumerated()), id: \.element.id) { index, account in
                            if index > 0 { SettingsDivider() }
                            SavedAccountRow(account: account)
                        }
                        if store.savedWeChatAccounts.count <= 1 {
                            SettingsDivider()
                            Text(L("只有当前账号。登录其他微信后点「重新检测微信账号」即可建立独立档案。"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(14)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            weChatBackupSettings

            dataBackupMaintenanceSettings

            SettingsSection(title: "配置与还原") {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 8) {
                        Button {
                            exportConfiguration()
                        } label: {
                            Label(L("导出配置"), systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.glass)

                        Button {
                            NSWorkspace.shared.open(AppPaths.supportDirectory)
                        } label: {
                            Label(L("打开数据目录"), systemImage: "folder")
                        }
                        .buttonStyle(.glass)

                        Button {
                            reloadConfiguration()
                        } label: {
                            Label(L("重新加载配置"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.glass)
                        Spacer()
                    }
                    Text(L("导出配置只包含设置；完整数据请用上方「导出数据备份…」。"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    if !store.settings.hook.lastBackupPath.isEmpty {
                        PathRow(label: "最近微信备份", path: store.settings.hook.lastBackupPath, revealInFinder: true)
                    }
                }
                .padding(14)
            }

            SettingsSection(title: "维护") {
                LogBufferMaintenanceRow()
            }
        }
        .task {
            await refreshBackupOverview()
        }
        .onChange(of: store.activeAccountID) { _, _ in
            Task { await refreshBackupOverview() }
        }
    }

    /// Masked account ID for display; unassigned means WeChat has not been seen signing in yet.
    private var currentAccountLabel: String {
        if store.activeAccountIsUnassigned {
            return L("未识别（等待微信登录）")
        }
        return AppAccount.maskedID(store.activeAccountID)
    }

    // MARK: About

    private var aboutSettings: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            GlassCard {
                HStack(alignment: .center, spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Theme.accent, Theme.accentStrong],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 68, height: 68)
                            .shadow(color: Theme.accent.opacity(0.3), radius: 10, y: 4)
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 27, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("WeChat AI")
                            .font(.title2.weight(.semibold))
                        Text(L("微信自动回复 · 原生 macOS"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            PillLabel(text: Lf("版本 %@", appVersion), color: Theme.accent)
                            PillLabel(text: "Build \(buildNumber)", color: .secondary)
                            PillLabel(text: "macOS 26+", color: Theme.info)
                        }
                    }
                    Spacer()
                }
            }

            SettingsSection(title: "运行信息") {
                aboutRow("Bundle ID", AppPaths.bundleID)
                SettingsDivider()
                aboutRow("系统版本", ProcessInfo.processInfo.operatingSystemVersionString)
                SettingsDivider()
                aboutRow("处理器架构", architecture)
                SettingsDivider()
                aboutRow("应用路径", Bundle.main.bundlePath)
            }

            SettingsSection(
                title: "帮助与反馈",
                footer: "反馈前请对日志中的 wxid、昵称与聊天内容脱敏；App 不会自动上传日志。",
                help: "会在默认浏览器打开 GitHub Issues，不读取或上传本机数据。"
            ) {
                SettingsRow(
                    title: "问题反馈",
                    subtitle: "附 macOS、微信版本与脱敏日志更快定位",
                    symbol: "exclamationmark.bubble",
                    tint: Theme.info
                ) {
                    Button {
                        openFeedbackPage()
                    } label: {
                        Label(L("反馈问题"), systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help(L("在默认浏览器打开 GitHub Issues"))
                    .accessibilityLabel(L("反馈问题（在默认浏览器打开 GitHub Issues）"))
                }
            }

            SettingsSection(title: "技术栈与许可") {
                TechLinkRow(
                    title: "SwiftUI / Swift 6 · macOS 26 Liquid Glass",
                    symbol: "swift",
                    subtitle: "全部界面与服务层：Swift Concurrency、SQLite WAL 记忆库、Keychain、IOKit 防睡眠",
                    repo: "github.com/swiftlang/swift",
                    license: "Apache-2.0",
                    urlString: "https://github.com/swiftlang/swift",
                    tint: Theme.warning
                )
                SettingsDivider()
                TechLinkRow(
                    title: "Frida Gadget 注入官方微信（本机）",
                    symbol: "syringe",
                    subtitle: "Gadget 注入微信后由 bridge 经 frida-core 附加；Hook 脚本负责收发适配。",
                    repo: "github.com/frida/frida",
                    license: "LGPL-2.1",
                    urlString: "https://github.com/frida/frida",
                    tint: Theme.violet
                )
                SettingsDivider()
                TechLinkRow(
                    title: "OneBot bridge（Go，GPL-3.0 衍生）",
                    symbol: "arrow.triangle.branch",
                    subtitle: "bridge 进程：附加 Gadget、接收事件、HTTP/WS 发送接口与鉴权、媒体上传/下载",
                    repo: "github.com/yincongcyincong/weixin-macos",
                    license: "GPL-3.0",
                    urlString: "https://github.com/yincongcyincong/weixin-macos",
                    tint: Theme.info
                )
                SettingsDivider()
                TechLinkRow(
                    title: "OpenAI 兼容接口（DeepSeek / OpenAI / Ollama）",
                    symbol: "sparkles",
                    subtitle: "AI 回复生成：SSE 流式、按通道温度/超时、多通道与人格覆盖",
                    repo: "github.com/openai/openai-openapi",
                    license: "MIT",
                    urlString: "https://github.com/openai/openai-openapi",
                    tint: Theme.accent
                )
            }

            SettingsSection(
                title: "自研研究与实现",
                help: "版本适配、收发、原生发送、通讯录读取、语音与媒体链路均为本项目自研；上游仅提供基线脚本、地址查找工具、OneBot 协议实现与开源语音模型。界面不展示地址、结构偏移或密钥细节。"
            ) {
                researchRow(
                    "微信版本适配",
                    "按版本维护 Hook 配置；真机验证收发后才标记可用。",
                    symbol: "point.3.connected.trianglepath.dotted",
                    tint: Theme.info
                )
                SettingsDivider()
                researchRow(
                    "微信 4.2.1.12 / 4.2.1.9 / 4.2.1.5 / 4.2.1.3 / 4.2.0.17 / 4.2.0.12 / 4.2.0.9 / 4.2.0.5 收发适配",
                    "入站只读消息钩子；出站走原生发送，与旧版 legacy 隔离。",
                    symbol: "arrow.left.arrow.right",
                    tint: Theme.warning
                )
                SettingsDivider()
                researchRow(
                    "R3 原生文本发送",
                    "复用真实发送句柄，仅文本；无句柄时排队，捕获后自动重发。",
                    symbol: "paperplane",
                    tint: Theme.accent
                )
                SettingsDivider()
                researchRow(
                    "发送句柄与排队",
                    "微信重启后需手动发一条消息；App/bridge 重启后自动恢复句柄。",
                    symbol: "tray.and.arrow.down",
                    tint: Theme.violet
                )
                SettingsDivider()
                researchRow(
                    "接收适配",
                    "只读消息钩子接收；发送失败不影响接收。",
                    symbol: "envelope.open",
                    tint: Theme.success
                )
                SettingsDivider()
                researchRow(
                    "通讯录昵称 / 群名",
                    "本机只读通讯录，补全会话标题与群昵称；失败不阻塞消息。",
                    symbol: "person.text.rectangle",
                    tint: Theme.info
                )
                SettingsDivider()
                researchRow(
                    "通讯录密钥处理",
                    "密钥只在本机内存与受限缓存中，不写日志、不外发。",
                    symbol: "key.horizontal",
                    tint: Theme.violet
                )
                SettingsDivider()
                researchRow(
                    "语音转写与回复",
                    "入站语音本机转写；回复用本机 Qwen3-TTS，未就绪时改发文字。",
                    symbol: "waveform",
                    tint: Theme.success
                )
                SettingsDivider()
                researchRow(
                    "图片与媒体入站",
                    "入站媒体按需下载解密到账号目录；失败跳过，不阻塞文本。",
                    symbol: "photo.on.rectangle",
                    tint: Theme.info
                )
                SettingsDivider()
                researchRow(
                    "安全边界",
                    "只读探针，不伪造底层对象；发送可随时关闭；证据只留本机。",
                    symbol: "shield.lefthalf.filled",
                    tint: .secondary
                )
                SettingsDivider()
                researchRow(
                    "分析工具链",
                    "反汇编、地址定位与只读探针；证据只留本地，不随仓库发布。",
                    symbol: "wrench.adjustable",
                    tint: Theme.info
                )
            }

            SettingsSection(title: "上游开源项目") {
                TechLinkRow(
                    title: "weixin-macos（Hook / OneBot / addrfind）",
                    symbol: "shippingbox",
                    repo: "github.com/yincongcyincong/weixin-macos",
                    license: "GPL-3.0",
                    urlString: "https://github.com/yincongcyincong/weixin-macos",
                    tint: Theme.accent
                )
                SettingsDivider()
                TechLinkRow(
                    title: "wechat-mac-hook（macOS 4.x 集成与运维）",
                    symbol: "wrench.and.screwdriver",
                    repo: "github.com/xiaoguiwucan/wechat-mac-hook",
                    license: "GPL-3.0",
                    urlString: "https://github.com/xiaoguiwucan/wechat-mac-hook",
                    tint: Theme.warning
                )
                SettingsDivider()
                TechLinkRow(
                    title: "Frida 运行时（LGPL-2.1）",
                    symbol: "syringe",
                    repo: "github.com/frida/frida",
                    license: "LGPL-2.1",
                    urlString: "https://github.com/frida/frida",
                    tint: Theme.violet
                )
            }
        }
    }

    private func researchRow(
        _ title: String,
        _ detail: String,
        symbol: String,
        tint: Color
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 18, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(L(title))
                    .font(.callout)
                Text(L(detail))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    private func aboutRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(L(title))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Bindings

    private func bind<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { store.settings[keyPath: keyPath] },
            set: { newValue in
                store.settings[keyPath: keyPath] = newValue
                store.persist()
            }
        )
    }

    // MARK: Actions

    private func chooseWeChatApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = L("选择微信")
        panel.message = L("选择 /Applications/WeChat.app")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.settings.hook.wechatPath = url.path
        store.persist()
        // 立即重新检测：版本/build、Gadget、版本文件与运行状态都要按新路径刷新。
        Task {
            await store.refreshStatus()
            toast.show("已更新微信路径", tone: .success)
        }
    }

    private func chooseVersionConfig() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        panel.prompt = L("选择版本配置")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.settings.hook.versionConfigPath = url.path
        store.persist()
        Task {
            await store.refreshStatus()
            toast.show("已更新版本配置路径", tone: .success)
        }
    }

    private func installHook() {
        installFailure = nil
        restoreFailure = nil
        isWorking = true
        progress = 0.02
        progressMessage = "正在准备安装…"
        Task {
            do {
                try await store.installHook(onProgress: { value, message in
                    Task { @MainActor in
                        progress = value
                        progressMessage = message
                    }
                })
                progress = 1
                progressMessage = "安装完成"
                toast.show("Hook 安装完成", tone: .success)
            } catch {
                installFailure = error as? HookError
                toast.show("安装失败：\(error.localizedDescription)", tone: .error)
            }
            await store.refreshStatus()
            isWorking = false
            progress = nil
            progressMessage = nil
        }
    }

    private func restoreBackup() {
        isWorking = true
        installFailure = nil
        restoreFailure = nil
        progress = nil
        progressMessage = "正在从备份还原微信…"
        Task {
            do {
                try await store.restoreWeChatBackup()
                toast.show("已从备份还原官方微信", tone: .success)
            } catch {
                restoreFailure = error as? HookError
                toast.show("还原失败：\(error.localizedDescription)", tone: .error)
            }
            await store.refreshStatus()
            isWorking = false
            progressMessage = nil
        }
    }

    /// 配置损坏时的可行动说明（备份路径 + 不覆盖当前设置）。
    private func loadDiagnosticsMessage(_ diagnostics: SettingsLoadDiagnostics) -> String {
        var files: [String] = []
        if let backup = diagnostics.corruptedConfigBackup {
            files.append(Lf("全局配置（备份 %@）", backup.lastPathComponent))
        }
        if let backup = diagnostics.corruptedProfileBackup {
            files.append(Lf("当前账号配置（备份 %@）", backup.lastPathComponent))
        }
        let detail = files.joined(separator: L10n.listSeparator)
        return Lf(
            "以下配置无法解析：%@。App 已保留当前设置，不会把默认值写回；请修复原文件或从备份恢复后点「重新加载配置」。",
            detail
        )
    }

    /// 重新加载配置：损坏时拒绝应用降级结果并提示备份路径，避免默认值覆盖原文件。
    private func reloadConfiguration() {
        guard let diagnostics = store.reload() else {
            toast.show("已重新加载配置文件", tone: .success)
            return
        }
        var files: [String] = []
        if let backup = diagnostics.corruptedConfigBackup {
            files.append(Lf("全局配置（备份 %@）", backup.lastPathComponent))
        }
        if let backup = diagnostics.corruptedProfileBackup {
            files.append(Lf("当前账号配置（备份 %@）", backup.lastPathComponent))
        }
        let detail = files.joined(separator: L10n.listSeparator)
        toast.show(
            detail.isEmpty
                ? "配置损坏，未应用降级结果；当前设置保持不变"
                : Lf("配置损坏，未应用降级结果：%@；当前设置保持不变", detail),
            tone: .error,
            symbol: "exclamationmark.triangle"
        )
    }

    private func exportConfiguration() {
        isConfirmingConfigExport = true
    }

    private func exportConfiguration(includeToken: Bool) {
        var snapshot = store.settings
        if !includeToken {
            snapshot.onebot.token = ""
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "wechatai-config-\(UIFormat.fileDate.string(from: Date())).json"
        panel.title = L("导出配置")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
            toast.show(
                includeToken ? "配置已导出（含 Token）" : "配置已导出（已隐藏 Token）",
                tone: .success,
                symbol: "square.and.arrow.up"
            )
        } catch {
            toast.show(Lf("导出失败：%@", error.localizedDescription), tone: .error)
        }
    }

    /// 检测微信客户端当前登录的账号；有变化时由 AppStore 切换到该账号的数据。
    private func refreshWeChatAccount() {
        guard !store.isSwitchingAccount else { return }
        let previousID = store.activeAccountID
        Task {
            let switched = await store.refreshWeChatAccount()
            if store.accountSwitchPending {
                toast.show("机器人正在启动，完成后会自动切换账号数据", tone: .info)
            } else if switched, store.activeAccountID != previousID {
                toast.show("已切换到当前微信账号的数据", tone: .success)
            } else if let error = store.lastAccountSwitchError {
                // 检测到新账号但切换未生效：AppStore 已回退到原账号并保留错误原因。
                toast.show(error, tone: .error)
            } else if store.activeAccountIsUnassigned {
                toast.show("仍未识别到微信账号，请先登录微信后重试", tone: .error)
            } else if switched {
                toast.show("切换微信账号数据失败，请稍后重试", tone: .error)
            } else {
                toast.show("未检测到账号变化", tone: .info)
            }
        }
    }

    // MARK: Data & backup sections

    private var weChatBackupSettings: some View {
        SettingsSection(
            title: "微信备份",
            footer: "备份用于还原官方微信；删除后需要重新备份才能还原。",
            help: "安装 Hook 前会自动完整备份官方微信（约 670 MB）。备份按微信版本与 build 命名，还原时使用当前版本的备份。"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if let snapshot = weChatBackupSnapshot {
                    weChatBackupSummary(snapshot)
                    ForEach(snapshot.backups) { backup in
                        SettingsDivider()
                        weChatBackupRow(backup, isCurrent: snapshot.currentBackup?.id == backup.id)
                    }
                    if snapshot.backups.isEmpty {
                        SettingsDivider()
                        Text(L("还没有官方微信备份。安装 Hook 会自动备份，也可以点「立即备份」。"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(14)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SettingsDivider()
                    weChatBackupActions(snapshot)
                    if isWeChatBackupRunning {
                        ProgressPanel(
                            title: "正在备份微信",
                            detail: "正在打包官方微信 App，约 670 MB；请勿退出微信或关闭 App。"
                        )
                        .padding(12)
                    }
                    if let weChatBackupError {
                        InlineNotice(kind: .danger, title: "微信备份失败", message: weChatBackupError)
                            .padding(12)
                    }
                } else {
                    LoadingState(title: "正在统计微信备份…")
                }
            }
        }
    }

    @ViewBuilder
    private func weChatBackupSummary(_ snapshot: WeChatBackupSnapshot) -> some View {
        SettingsRow(
            title: "备份占用",
            subtitle: Lf("共 %d 份 · 当前微信 %@", snapshot.backups.count, backupVersionText(snapshot)),
            symbol: "archivebox",
            tint: Theme.info
        ) {
            Text(BackupFormatting.bytes(snapshot.totalBytes))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        if let available = snapshot.availableBytes, BackupService.isLowDiskSpace(available) {
            InlineNotice(
                kind: .warning,
                title: "磁盘空间不足",
                message: Lf("备份目录所在磁盘仅剩 %@，低于建议的 1.5 GB；备份可能失败，请先清理空间。", BackupFormatting.bytes(available))
            )
            .padding(12)
        }
        if snapshot.currentBackup == nil, !snapshot.currentVersion.isEmpty {
            InlineNotice(
                kind: .warning,
                title: "当前版本未备份",
                message: Lf("当前微信 %@ 还没有官方备份；安装 Hook 或还原前请先「立即备份」。", backupVersionText(snapshot))
            )
            .padding(12)
        }
        if commandLineToolsReady == false {
            InlineNotice(
                kind: .warning,
                title: "未安装 Command Line Tools",
                message: "仅备份微信不依赖它；安装 Hook 前需要先安装 Command Line Tools。"
            )
            .padding(12)
        }
    }

    private func weChatBackupRow(_ backup: WeChatBackupEntry, isCurrent: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "archivebox.fill")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Theme.info)
                .frame(width: 18, alignment: .center)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(backup.versionDisplay.isEmpty ? L("未知版本") : backup.versionDisplay)
                        .font(.callout)
                    if isCurrent {
                        PillLabel(text: "当前版本", color: Theme.success, symbol: "checkmark")
                    }
                }
                Text(Lf("%@ · %@", BackupFormatting.bytes(backup.byteCount), UIFormat.relative(backup.modifiedAt)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(backup.fileName)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(backup.url.path)
            }
            Spacer(minLength: 8)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([backup.url])
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("在 Finder 中显示"))
            .accessibilityLabel(Lf("在 Finder 中显示 %@", backup.fileName))
            Button {
                pendingWeChatBackupDelete = backup
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.danger)
            }
            .buttonStyle(.plain)
            .disabled(isWeChatBackupRunning || isBackupCleanupRunning)
            .help(L("删除该备份"))
            .accessibilityLabel(Lf(
                "删除备份 %@",
                backup.versionDisplay.isEmpty ? L("未知版本") : backup.versionDisplay
            ))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func weChatBackupActions(_ snapshot: WeChatBackupSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    startWeChatBackup()
                } label: {
                    Label(L(isWeChatBackupRunning ? "正在备份…" : "立即备份"), systemImage: "archivebox")
                }
                .buttonStyle(.glassProminent)
                .tint(Theme.info)
                .disabled(isWeChatBackupRunning || isBackupCleanupRunning || store.isHookOperationInFlight)
                .help(L("完整备份当前官方微信 App"))
                .accessibilityHint(L("备份当前版本的官方微信，约需 1–2 分钟"))

                Button {
                    prepareWeChatCleanup(snapshot)
                } label: {
                    Label(L("清理旧备份…"), systemImage: "trash")
                }
                .buttonStyle(.glass)
                .disabled(isWeChatBackupRunning || isBackupCleanupRunning || snapshot.cleanupPlan.isEmpty)
                .help(snapshot.cleanupPlan.isEmpty ? L("没有可清理的旧备份") : L("保留最新一份与当前微信版本备份，删除更旧的备份"))

                Button {
                    openBackupsDirectory()
                } label: {
                    Label(L("打开备份目录"), systemImage: "folder")
                }
                .buttonStyle(.glass)

                Spacer()
            }
            if store.isHookOperationInFlight {
                Text(L("Hook 安装或还原进行中；完成后可备份微信。"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if snapshot.cleanupPlan.isEmpty {
                Text(L("没有可清理的旧备份、残留 .part 或孤立的 entitlements 文件。"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text(Lf(
                    "可清理 %d 个文件，预计释放 %@。",
                    snapshot.cleanupPlan.itemCount,
                    BackupFormatting.bytes(snapshot.cleanupPlan.freedBytes)
                ))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
    }

    private var dataBackupMaintenanceSettings: some View {
        SettingsSection(
            title: "数据备份与清理",
            footer: "数据目录：~/Library/Application Support/WeChatAI。",
            help: "导出为 zip，根目录含 backup-manifest.json（App 版本、时间、包含项与 schema）。不会打包 cosyvoice/models、venv 或运行日志。"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if let breakdown = dataStorageBreakdown {
                    ForEach(breakdown.items) { item in
                        storageRow(item)
                        SettingsDivider()
                    }
                    SettingsRow(
                        title: "合计",
                        subtitle: Lf("%d 个文件", breakdown.totalFiles),
                        symbol: "externaldrive.fill",
                        tint: .secondary
                    ) {
                        Text(BackupFormatting.bytes(breakdown.totalBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LoadingState(title: "正在统计数据占用…")
                }

                SettingsDivider()
                VStack(alignment: .leading, spacing: 10) {
                    DataBackupExportButton()
                    HStack(spacing: 8) {
                        Button {
                            prepareRuntimeLogCleanup()
                        } label: {
                            Label(L("清理运行日志…"), systemImage: "doc.text.magnifyingglass")
                        }
                        .buttonStyle(.glass)
                        .disabled(isBackupCleanupRunning || isScanningBackupData || (runtimeLogCleanupPlan?.isEmpty ?? true))
                        .help(L("删除崩溃报告、bridge 日志与账号日志；不可恢复"))

                        Button {
                            prepareTemporaryFileCleanup()
                        } label: {
                            Label(L("清理临时文件…"), systemImage: "clock.arrow.circlepath")
                        }
                        .buttonStyle(.glass)
                        .disabled(isBackupCleanupRunning || isScanningBackupData || (temporaryFilesCleanupPlan?.isEmpty ?? true))
                        .help(L("删除 updates/ 与 runtime/ 下超过 24 小时的文件"))

                        Spacer()
                    }
                    if let plan = runtimeLogCleanupPlan {
                        Text(plan.isEmpty
                             ? L("没有可清理的运行日志。")
                             : Lf("运行日志可清理 %d 个文件，约 %@。", plan.itemCount, BackupFormatting.bytes(plan.freedBytes)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if let plan = temporaryFilesCleanupPlan {
                        Text(plan.isEmpty
                             ? L("没有超过 24 小时的临时文件。")
                             : Lf("临时文件可清理 %d 项，约 %@。", plan.itemCount, BackupFormatting.bytes(plan.freedBytes)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if isBackupCleanupRunning {
                        ProgressPanel(title: "正在清理", detail: "删除所选文件并统计实际释放空间…")
                    }
                    if let backupMaintenanceError {
                        InlineNotice(kind: .warning, title: "部分操作未完成", message: backupMaintenanceError)
                    }
                }
                .padding(14)
            }
        }
    }

    private func storageRow(_ item: DataStorageItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: item.category.symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .center)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.category.title)
                    .font(.callout)
                Text(UIFormat.compactPath(item.url.path))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.url.path)
            }
            Spacer(minLength: 8)
            Text(BackupFormatting.bytes(item.byteCount))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func backupVersionText(_ snapshot: WeChatBackupSnapshot) -> String {
        guard !snapshot.currentVersion.isEmpty else { return L("未检测到微信") }
        return snapshot.currentBuild.isEmpty
            ? snapshot.currentVersion
            : "\(snapshot.currentVersion) (\(snapshot.currentBuild))"
    }

    private var resolvedWeChatAppPath: String {
        BackupService.resolveWeChatAppPath(
            configuredPath: store.settings.hook.wechatPath,
            detectedPath: store.hookStatus.wechatDetectedPath,
            installedPaths: HookManager.discoveredWeChatPaths()
        )
    }

    private var bridgeRuntimeFiles: [String] {
        let path = store.hookStatus.versionConfigFile
        return path.isEmpty ? [] : [path]
    }

    // MARK: Data & backup actions

    private func refreshBackupOverview() async {
        guard !isScanningBackupData else { return }
        isScanningBackupData = true
        let appPath = resolvedWeChatAppPath
        let installation = WeChatInstallation.inspect(path: appPath)
        let version = installation.version.isEmpty ? store.hookStatus.wechatVersion : installation.version
        let build = installation.build.isEmpty ? store.hookStatus.wechatBuild : installation.build
        let inUsePaths = bridgeRuntimeFiles

        async let snapshotRequest = backupService.scanWeChatBackups(currentVersion: version, currentBuild: build)
        async let storageRequest = backupService.dataStorageBreakdown()
        async let logsRequest = backupService.scanRuntimeLogs()
        async let tempRequest = backupService.scanTemporaryFiles(inUsePaths: inUsePaths)
        let (snapshot, storage, logs, temporary) = await (snapshotRequest, storageRequest, logsRequest, tempRequest)

        weChatBackupSnapshot = snapshot
        dataStorageBreakdown = storage
        runtimeLogCleanupPlan = logs
        temporaryFilesCleanupPlan = temporary
        let tools = await CommandLineTools.status()
        commandLineToolsReady = tools.isReady
        isScanningBackupData = false
    }

    private func startWeChatBackup() {
        guard !isWeChatBackupRunning else { return }
        isWeChatBackupRunning = true
        weChatBackupError = nil
        let appPath = resolvedWeChatAppPath
        Task {
            do {
                guard let script = AppResources.manageScript else {
                    throw BackupServiceError.scriptMissing
                }
                let tools = await CommandLineTools.status()
                commandLineToolsReady = tools.isReady
                let entry = try await backupService.backupWeChat(appPath: appPath, scriptURL: script)
                toast.show(
                    Lf("微信已备份：%@", BackupFormatting.bytes(entry.byteCount)),
                    tone: .success,
                    symbol: "archivebox"
                )
                await refreshBackupOverview()
            } catch {
                weChatBackupError = error.localizedDescription
                toast.show(Lf("备份失败：%@", error.localizedDescription), tone: .error)
            }
            isWeChatBackupRunning = false
        }
    }

    private func deleteWeChatBackup(_ entry: WeChatBackupEntry) {
        Task {
            do {
                let result = try await backupService.deleteWeChatBackup(entry)
                toast.show(
                    Lf("已删除微信备份，释放 %@", BackupFormatting.bytes(result.freedBytes)),
                    tone: .success,
                    symbol: "trash"
                )
                await refreshBackupOverview()
            } catch {
                toast.show(Lf("删除失败：%@", error.localizedDescription), tone: .error)
            }
        }
    }

    private func prepareWeChatCleanup(_ snapshot: WeChatBackupSnapshot) {
        let plan = snapshot.cleanupPlan
        guard !plan.isEmpty else {
            toast.show("没有可清理的旧备份", tone: .info)
            return
        }
        pendingBackupCleanup = BackupCleanupPrompt(kind: .weChat(plan))
    }

    private func prepareRuntimeLogCleanup() {
        guard let plan = runtimeLogCleanupPlan, !plan.isEmpty else {
            toast.show("没有可清理的运行日志", tone: .info)
            return
        }
        pendingBackupCleanup = BackupCleanupPrompt(kind: .runtimeLogs(plan))
    }

    private func prepareTemporaryFileCleanup() {
        guard let plan = temporaryFilesCleanupPlan, !plan.isEmpty else {
            toast.show("没有超过 24 小时的临时文件", tone: .info)
            return
        }
        pendingBackupCleanup = BackupCleanupPrompt(kind: .temporaryFiles(plan))
    }

    private func runBackupCleanup(_ prompt: BackupCleanupPrompt) {
        guard !isBackupCleanupRunning else { return }
        isBackupCleanupRunning = true
        backupMaintenanceError = nil
        Task {
            let result: BackupCleanupResult
            let successMessage: String
            switch prompt.kind {
            case .weChat(let plan):
                result = await backupService.cleanWeChatBackups(plan)
                successMessage = Lf("已清理旧备份，释放 %@", BackupFormatting.bytes(result.freedBytes))
            case .runtimeLogs(let plan):
                result = await backupService.cleanRuntimeLogs(plan)
                successMessage = Lf("已清理运行日志，释放 %@", BackupFormatting.bytes(result.freedBytes))
            case .temporaryFiles(let plan):
                result = await backupService.cleanTemporaryFiles(plan)
                successMessage = Lf("已清理临时文件，释放 %@", BackupFormatting.bytes(result.freedBytes))
            }
            if result.failures.isEmpty {
                toast.show(successMessage, tone: .success, symbol: "trash")
            } else {
                let message = Lf(
                    "有 %d 个文件未能删除；已释放 %@。",
                    result.failures.count,
                    BackupFormatting.bytes(result.freedBytes)
                )
                backupMaintenanceError = message
                toast.show(message, tone: .warning, symbol: "exclamationmark.triangle")
            }
            await refreshBackupOverview()
            isBackupCleanupRunning = false
        }
    }

    private func openBackupsDirectory() {
        try? FileManager.default.createDirectory(
            at: AppPaths.backupsDirectory,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.open(AppPaths.backupsDirectory)
    }

    private func openFeedbackPage() {
        guard let url = URL(string: "https://github.com/Gusion1017/WeChat-ChatBot-Mac/issues") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    @ViewBuilder
    private func backupCleanupSheet(_ prompt: BackupCleanupPrompt) -> some View {
        switch prompt.kind {
        case .weChat(let plan):
            ConfirmSheet(
                title: "清理旧备份",
                message: Lf(
                    "将删除 %d 个文件，释放约 %@；最新一份备份会保留。",
                    plan.itemCount,
                    BackupFormatting.bytes(plan.freedBytes)
                ),
                details: weChatCleanupDetails(plan),
                confirmTitle: "清理"
            ) {
                runBackupCleanup(prompt)
            }
        case .runtimeLogs(let plan):
            ConfirmSheet(
                title: "清理运行日志",
                message: Lf(
                    "将删除 %d 个日志文件，释放约 %@。",
                    plan.itemCount,
                    BackupFormatting.bytes(plan.freedBytes)
                ),
                details: [
                    "包括崩溃报告、bridge 日志与各账号的日志目录。",
                    "日志用于排查问题，删除后不可恢复。"
                ],
                confirmTitle: "清理"
            ) {
                runBackupCleanup(prompt)
            }
        case .temporaryFiles(let plan):
            ConfirmSheet(
                title: "清理临时文件",
                message: Lf(
                    "将删除 %d 个超过 24 小时的文件或目录，释放约 %@。",
                    plan.itemCount,
                    BackupFormatting.bytes(plan.freedBytes)
                ),
                details: [
                    "包括 updates/ 与 runtime/ 下的旧文件。",
                    "当前 bridge 正在使用的配置不会被删除。"
                ],
                confirmTitle: "清理"
            ) {
                runBackupCleanup(prompt)
            }
        }
    }

    private func weChatCleanupDetails(_ plan: WeChatBackupCleanupPlan) -> [String] {
        var details: [String] = []
        if let kept = plan.keptBackup {
            details.append(Lf(
                "保留最新备份：%@（%@）",
                kept.versionDisplay.isEmpty ? L("未知版本") : kept.versionDisplay,
                BackupFormatting.bytes(kept.byteCount)
            ))
        }
        if let current = plan.keptCurrentBackup {
            details.append(Lf(
                "保留当前版本备份：%@（%@）",
                current.versionDisplay.isEmpty ? L("未知版本") : current.versionDisplay,
                BackupFormatting.bytes(current.byteCount)
            ))
        }
        if !plan.backups.isEmpty {
            details.append(Lf("删除 %d 份更旧的官方备份。", plan.backups.count))
        }
        if !plan.staleParts.isEmpty {
            details.append(Lf("删除 %d 个未完成的 .part 文件。", plan.staleParts.count))
        }
        if !plan.orphanEntitlements.isEmpty {
            details.append(Lf("删除 %d 个没有对应备份的 entitlements 文件。", plan.orphanEntitlements.count))
        }
        details.append("清理后无法撤销；需要时可在「微信备份」重新备份当前版本。")
        return details
    }

    // MARK: Info

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0-dev"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }

    private var architecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }
}

// MARK: - Saved account row

/// One entry of the saved-account list: active marker, masked ID, last-used hint and Finder shortcut.
private struct SavedAccountRow: View {
    let account: SavedWeChatAccount

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: account.isActive ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(account.isActive ? Theme.success : Color.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(L(account.maskedID))
                        .font(.callout.weight(.medium))
                        .textSelection(.enabled)
                    if account.isActive {
                        PillLabel(text: "当前", color: Theme.success)
                    }
                }
                HStack(spacing: 4) {
                    if let lastUsedAt = account.lastUsedAt {
                        Text(L("最近使用") + " " + UIFormat.relative(lastUsedAt))
                    } else {
                        Text(L("尚未使用"))
                    }
                    Text("·")
                    Text(UIFormat.compactPath(account.directory.path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(account.directory.path)
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([account.directory])
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("在 Finder 中显示"))
            .accessibilityLabel(L("在 Finder 中显示") + " " + L(account.maskedID))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - About link row

/// A full-width About row that opens a GitHub project page.
///
/// Links are file-private and hard-coded: the app never fetches anything by itself,
/// the default browser is only opened when the row is clicked. Explicit foreground
/// styles keep the label readable in both appearances instead of inheriting the
/// default blue link tint, while `arrow.up.right` marks the row as leaving the app.
private struct TechLinkRow: View {
    let title: String
    let symbol: String
    /// 本项目中的实际用途/角色。
    var subtitle: String? = nil
    /// Display path, e.g. `github.com/frida/frida`.
    let repo: String
    let license: String
    /// Destination shown to the browser; a literal so no network work happens on render.
    let urlString: String
    var tint: Color = .secondary

    var body: some View {
        if let destination = URL(string: urlString) {
            Link(destination: destination) {
                label
            }
            .buttonStyle(.plain)
            .help(Lf("在 GitHub 打开 %@", title))
            .accessibilityLabel(Text(Lf("在 GitHub 打开 %@，%@，%@", title, repo, license)))
        } else {
            label
        }
    }

    private var label: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 18, alignment: .center)
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title))
                    .font(.callout)
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(L(subtitle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(detail)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            Image(systemName: "arrow.up.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    /// Monospaced repo path plus the license in the standard caption. Rendered as a
    /// single attributed line, so `.middle` truncation keeps both the owner and the
    /// license visible in narrow windows.
    private var detail: AttributedString {
        var path = AttributedString(repo)
        path.font = .system(.caption, design: .monospaced)
        var suffix = AttributedString(" · \(license)")
        suffix.font = .caption
        path.append(suffix)
        return path
    }
}

// MARK: - Log buffer maintenance

/// 维护区的“清空日志”行独立成子视图：只有它观察 `store.logs`，日志高频追加时
/// 不会让整个设置页（大量玻璃卡片）随每条日志重新求值。
private struct LogBufferMaintenanceRow: View {
    @Environment(AppStore.self) private var store
    @Environment(ToastCenter.self) private var toast
    @State private var isConfirmingClear = false

    var body: some View {
        SettingsRow(
            title: "日志缓冲",
            subtitle: "内存中最多保留 2000 条运行日志",
            symbol: "text.alignleft",
            tint: Theme.info
        ) {
            Button(L("清空日志")) {
                isConfirmingClear = true
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .disabled(store.logs.isEmpty)
            .confirmationDialog(
                "清空运行日志",
                isPresented: $isConfirmingClear
            ) {
                Button(L("清空"), role: .destructive) {
                    store.clearLogs()
                    toast.show("日志已清空", tone: .info, symbol: "trash")
                }
                Button(L("取消"), role: .cancel) {}
            } message: {
                Text(L("只清空内存与当前界面的日志缓冲；磁盘历史日志文件不受影响。"))
            }
        }
    }
}

// MARK: - Data backup export control

/// 「导出数据备份…」入口：设置页与首次向导共用同一套保存面板、进度与错误展示。
///
/// 真正的文件整理、zip 与清单生成由 BackupService 完成；本控件只负责选择位置、
/// 展示进度与结果，避免两个页面各写一份导出逻辑。
struct DataBackupExportButton: View {
    @Environment(AppStore.self) private var store
    @Environment(ToastCenter.self) private var toast
    @State private var service = BackupService()
    @State private var isExporting = false
    @State private var progress: DataBackupProgress?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                chooseDestinationAndExport()
            } label: {
                Label(L("导出数据备份…"), systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.glass)
            .disabled(isExporting)
            .help(L("导出配置、账号数据、记忆、媒体与音色为 zip"))
            .accessibilityHint(L("选择保存位置后开始导出；不含运行日志、模型与虚拟环境"))

            if isExporting || progress != nil {
                ProgressPanel(
                    title: progressTitle,
                    detail: progressDetail,
                    progress: progress?.fraction
                )
            }
            if let errorMessage {
                InlineNotice(kind: .danger, title: "数据备份导出失败", message: errorMessage)
            }
        }
    }

    private var progressTitle: String {
        switch progress?.stage {
        case .preparing: L("正在准备导出")
        case .copying: L("正在整理数据")
        case .writingManifest: L("正在写入备份清单")
        case .compressing: L("正在压缩备份")
        case .finished: L("导出完成")
        case nil: L("正在导出数据备份")
        }
    }

    private var progressDetail: String? {
        guard let stage = progress?.stage,
              case .copying(let path, _, _) = stage else { return nil }
        return Lf("正在复制 %@", path)
    }

    private func chooseDestinationAndExport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "wechatai-backup-\(UIFormat.fileDate.string(from: Date())).zip"
        panel.title = L("导出数据备份")
        panel.message = L("包含配置、账号数据、记忆、媒体与音色；不含运行日志、模型与虚拟环境。")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isExporting = true
        errorMessage = nil
        progress = DataBackupProgress(fraction: 0, stage: .preparing)
        Task {
            do {
                // 先把运行中的 SQLite WAL 合并回主库，再拷贝出稳定快照（不需要停止机器人）。
                await store.prepareDataBackup()
                let result = try await service.exportDataBackup(to: url) { value in
                    Task { @MainActor in progress = value }
                }
                progress = DataBackupProgress(fraction: 1, stage: .finished)
                toast.show(
                    Lf("数据备份已导出：%@", BackupFormatting.bytes(result.byteCount)),
                    tone: .success,
                    symbol: "archivebox"
                )
            } catch {
                errorMessage = error.localizedDescription
                toast.show(Lf("导出失败：%@", error.localizedDescription), tone: .error)
            }
            isExporting = false
            progress = nil
        }
    }
}
