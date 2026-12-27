import SwiftUI
import AppKit

private let accent = Color(red: 0.19, green: 0.36, blue: 0.95)

struct PrimaryAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:13,weight:.semibold))
            .padding(.horizontal,19).frame(height:34)
            .foregroundStyle(.white)
            .background(RoundedRectangle(cornerRadius:9).fill(accent.gradient))
            .opacity(enabled ? (configuration.isPressed ? 0.74 : 1) : 0.45)
    }
}

struct PickerPanel: View {
    @ObservedObject var model: Workspace
    var body: some View {
        VStack(spacing:0) {
            if model.stage == .desktop, let view = model.desktop {
                DesktopPanel(model: model, view: view)
            } else if model.stage == .setup || (model.stage == .authenticating && model.desktopLogin && model.items.isEmpty) {
                DevicesView(model:model)
            } else if model.stage == .browsing || model.stage == .connecting {
                Spacer()
                ProgressView().controlSize(.regular)
                Text(model.status).foregroundStyle(.secondary).padding(.top,12)
                Button("取消") { model.disconnect() }.padding(.top,8).keyboardShortcut(.cancelAction)
                Spacer()
            } else {
                toolbar
                Divider()
                if !model.notice.isEmpty {
                    HStack {
                        Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(model.notice).fixedSize(horizontal:false,vertical:true)
                        Spacer()
                        Button { model.notice = "" } label: { Image(systemName:"xmark") }
                            .buttonStyle(.plain).accessibilityLabel("关闭提示")
                    }.padding(12).background(.orange.opacity(0.09))
                }
                if let name = model.filteredAppName {
                    HStack {
                        Button { model.filteredAppID = nil } label: { Label("全部窗口", systemImage:"chevron.left") }
                            .buttonStyle(.link)
                        Text(name).font(.headline)
                        Spacer()
                    }.padding(.horizontal,26).padding(.top,14)
                }
                catalog
                Divider()
                footer
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .frame(minWidth:690,minHeight:470)
        .tint(accent)
        .alert("屏幕共享密码", isPresented: Binding(
            get: { !model.loginStorageIssue.isEmpty },
            set: { if !$0 { model.loginStorageIssue = "" } }
        )) { Button("知道了") { model.loginStorageIssue = "" } }
          message: { Text(model.loginStorageIssue) }
        .sheet(isPresented:Binding(get:{ model.stage == .authenticating },set:{ _ in })) {
            SignIn(model:model)
        }
        .sheet(item:$model.inspecting) { item in
            OriginalFrame(model:model, item:item)
        }
        .sheet(isPresented:$model.editing) {
            Setup(model:model, editing:true).frame(width:520,height:425)
        }
        .sheet(isPresented:$model.settings, onDismiss: {
            if let view = model.desktop { view.window?.makeFirstResponder(view) }
        }) { Preferences(model:model) }
    }

    private var toolbar: some View {
        HStack {
            Menu {
                ForEach(DeviceCenter.shared.devices.filter(\.canBrowse)) { mac in
                    Button {
                        if mac.id != model.device?.peerID { model.browsePaired(mac) }
                    } label: {
                        if mac.id == model.device?.peerID { Label(mac.name,systemImage:"checkmark") }
                        else { Text(mac.name) }
                    }
                }
                if !model.devices.isEmpty { Divider() }
                ForEach(model.devices) { d in
                    Button { if d != model.device { model.browse(d) } } label: {
                        if d == model.device { Label(d.id,systemImage:"checkmark") }
                        else { Text(d.id) }
                    }
                }
                Divider()
                Button(model.connected ? "断开并返回设备管理…" : "设备管理…") { model.disconnect() }
            } label: {
                HStack(spacing:7) {
                    Image(systemName:"desktopcomputer").font(.system(size:15,weight:.medium))
                    Text(model.device?.displayName ?? "Mac").fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Image(systemName:"chevron.down").font(.system(size:10,weight:.semibold)).foregroundStyle(.secondary)
                }.padding(.horizontal,4).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).frame(maxWidth:174,alignment:.leading)
                .fixedSize(horizontal:true,vertical:false).help(model.device?.id ?? "选择 Mac")
            Spacer()
            Button { model.refresh() } label: { Image(systemName:"arrow.clockwise") }
                .buttonStyle(IconAction()).keyboardShortcut("r").help("刷新窗口列表和预览 ⌘R。新窗口不会自动加入当前选择。").accessibilityLabel("刷新窗口")
            Button { model.settings = true } label: { Image(systemName:"gearshape") }
                .buttonStyle(IconAction()).keyboardShortcut(",").help("设置 ⌘,").accessibilityLabel("设置")
        }
        .overlay {
            HStack(spacing:4) {
                ForEach(PickMode.allCases,id:\.self) { value in
                    let selected = model.mode == value
                    Button { model.pickMode(value) } label: {
                        Label(value == .windows ? "窗口" : "应用程序",
                              systemImage:value == .windows ? "macwindow" : "square.grid.2x2")
                        .font(.system(size:13,weight:selected ? .semibold : .regular))
                        .frame(width:106,height:30)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius:7).fill(Color(nsColor:.controlBackgroundColor))
                                    .shadow(color:.black.opacity(0.11),radius:1.5,y:1)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(3).background(.primary.opacity(0.07),in:RoundedRectangle(cornerRadius:10))
        }.padding(.horizontal,24).padding(.top,10).padding(.bottom,18)
    }

    @ViewBuilder private var catalog: some View {
        if model.items.isEmpty {
            VStack(spacing:10) {
                Image(systemName:"macwindow.on.rectangle").font(.system(size:44)).foregroundStyle(.secondary)
                Text("没有可打开的窗口").font(.headline)
                Text("请在共享端打开普通窗口并取消最小化，检查录屏和辅助功能权限后刷新。").foregroundStyle(.secondary)
                Button("刷新") { model.refresh() }.padding(.top,6)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            ScrollView {
                if model.mode == .windows {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:290,maximum:420), spacing:20)],spacing:22) {
                        ForEach(model.visibleItems) { item in
                            WindowCard(item:item, model:model)
                        }
                    }.padding(.horizontal,26).padding(.vertical,24)
                } else {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:176,maximum:255),spacing:18)],spacing:18) {
                        ForEach(model.applications) { app in
                            ApplicationCard(app: app, model: model)
                        }
                    }.padding(26)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private var footer: some View {
        HStack(spacing:14) {
            if model.mode == .application {
                Text("按应用打开列表中的窗口，最多 \(Selection.limit) 个")
                    .foregroundStyle(.secondary)
            } else if !model.items.isEmpty {
                if model.canSelectAll && model.filteredAppID == nil {
                    Button(model.allSelected ? "取消全选" : "全选") { model.toggleAll() }
                        .buttonStyle(.link)
                }
                Text(model.items.count > Selection.limit
                     ? "已选 \(model.chosen.count) 个，最多 2 个"
                     : (model.chosen.isEmpty ? "共 \(model.items.count) 个窗口" : "已选 \(model.chosen.count) 个窗口"))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.connected || model.screenClient == .embedded {
                Button("内嵌桌面") { model.showDesktop() }
                    .help(model.connected ? "在本次连接中显示整个桌面" : "登录后在 Paneport 中显示整个桌面")
            }
            if model.connected { Button("断开连接") { model.disconnect() }.buttonStyle(.plain) }
            Button { model.requestOpen() } label: {
                Text(model.chosen.count > 1 ? "打开 \(model.chosen.count) 个窗口" : "打开窗口")
            }.keyboardShortcut(.defaultAction).buttonStyle(PrimaryAction()).disabled(!model.canOpen)
        }.padding(.horizontal,26).frame(height:68).background(.background.opacity(0.45))
    }
}

/// AppKit owns the decoder layer and the first responder. The hosting
/// window stays the same when the user switches between desktop and picker.
private struct DesktopSurface: NSViewRepresentable {
    let view: DesktopView

    func makeNSView(context: Context) -> DesktopView {
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ nsView: DesktopView, context: Context) {}
    static func dismantleNSView(_ nsView: DesktopView, coordinator: ()) { nsView.releaseInput() }
}

private struct DesktopPanel: View {
    @ObservedObject var model: Workspace
    let view: DesktopView

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label(model.device?.displayName ?? "远端桌面", systemImage: "display")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let ms = model.firstFrameMS {
                    Text("高性能 · 3840 × 2160").font(.caption).foregroundStyle(.secondary)
                        .help("首帧 \(ms) 毫秒 · 1920 × 1080 点 · 2×")
                }
                if model.canSwitchToWindows {
                    Button("应用与窗口") { model.showWindows() }
                }
                Button("断开连接") { model.disconnect() }
                Button { view.releaseInput(); model.settings = true } label: { Image(systemName: "gearshape") }
                    .buttonStyle(IconAction()).accessibilityLabel("设置").help("设置")
            }.padding(.horizontal, 16).frame(height: 44)
            if !model.notice.isEmpty {
                HStack {
                    Text(model.notice).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { model.notice = "" } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("关闭提示")
                }.padding(10).background(.orange.opacity(0.1))
            }
            DesktopSurface(view: view).id(ObjectIdentifier(view))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        }
    }
}

