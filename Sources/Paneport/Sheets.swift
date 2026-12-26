import SwiftUI

struct Setup: View {
    @ObservedObject var model: Workspace
    let editing: Bool
    @State private var host = ""
    @State private var user = ""
    @FocusState private var enteringHost: Bool
    private var target: Endpoint { Endpoint(host:host,user:user) }

    var body: some View {
        VStack(spacing:16) {
            Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:72,height:72)
            Text(editing ? "添加 Mac" : "连接远端 Mac").font(.system(size:23,weight:.semibold))
            VStack(alignment:.leading,spacing:9) {
                Text("主机名或 IP 地址").font(.callout).foregroundStyle(.secondary)
                TextField("studio.local",text:$host)
                    .focused($enteringHost)
                    .accessibilityLabel("主机名或 IP 地址")
                    .disableAutocorrection(true)
                Text("远端账户").font(.callout).foregroundStyle(.secondary).padding(.top,2)
                TextField("账户短名称",text:$user).accessibilityLabel("远端账户").disableAutocorrection(true)
            }.textFieldStyle(.roundedBorder).controlSize(.large)
            if !editing && !model.notice.isEmpty {
                Label(model.notice,systemImage:"exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
            HStack(spacing:12) {
                if editing {
                    Button("取消") { model.editing=false }.keyboardShortcut(.cancelAction)
                } else {
                    Button("连接设置") { model.settings=true }.buttonStyle(.link)
                    if !model.devices.isEmpty {
                        Menu("最近使用") {
                            ForEach(model.devices) { device in
                                Button(device.id) { model.browse(device) }
                            }
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                }
                Spacer()
                Button("浏览窗口") {
                    model.editing=false
                    model.browse(target)
                }.buttonStyle(PrimaryAction()).keyboardShortcut(.defaultAction).disabled(!target.valid)
            }.padding(.top,5)
        }.frame(width:350)
        .onAppear {
            if !editing { host=model.device?.host ?? "";user=model.device?.user ?? "" }
            enteringHost=true
        }
        .onChange(of:model.device) { _, device in
            if !editing { host=device?.host ?? "";user=device?.user ?? "" }
        }
    }
}

struct SignIn: View {
    @ObservedObject var model: Workspace
    @State private var secret = ""
    @FocusState private var focus: Bool
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(spacing:13) {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:51,height:51)
                VStack(alignment:.leading,spacing:5) {
                    Text("登录远端 Mac").font(.title3.weight(.semibold))
                    Text(model.device?.id ?? "").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            SecureField("远端登录密码",text:$secret)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($focus)
            Text("连接时会临时调整所选窗口的位置和大小。请先断开其他高性能屏幕共享。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button("取消") { secret=""; model.stage = .picker }.keyboardShortcut(.cancelAction)
                Button("连接并打开") {
                    let value=secret
                    secret=""
                    model.signIn(value)
                }.keyboardShortcut(.defaultAction).buttonStyle(PrimaryAction()).disabled(secret.isEmpty)
            }
        }.padding(25).frame(width:405)
        .onAppear { focus=true }
        .onDisappear { secret="" }
    }
}

struct Preferences: View {
    @ObservedObject var model: Workspace
    @State private var removing: Endpoint?
    var body: some View {
        VStack(alignment:.leading,spacing:20) {
            HStack {
                Text("连接设置").font(.title2.weight(.semibold))
                Spacer()
                Button("完成") { model.settings=false }.keyboardShortcut(.defaultAction)
            }
            if !model.devices.isEmpty {
                ScrollView {
                    VStack(spacing:8) {
                        ForEach(model.devices) { device in
                            HStack {
                                Image(systemName:"desktopcomputer")
                                Text(device.id).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button("移除") { removing=device }
                            }.padding(.horizontal,12).frame(height:40)
                                .background(.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:8))
                        }
                    }
                }.frame(height:min(144,CGFloat(model.devices.count)*48))
            }
            Text("首次使用").font(.headline)
            VStack(alignment:.leading,spacing:12) {
                Label("在远端 Mac 开启远程登录和屏幕共享。",systemImage:"1.circle")
                Label("在本机确认 SSH 主机指纹，配置密钥登录。",systemImage:"2.circle")
                Label("在远端安装 Paneport Host 并允许录屏，打开 Chrome 的普通窗口。",systemImage:"3.circle")
            }.fixedSize(horizontal:false,vertical:true)
            Link("查看安装指南",destination:URL(string:"https://github.com/puzige/paneport#readme")!)
            Divider()
            Text("浏览窗口会通过 SSH 读取窗口标题和预览。本机只记住地址和账户。建立屏幕共享会话时需要手动输入密码。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(26).frame(width:456)
        .alert("从本机移除这个地址？",isPresented:Binding(get:{removing != nil},set:{ if !$0 { removing=nil }}),presenting:removing) { item in
            Button("取消",role:.cancel) {}
            Button("移除",role:.destructive) { model.forget(item) }
        } message: { item in
            Text(item == model.device ? "将断开当前连接，保留远端 Chrome 窗口。" : "将从最近使用的设备中移除该地址。")
        }
    }
}
