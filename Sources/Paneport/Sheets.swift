import SwiftUI

// SSH profiles remain separate from Macs paired in Paneport.
struct Setup: View {
    @ObservedObject var model: Workspace
    let editing: Bool
    @PaneportViewState private var host = ""
    @PaneportViewState private var user = ""
    @FocusState private var enteringHost: Bool
    private var target: Endpoint { Endpoint(host: host, user: user) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if editing {
                Label("添加 SSH 连接", systemImage: "terminal").font(.title2.weight(.semibold))
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Text("主机名或 IP 地址")
                    TextField("studio.local", text: $host)
                        .focused($enteringHost).disableAutocorrection(true)
                        .accessibilityLabel("主机名或 IP 地址")
                }
                GridRow {
                    Text("远端账户")
                    TextField("账户短名称", text: $user)
                        .disableAutocorrection(true).accessibilityLabel("远端账户")
                }
            }
            .textFieldStyle(.roundedBorder).controlSize(.large)
            Text("使用已配置的 SSH 密钥获取窗口标题和预览。本机只记住地址和账户。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Spacer()
                if editing {
                    Button("取消") { model.editing = false }.keyboardShortcut(.cancelAction)
                }
                Button("通过 SSH 浏览") {
                    model.editing = false
                    model.settings = false
                    model.browse(target)
                }.buttonStyle(PrimaryAction()).keyboardShortcut(.defaultAction).disabled(!target.valid)
            }
        }
        .frame(maxWidth: editing ? 390 : .infinity)
        .onAppear { enteringHost = editing }
    }
}

struct SignIn: View {
    @ObservedObject var model: Workspace
    @PaneportViewState private var secret = ""
    @PaneportViewState private var remember = false
    @FocusState private var focus: Bool
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(spacing:13) {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:51,height:51)
                VStack(alignment:.leading,spacing:5) {
                    Text(model.desktopLogin ? "登录远端桌面" : "登录远端 Mac").font(.title3.weight(.semibold))
                    Text(model.device?.id ?? "").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            SecureField("远端登录密码",text:$secret)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($focus)
            if model.canRememberLogin {
                Toggle("在这台 Mac 上记住密码", isOn: $remember)
                    .help("登录成功后加密保存在本机。可在“我的设备”中更改或忘记密码。")
            }
            if !model.loginHint.isEmpty {
                Text(model.loginHint).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(model.desktopLogin
                 ? "请先断开其他高性能共享。登录后，远端 Mac 的实体显示器可能变黑。"
                 : "连接时会临时调整所选窗口的位置和大小。请先断开其他高性能屏幕共享。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button("取消") { secret=""; model.cancelLogin() }.keyboardShortcut(.cancelAction)
                Button("连接并打开") {
                    let value=secret
                    secret=""
                    model.signIn(value, remember: remember)
                }.keyboardShortcut(.defaultAction).buttonStyle(PrimaryAction()).disabled(secret.isEmpty)
            }
        }.padding(25).frame(width:405)
        .onAppear { remember = model.rememberByDefault; focus = true }
        .onDisappear { secret="" }
    }
}

struct Preferences: View {
    @ObservedObject var model: Workspace
    @PaneportViewState private var removing: Endpoint?
    @PaneportViewState private var advanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Text("设置").font(.title2.weight(.semibold))
                Spacer()
                Button("完成") { model.settings = false }.keyboardShortcut(.cancelAction)
            }
            VStack(alignment: .leading, spacing: 9) {
                Label("屏幕共享", systemImage: "display").font(.headline)
                Picker("屏幕共享方式", selection: $model.screenClient) {
                    Text("内嵌桌面").tag(Workspace.ScreenClient.embedded)
                    Text("苹果自带屏幕共享").tag(Workspace.ScreenClient.apple)
                }.pickerStyle(.segmented).labelsHidden()
                Text(model.screenClient == .embedded
                     ? "已配对的 Mac 可在桌面和应用窗口之间切换，无需重新登录。"
                     : "下次从设备页共享屏幕时，由苹果客户端登录和断开。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.stage != .desktop {
                Divider()
                DisclosureGroup("高级连接设置", isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Label("SSH 连接", systemImage: "terminal").font(.headline)
                            Spacer()
                            Link("配置指南", destination: URL(string: "https://github.com/puzige/paneport#readme")!)
                                .font(.callout)
                        }
                        if !model.devices.isEmpty {
                            ScrollView {
                                VStack(spacing: 6) {
                                    ForEach(model.devices) { device in
                                        HStack(spacing: 12) {
                                            Text(device.id).lineLimit(1).truncationMode(.middle)
                                            Spacer()
                                            Button("浏览") {
                                                model.settings = false
                                                model.browse(device)
                                            }
                                            Button("移除…") { removing = device }
                                        }
                                        .padding(.horizontal, 12).frame(height: 40)
                                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                                    }
                                }
                            }.frame(height: min(86, CGFloat(model.devices.count) * 46 - 6))
                            Divider()
                        }
                        Setup(model: model, editing: false)
                    }.padding(.top, 14)
                }
            }
        }
        .padding(24).frame(width: 472)
        .alert("从本机移除这个 SSH 地址？",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { model.forget(item) }
        } message: { item in
            Text(item == model.device && model.connected
                 ? "将断开当前连接，保留远端应用窗口。"
                 : "将从最近使用的 SSH 地址中移除“\(item.id)”。")
        }
    }
}