struct IconAction: ButtonStyle {
    @PaneportViewState private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:16, weight:.medium))
            .frame(width:30,height:30).contentShape(Rectangle())
            .background(.primary.opacity(configuration.isPressed ? 0.13 : hovered ? 0.07 : 0),in:RoundedRectangle(cornerRadius:7))
            .onHover { hovered = $0 }
    }
}

struct ApplicationBadge: View {
    let bundleID: String
    private var image: NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
    let size: CGFloat
    var body: some View {
        Group {
            if let image { Image(nsImage:image).resizable().interpolation(.high) }
            else { Image(systemName:"macwindow").resizable().foregroundStyle(.blue) }
        }.scaledToFit().frame(width:size,height:size)
    }
}

private struct ApplicationCard: View {
    let app: ApplicationGroup
    @ObservedObject var model: Workspace
    @PaneportViewState private var hovered = false

    var body: some View {
        let selected = Set(model.chosen) == Set(app.ids)
        let overflow = app.windows.count > Selection.limit
        let readOnly = app.windows.filter { $0.viewOnly == true }.count
        Button { model.chooseApplication(app) } label: {
            VStack(spacing: 7) {
                ApplicationBadge(bundleID: app.id, size: 64)
                Text(app.name).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    Text("\(app.windows.count) 个窗口")
                    if readOnly == app.windows.count { Text("· 只读") }
                    else if readOnly > 0 { Text("· \(readOnly) 个只读") }
                    if overflow { Image(systemName:"chevron.right") }
                }.font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).frame(maxWidth: .infinity).frame(height: 162)
            .background(selected ? accent.opacity(0.09) : Color(nsColor:.controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius:15))
            .overlay { CardBorder(selected:selected) }
            .overlay(alignment:.topTrailing) {
                if !overflow { SelectionMark(selected:selected).padding(12) }
            }
            .shadow(color:.black.opacity(hovered ? 0.10 : 0.035), radius:hovered ? 7 : 3, y:2)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(overflow ? "展开并选择窗口" : "打开当前窗口，不自动加入新窗口")
    }
}

