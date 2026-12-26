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
                catalog
                Divider()
                footer
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .frame(minWidth:690,minHeight:470)
        .tint(accent)
        .sheet(isPresented:Binding(get:{ model.stage == .authenticating },set:{ _ in })) {
            SignIn(model:model)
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
                .buttonStyle(IconAction()).keyboardShortcut("r").help("刷新窗口 ⌘R").accessibilityLabel("刷新窗口")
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
                ChromeBadge(image:model.chromeIcon,size:58)
                Text("没有可打开的 Chrome 窗口").font(.headline)
                Text("请在远端打开普通窗口，取消最小化后刷新。").foregroundStyle(.secondary)
                Button("刷新") { model.refresh() }.padding(.top,6)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            ScrollView {
                if model.mode == .windows {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:290,maximum:420), spacing:20)],spacing:22) {
                        ForEach(model.items) { item in
                            WindowCard(item:item, model:model)
                        }
                    }.padding(.horizontal,26).padding(.vertical,24)
                } else {
                    HStack(alignment:.top) {
                        Button { model.toggleAll() } label: {
                            VStack(spacing:9) {
                                ChromeBadge(image:model.chromeIcon,size:76)
                                Text("Google Chrome").fontWeight(.medium)
                                Text(model.canSelectAll ? "\(model.items.count) 个窗口" : "从 \(model.items.count) 个窗口中选择")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(width:170,height:160)
                            .background(model.allSelected ? accent.opacity(0.08) : Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:15))
                            .overlay { CardBorder(selected:model.allSelected) }
                            .overlay(alignment:.topTrailing) {
                                if model.canSelectAll { SelectionMark(selected:model.allSelected).padding(12) }
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(model.allSelected ? .isSelected : [])
                        Spacer()
                    }.padding(26)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private var footer: some View {
        HStack(spacing:14) {
            if model.mode == .application {
                Text(model.canSelectAll ? "一次打开当前所有普通窗口" : "最多同时打开两个窗口，请选择具体窗口。")
                    .foregroundStyle(.secondary)
            } else if !model.items.isEmpty {
                if model.canSelectAll {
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
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:16, weight:.medium))
            .frame(width:30,height:30).contentShape(Rectangle())
            .background(.primary.opacity(configuration.isPressed ? 0.13 : hovered ? 0.07 : 0),in:RoundedRectangle(cornerRadius:7))
            .onHover { hovered = $0 }
    }
}

struct ChromeBadge: View {
    let image: NSImage?
    let size: CGFloat
    var body: some View {
        Group {
            if let image { Image(nsImage:image).resizable().interpolation(.high) }
            else { Image(systemName:"globe").resizable().foregroundStyle(.blue) }
        }.scaledToFit().frame(width:size,height:size)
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
    @State private var hover = false
    private var selected: Bool { model.chosen.contains(item.id) }
    private var atLimit: Bool { !selected && model.chosen.count >= Selection.limit }
    private var title: String { item.title.isEmpty ? "Google Chrome" : item.title }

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
                    ChromeBadge(image:model.chromeIcon,size:31)
                    VStack(alignment:.leading,spacing:3) {
                        Text(title).font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.middle)
                        Text("Chrome   ·   \(String(item.width)) × \(String(item.height)) pt").font(.system(size:11)).foregroundStyle(.secondary)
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
        .accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
        .help(atLimit ? "请先取消选择一个窗口" : title)
    }
}
