import AppKit
import SwiftUI

private enum DevicePage: String, CaseIterable {
    case mine = "我的设备"
    case nearby = "附近的 Mac"
    case sharing = "共享这台 Mac"

    var symbol: String {
        switch self {
        case .mine: return "desktopcomputer"
        case .nearby: return "dot.radiowaves.left.and.right"
        case .sharing: return "rectangle.on.rectangle"
        }
    }
}

struct DevicesView: View {
    @ObservedObject var model: Workspace
    @ObservedObject private var center = DeviceCenter.shared
    @PaneportViewState private var page: DevicePage = .mine
    @AppStorage("directInputEnabled") private var directInputEnabled = false
    @AppStorage("nativeInputEnabled") private var nativeInputEnabled = false
    @PaneportViewState private var inputAllowed = false
    @PaneportViewState private var adding = false
    @PaneportViewState private var removing: KnownMac?
    @PaneportViewState private var pairAgain = false
    @PaneportViewState private var address = ""
    @PaneportViewState private var entireScreen = false
    @PaneportViewState private var account = ""

    var body: some View {
        Group {
            if let prompt = center.pairing {
                verification(prompt)
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        notice
                        switch page {
                        case .mine: knownDevices
                        case .nearby: discovery
                        case .sharing: sharing
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 26)
                }
            }
        }
        .onAppear {
            if center.devices.isEmpty && model.notice.isEmpty { page = .nearby }
        }
        .onChange(of: center.pairing != nil, initial: true) { _, pairing in
            if pairing {
                model.settings = false
                model.editing = false
                adding = false
                removing = nil
            }
        }
        .onChange(of: center.devices) { previous, current in
            if current.contains(where: { mac in
                mac.canBrowse && !previous.contains(where: { $0.id == mac.id && $0.canBrowse })
            }) { page = .mine }
        }
        .onChange(of: page) { _, value in
            if value == .sharing { center.refreshPermissions(); inputAllowed = (nativeInputEnabled || directInputEnabled) ? DirectInput.authorized : AXIsProcessTrusted() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if page == .sharing { center.refreshPermissions(); inputAllowed = (nativeInputEnabled || directInputEnabled) ? DirectInput.authorized : AXIsProcessTrusted() }
        }
        .alert(removalTitle, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { mac in
            Button("取消", role: .cancel) {}
            Button(pairAgain ? "移除并查找" : "移除配对", role: .destructive) {
                center.forget(mac)
                if pairAgain {
                    page = .nearby
                    center.discover()
                }
            }
        } message: { mac in
            Text(removalEffect(mac))
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
                VStack(alignment:.leading) {
                    Text("Paneport").font(.system(size: 17, weight: .semibold))
                    Text("PREVIEW  0.4").font(.caption2.weight(.semibold)).foregroundStyle(.tint)
                }
            }
            .padding(.leading, 7).frame(height: 64)
            ForEach(DevicePage.allCases, id: \.self) { tab in
                let selected = page == tab
                Button { page = tab } label: {
                    HStack(spacing: 7) {
                        Image(systemName: tab.symbol).frame(width: 20).foregroundStyle(.tint)
                        Text(tab.rawValue).lineLimit(1).minimumScaleFactor(0.88)
                            .fontWeight(selected ? .medium : .regular)
                        Spacer(minLength: 0)
                        if tab == .sharing && center.sharing {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                .accessibilityLabel("共享已开启")
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 35)
                    .background(selected ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
            Divider().padding(.bottom, 7)
            Button { model.settings = true } label: {
                Label("设置", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).keyboardShortcut(",").help("屏幕共享方式与 SSH 连接")
            .padding(.horizontal, 12).padding(.bottom, 19)
        }
        .padding(.horizontal, 12).frame(width: 182).background(.bar)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(page.rawValue).font(.system(size: 21, weight: .semibold))
            if center.busy {
                ProgressView().controlSize(.small).accessibilityLabel("正在连接")
            }
            Spacer()
            if page != .sharing {
                if page != .nearby || !center.nearby.isEmpty {
                    Button { center.discover() } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless).keyboardShortcut("r")
                    .accessibilityLabel("重新查找设备").help("重新查找设备 ⌘R")
                }
                Button { adding = true } label: {
                    Label("通过地址连接", systemImage: "plus")
                }
                .keyboardShortcut("n").popover(isPresented: $adding, arrowEdge: .bottom) {
                    addAddress
                }
            }
        }
        .disabled(center.busy).frame(height: 68)
    }

    private var addAddress: some View {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = ScreenSharing.destination(host) != nil
        let needsAccount = entireScreen && model.screenClient == .embedded
        let accountValid = Endpoint(host: host, user: account).valid
        return VStack(alignment: .leading, spacing: 12) {
            Text("连接另一台 Mac").font(.headline)
            Picker("共享方式", selection: $entireScreen) {
                Text("应用与窗口").tag(false)
                Text("屏幕共享").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            TextField("主机名或 IPv4 地址", text: $address)
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .accessibilityLabel("主机名或 IPv4 地址")
            if needsAccount {
                TextField("远端账户短名称", text: $account)
                    .textFieldStyle(.roundedBorder).controlSize(.large).disableAutocorrection(true)
                    .accessibilityLabel("远端账户短名称")
            }
            Text(!host.isEmpty && !valid ? "请输入主机名或 IPv4 地址，无需端口号。" :
                 needsAccount && !account.isEmpty && valid && !accountValid ? "请输入远端账户的短名称。" :
                 needsAccount ? "仅连接桌面。若要在同一次登录中切换应用与窗口，请先配对。" :
                 entireScreen ? "将在苹果“屏幕共享”中登录。" :
                 "请在对方的 Paneport 中开启“共享这台 Mac”。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { adding = false }.keyboardShortcut(.cancelAction)
                Button(entireScreen ? (needsAccount ? "下一步" : "打开屏幕共享") : "请求配对") {
                    adding = false
                    model.notice = ""
                    if entireScreen { model.shareScreen(.address(host, user: account)) }
                    else { center.pair(address: host) }
                }.keyboardShortcut(.defaultAction).disabled(!valid || (needsAccount && !accountValid) || center.busy)
            }
        }.padding(18).frame(width: 330)
    }

    @ViewBuilder private var notice: some View {
        let message = center.message.isEmpty ? model.notice : center.message
        if !message.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "info.circle.fill").foregroundStyle(.tint)
                Text(message).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if center.needsNetworkPermission || message == PeerFailure.localNetwork.localizedDescription {
                    if center.busy {
                        Button("取消连接") { center.reject() }
                    }
                    settingsButton("com.apple.preference.security?Privacy_LocalNetwork", label: "打开隐私与安全性，检查本地网络")
                }
                Spacer(minLength: 0)
                Button {
                    if center.message.isEmpty { model.notice = "" } else { center.message = "" }
                } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("关闭提示")
            }
            .padding(12).background(.tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder private var knownDevices: some View {
        if center.devices.isEmpty {
            empty(symbol: "desktopcomputer", title: "还没有配对的 Mac") {
                Button("查找附近的 Mac") { page = .nearby }.buttonStyle(PrimaryAction())
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(center.devices) { mac in
                        let online = center.isOnline(mac)
                        deviceRow(name: mac.name, online: online,
                                  detail: mac.canConnectHere ? "已授权访问本机" : "") {
                            if mac.canBrowse {
                                Button {
                                    model.shareScreen(.paired(mac))
                                } label: {
                                    HStack(spacing: 4) {
                                        Text("屏幕共享")
                                        if model.screenClient == .apple {
                                            Image(systemName: "arrow.up.right").font(.caption)
                                        }
                                    }
                                }
                                .accessibilityLabel("屏幕共享，" + mac.name)
                                .help(model.screenClient == .apple ? "用苹果屏幕共享打开" : "在 Paneport 中打开整个桌面")
                                Button("应用与窗口") {
                                    model.notice = ""
                                    center.message = ""
                                    model.browsePaired(mac)
                                }
                                .help(online ? "浏览这台 Mac 的窗口" : "尝试使用上次的地址连接")
                            } else if let peer = center.nearby.first(where: { $0.id == mac.id }) {
                                Button("请求访问") { pair(peer) }
                            }
                            Menu {
                                if model.hasLogin(mac.id) {
                                    Button("下次连接时更改密码…") { model.changeLogin(mac) }
                                    Button("忘记密码") { model.forgetLogin(mac.id) }
                                    Divider()
                                }
                                Button("重新配对…") { remove(mac, thenPair: true) }
                                Button("移除配对…", role: .destructive) { remove(mac) }
                            } label: {
                                Image(systemName: "ellipsis.circle").font(.system(size: 16))
                            }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel("管理\(mac.name)").help("管理设备")
                        }
                    }
                }.padding(.bottom, 20)
            }
        }
    }

    @ViewBuilder private var discovery: some View {
        if center.nearby.isEmpty {
            empty(symbol: "dot.radiowaves.left.and.right",
                  title: center.scanning ? "暂未发现新的 Mac" : "无法查找附近的 Mac") {
                Text("请在两端的“隐私与安全性 → 本地网络”中允许 Paneport，并在同一局域网的另一台 Mac 上开启“共享这台 Mac”。")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 305)
                HStack(spacing: 10) {
                    if !center.needsNetworkPermission {
                        settingsButton("com.apple.preference.security?Privacy_LocalNetwork", label: "打开隐私与安全性，检查本地网络")
                    }
                    Button("重新查找") { center.discover() }.buttonStyle(PrimaryAction()).keyboardShortcut("r")
                }
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(center.nearby) { mac in
                        deviceRow(name: mac.name, online: true, detail: "") {
                            Button("配对") { pair(mac) }
                        }
                    }
                }.padding(.bottom, 20)
            }
        }
    }

    private func empty<Content: View>(symbol: String, title: String,
                                      @ViewBuilder actions: () -> Content) -> some View {
        VStack(spacing: 15) {
            Image(systemName: symbol).font(.system(size: 47, weight: .light))
                .foregroundStyle(.tint).accessibilityHidden(true)
            Text(title).font(.title3.weight(.medium))
            actions()
        }
        .disabled(center.busy).padding(.bottom, 46).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func deviceRow<Content: View>(name: String, online: Bool, detail: String,
                                         @ViewBuilder actions: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").font(.system(size: 22, weight: .regular))
                .foregroundStyle(online ? Color.accentColor : Color.secondary)
                .frame(width: 42, height: 42)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).lineLimit(1).truncationMode(.middle).font(.system(size: 14, weight: .medium)).help(name)
                HStack(spacing: 5) {
                    Circle().fill(online ? .green : .secondary).frame(width: 7, height: 7)
                    Text(online ? "在线" : "离线")
                    if !detail.isEmpty { Text("·  " + detail) }
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            actions().disabled(center.busy)
        }
        .padding(15)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.08), lineWidth: 1))
    }

    private var sharing: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.system(size: 27)).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(DeviceCenter.localName).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(center.opening ? "正在开启共享…" : center.sharing ? "共享已开启" : center.sharingEnabledOnLaunch ? "未能恢复共享" : "共享已关闭")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if center.opening {
                        ProgressView().controlSize(.small)
                        Button("取消") { center.setSharing(false) }
                    } else if !center.sharing && center.sharingEnabledOnLaunch {
                        Button("停止自动恢复") { center.setSharing(false) }
                        Button("重试") { center.setSharing(true) }
                    } else {
                        Toggle("共享这台 Mac", isOn: Binding(get: { center.sharing }, set: { center.setSharing($0) }))
                            .toggleStyle(.switch).labelsHidden()
                    }
                }
                Text("开启共享后，已获准访问本机的配对设备可获取账户短名称。每次刷新会自动列出可核验的普通窗口。即使还没登录桌面，对方也能查看窗口标题和画面、移动窗口或调整大小。共享前请关闭敏感窗口。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("下次打开 Paneport 时会自动恢复已开启的共享。关闭共享后，已登录的桌面需单独断开。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                HStack {
                    permission("屏幕录制", detail: center.captureAllowed ? "已允许" : "显示窗口预览和画面需要此权限。")
                    if !center.captureAllowed {
                        Button("请求权限") { center.requestCapture() }
                    }
                    settingsButton("com.apple.preference.security?Privacy_ScreenCapture", label: "打开屏幕录制设置")
                }
                HStack {
                    permission("屏幕共享", detail: "共享整个屏幕或使用远端键鼠时，请在系统设置中开启。")
                    settingsButton("com.apple.Sharing-Settings.extension", label: "打开共享设置")
                }
                if !inputAllowed {
                    HStack {
                        permission("辅助功能", detail: "未授权时，普通应用窗口只能查看。调整窗口和后台操作需要此权限。")
                        settingsButton("com.apple.preference.security?Privacy_Accessibility", label: "打开辅助功能设置")
                    }
                }
                Divider()
                HStack {
                    permission("后台操作 Chrome", detail: "开启后，已授权设备能直接向所选 Chrome 普通窗口发送点击和文字，无需再验证屏幕共享密码。更改后请刷新窗口列表。")
                    Toggle("后台操作 Chrome", isOn: Binding(get: { directInputEnabled }, set: { enabled in
                        directInputEnabled = enabled
                        if !enabled { center.revokeBackgroundInput() }
                        inputAllowed = (nativeInputEnabled || directInputEnabled) ? DirectInput.authorized : AXIsProcessTrusted()
                    })).toggleStyle(.switch).labelsHidden()
                }
                HStack {
                    permission("后台操作普通应用", detail: "允许已授权设备直接操作所选窗口，无需再验证屏幕共享密码。Chrome 单独设置。更改后请重新选窗。")
                    Toggle("后台操作普通应用", isOn: Binding(get: { nativeInputEnabled }, set: { enabled in
                        guard nativeInputEnabled != enabled else { return }
                        center.nativeInputWillChange()
                        nativeInputEnabled = enabled
                        inputAllowed = (nativeInputEnabled || directInputEnabled) ? DirectInput.authorized : AXIsProcessTrusted()
                    })).toggleStyle(.switch).labelsHidden()
                }
                let clients = center.devices.filter { $0.canConnectHere }
                if !clients.isEmpty {
                    Divider()
                    Text("已授权的设备").font(.headline)
                    ForEach(clients) { mac in
                        HStack {
                            Text(mac.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("撤销访问…") { remove(mac) }
                        }
                    }
                }
            }.padding(.bottom, 20)
        }
    }

    private func permission(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.medium)
            Text(detail).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsButton(_ pane: String, label: String) -> some View {
        Button {
            guard let url = URL(string: "x-apple.systempreferences:" + pane), NSWorkspace.shared.open(url) else {
                center.message = "请手动打开“系统设置”，找到对应的共享或隐私选项。"
                return
            }
        } label: { Label(pane.contains("LocalNetwork") ? "隐私与安全性" : "系统设置", systemImage: "arrow.up.right") }
            .accessibilityLabel(label).help(label)
    }

    private func pair(_ peer: NearbyMac) {
        model.notice = ""
        center.pair(peer)
    }

    private func remove(_ mac: KnownMac, thenPair: Bool = false) {
        pairAgain = thenPair
        removing = mac
    }

    private var removalTitle: String {
        guard let mac = removing else { return "" }
        return pairAgain ? "与“\(mac.name)”重新配对？" : "移除与“\(mac.name)”的配对？"
    }

    private func removalEffect(_ mac: KnownMac) -> String {
        var result = mac.canConnectHere ? "这台设备将无法再通过 Paneport 访问本机的应用与窗口。" : ""
        if mac.canBrowse && !pairAgain { result += "你需要重新配对才能浏览对方的窗口。" }
        if model.hasLogin(mac.id) { result += "本机将忘记已存的屏幕共享密码。" }
        if pairAgain { result += "移除后，请从附近的 Mac 中选择设备并再次配对。" }
        return result + "已登录的屏幕共享需单独断开。"
    }

    private func verification(_ prompt: PairingPrompt) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield").font(.system(size: 42, weight: .light))
                .foregroundStyle(.tint).accessibilityHidden(true)
            Text(prompt.incoming ? "允许“\(prompt.name)”访问这台 Mac？" : "与“\(prompt.name)”配对")
                .font(.title2.bold()).lineLimit(2).truncationMode(.middle)
            Text("请核对两台 Mac 上的配对码，只有完全相同时才确认。")
                .foregroundStyle(.secondary)
            Text(verbatim: prompt.code).font(.system(size: 35, weight: .semibold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.70)
                .tracking(5).padding(.vertical, 12).padding(.horizontal, 25)
                .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("配对码 " + prompt.code.map { String($0) }.joined(separator: " "))
            Text(prompt.incoming
                ? "共享期间，对方可获取本机账户短名称，自动列出可核验的普通窗口，查看标题和画面，并移动或缩放窗口。访问桌面仍需登录。"
                : "对方开启共享后，你可以查看可核验的普通窗口标题和画面、移动窗口并调整大小。刷新列表可查看新窗口。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if prompt.confirmed {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在等待对方确认…")
                    Button("取消") { center.reject() }.keyboardShortcut(.cancelAction)
                }
            } else {
                HStack(spacing: 16) {
                    Button("拒绝") { center.reject() }.keyboardShortcut(.cancelAction)
                    Button(prompt.incoming ? "核对一致，允许访问" : "核对一致，确认配对") {
                        guard let current = center.pairing, current.name == prompt.name,
                              current.code == prompt.code, current.incoming == prompt.incoming, !current.confirmed else { return }
                        center.confirm()
                    }.buttonStyle(PrimaryAction())
                }
            }
        }
        .multilineTextAlignment(.center).frame(maxWidth: 405)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