private struct CardBorder: View {
    let selected: Bool
    var body: some View {
        RoundedRectangle(cornerRadius:15).strokeBorder(selected ? accent : Color.primary.opacity(0.12),lineWidth:selected ? 2.5 : 1)
    }
}

private struct SelectionMark: View {
    let selected: Bool
    var body: some View {
        ZStack {
            Circle().fill(selected ? accent : Color(nsColor:.controlBackgroundColor))
            Circle().strokeBorder(selected ? .white.opacity(0.9) : .secondary.opacity(0.4),lineWidth:1.5)
            if selected {
                Image(systemName:"checkmark").font(.system(size:11,weight:.bold)).foregroundStyle(.white)
            }
        }.frame(width:21,height:21).shadow(color:.black.opacity(0.09),radius:2,y:1)
    }
}

private struct WindowCard: View {
    let item: Item
    @ObservedObject var model: Workspace
    @PaneportViewState private var hover = false
    private var selected: Bool { model.chosen.contains(item.id) }
    private var atLimit: Bool { !selected && model.chosen.count >= Selection.limit }
    private var title: String { item.title.isEmpty ? item.applicationName : item.title }

    var body: some View {
        Button { model.toggle(item) } label: {
            VStack(spacing:0) {
                ZStack {
                    Rectangle().fill(LinearGradient(colors:[accent.opacity(0.11),.cyan.opacity(0.07)],startPoint:.topLeading,endPoint:.bottomTrailing))
                        .aspectRatio(1.84,contentMode:.fit)
                        .overlay {
                            if let picture = model.previews[item.id] {
                                Image(decorative:picture,scale:2).resizable().interpolation(.high)
                                    .scaledToFit().clipShape(RoundedRectangle(cornerRadius:5))
                                    .shadow(color:.black.opacity(0.20),radius:6,y:3).padding(13)
                            } else if model.waiting.contains(item.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                VStack(spacing:8) {
                                    Image(systemName:"macwindow").font(.system(size:36,weight:.light))
                                    Text("暂无预览").font(.caption)
                                }.foregroundStyle(.secondary)
                            }
                        }
                }
                HStack(spacing:10) {
                    ApplicationBadge(bundleID:item.applicationID,size:31)
                    VStack(alignment:.leading,spacing:3) {
                        HStack(spacing:6) {
                            Text(title).font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.middle)
                            if item.viewOnly == true {
                                Text("只读").font(.caption).fixedSize().padding(.horizontal,5).padding(.vertical,1)
                                    .background(.quaternary,in:RoundedRectangle(cornerRadius:4))
                            }
                        }
                        Text("\(item.applicationName)   ·   \(String(item.width)) × \(String(item.height)) pt").font(.system(size:11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:4)
                    SelectionMark(selected:selected)
                }.padding(.horizontal,14).frame(height:59).background(selected ? accent.opacity(0.07) : .clear)
            }
            .background(Color(nsColor:.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius:15))
            .overlay { CardBorder(selected:selected) }
            .shadow(color:.black.opacity(hover ? 0.11 : 0.035),radius:hover ? 7 : 3,y:hover ? 4 : 1)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
        .disabled(atLimit).opacity(atLimit ? 0.62 : 1)
        .accessibilityLabel(item.viewOnly == true ? "只读，" + title : title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(atLimit ? "请先取消选择一个窗口" : item.viewOnly == true
              ? "只能查看。若需操作，请检查共享端的辅助功能权限后刷新。" : title)
        .overlay(alignment:.topTrailing) {
            if model.device?.peerID != nil, item.number != nil, item.pid != nil {
                Button { model.inspecting = item } label: {
                    Image(systemName:"plus.magnifyingglass")
                        .frame(width:30,height:30).background(.regularMaterial, in:Circle())
                }.buttonStyle(.plain).padding(9)
                    .help("查看原始像素，不登录远端桌面").accessibilityLabel("查看原图")
                    .disabled(model.waiting.contains(item.id))
            }
        }
    }
}

// Select the property wrapper even on CLT installations lacking SwiftUIMacros.
typealias PaneportViewState<T> = SwiftUI.State<T>

private struct OriginalFrame: View {
    @ObservedObject var model: Workspace
    let item: Item
    @Environment(\.displayScale) private var scale
    @PaneportViewState private var image: CGImage?
    @PaneportViewState private var loading = true
    @PaneportViewState private var fit = true
    @PaneportViewState private var refresh = 0

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                ApplicationBadge(bundleID:item.applicationID, size:28)
                VStack(alignment:.leading,spacing:2) {
                    Text(item.applicationName).font(.headline)
                    Text("静态预览 · 不发送输入").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let image {
                    Text("\(String(image.width)) × \(String(image.height)) px").font(.caption.monospacedDigit())
                    Picker("缩放", selection:$fit) {
                        Text("适应").tag(true)
                        Text("1:1").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().frame(width:108)
                }
                Button { refresh += 1 } label: { Image(systemName:"arrow.clockwise") }
                    .disabled(loading).help("重新获取这一帧")
                Button("完成") { model.inspecting = nil }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            Group {
                if loading { ProgressView() }
                else if let image {
                    if fit {
                        Image(decorative:image,scale:scale).resizable().scaledToFit().padding(12)
                    } else {
                        ScrollView([.horizontal,.vertical]) {
                            Image(decorative:image,scale:scale).interpolation(.none)
                                .frame(width:CGFloat(image.width)/scale,height:CGFloat(image.height)/scale)
                        }
                    }
                } else {
                    ContentUnavailableView("原图不可用",systemImage:"photo",
                        description:Text("请关闭预览并刷新窗口列表，确认共享仍然有效。"))
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity).background(.quaternary.opacity(0.35))
        }.frame(width:660,height:430)
        .task(id: refresh) {
            loading = true
            image = nil
            let frame = await model.originalFrame(item)
            guard !Task.isCancelled else { return }
            image = frame
            loading = false
        }
    }
}
