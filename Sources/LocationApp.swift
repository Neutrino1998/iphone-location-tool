import AppKit
import SwiftUI
import CoreLocation
import OSLog

// Use the property wrapper explicitly: the macOS 27 SDK also exports a State macro.
private typealias ViewState<Value> = SwiftUI.State<Value>

private let logger = Logger(subsystem: "local.neutrino.iphone-location", category: "app")

struct Phone: Identifiable {
    let id: String
    let name: String
    let version: String
    let ready: Bool
    let detail: String
}

// Restore the editable target and device choice, never a sent point or a live session.
struct TargetSettings: Codable {
    var latitude = "40.690008"
    var longitude = "-74.045843"
    var randomizeLocation = true
    var radiusText = "20"
    var selectedID: String?
}

@MainActor
final class LocationModel: ObservableObject {
    @Published var phones: [Phone] = []
    @Published private(set) var discoveryError: String?
    @Published var target = TargetSettings() {
        didSet {
            guard let targetFile else { return }
            do {
                try targetFile.save(target)
                targetError = nil
            } catch {
                logger.error("Target saving failed: \(error.localizedDescription, privacy: .public)")
                targetError = "未能保存定位设置，请检查磁盘空间和目录权限。"
            }
        }
    }
    @Published private(set) var targetError: String?
    @Published private(set) var favorites: [FavoriteCoordinate] = []
    @Published var favoritesError: String?
    @Published var mapFocusID = UUID()
    @Published var busy = false
    @Published var workerReady = false
    @Published var active = false
    @Published var uncertain = false
    @Published var notice = "连接并解锁 iPhone 后，选择地点并应用。"
    @Published var error: String?
    private var process: Process?
    private var input: FileHandle?
    private var outputPipe: Pipe?
    private var logHandle: FileHandle?
    private var buffer = Data()
    private var logURL: URL?
    private var favoritesFile: LocalFile<[FavoriteCoordinate]>?
    private var targetFile: LocalFile<TargetSettings>?

    var canSaveFavorite: Bool { favoritesFile != nil && coordinate != nil && !busy }

    var selectedID: String {
        get { target.selectedID ?? "" }
        set { target.selectedID = newValue }
    }
    var phone: Phone? { phones.first { $0.id == selectedID } }
    var canOperate: Bool { workerReady && !busy && phone?.ready == true }
    var radiusMeters: Double? {
        guard target.randomizeLocation else { return 0 }
        guard let radius = Double(target.radiusText), radius > 0, radius <= 10_000 else { return nil }
        return radius
    }
    var coordinate: CLLocationCoordinate2D? {
        guard let lat = Double(target.latitude), let lon = Double(target.longitude),
              lat.isFinite, lon.isFinite, (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
    var stateTitle: String {
        if busy { return "正在与 iPhone 通信" }
        if uncertain { return "定位状态待确认" }
        if active { return "正在模拟位置" }
        if phone != nil { return "iPhone 已连接" }
        if !phones.isEmpty { return "请选择 iPhone" }
        return "等待连接 iPhone"
    }
    var stateColor: Color { uncertain ? .orange : active ? .green : .secondary }

    func startWorker() {
        guard process == nil else { return }
        do {
            guard let configURL = Bundle.main.url(forResource: "runtime", withExtension: "json"),
                  let config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: String],
                  let python = config["python"], let root = config["project"],
                  let script = Bundle.main.url(forResource: "backend", withExtension: "py") else {
                throw NSError(domain: "LocationTool", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到运行环境，请重新运行 build.sh。"])
            }
            let state = URL(fileURLWithPath: root).appendingPathComponent(".state")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if targetFile == nil {
                do {
                    let file = LocalFile<TargetSettings>(url: state.appendingPathComponent("target.json"))
                    target = try file.load(or: target)
                    targetFile = file
                    targetError = nil
                    mapFocusID = UUID()
                } catch {
                    logger.error("Target loading failed: \(error.localizedDescription, privacy: .public)")
                    targetError = "无法读取定位设置，本次更改不会保存。请检查本地 target.json。"
                }
            }
            if favoritesFile == nil {
                do {
                    let file = LocalFile<[FavoriteCoordinate]>(url: state.appendingPathComponent("favorites.json"))
                    favorites = try file.load(or: [])
                    favoritesFile = file
                    favoritesError = nil
                } catch {
                    logger.error("Favorites loading failed: \(error.localizedDescription, privacy: .public)")
                    favoritesError = "收藏读取失败，请查看本地 favorites.json 后重新打开工具。"
                }
            }
            let url = state.appendingPathComponent("backend.log")
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let log = try FileHandle(forWritingTo: url)
            log.seekToEndOfFile()
            logURL = url
            logHandle = log
            let child = Process()
            child.executableURL = URL(fileURLWithPath: python)
            child.arguments = ["-u", script.path]
            child.currentDirectoryURL = URL(fileURLWithPath: root)
            var environment = ProcessInfo.processInfo.environment
            environment["IPHONE_LOCATION_STATE_DIR"] = state.path
            environment["PYTHONUNBUFFERED"] = "1"
            child.environment = environment
            let stdinPipe = Pipe(), stdoutPipe = Pipe()
            child.standardInput = stdinPipe
            child.standardOutput = stdoutPipe
            child.standardError = log
            input = stdinPipe.fileHandleForWriting
            outputPipe = stdoutPipe
            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                DispatchQueue.main.async { self?.consume(data) }
            }
            child.terminationHandler = { [weak self] child in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.workerReady = false
                    self.discoveryError = nil
                    self.busy = false
                    self.process = nil
                    self.outputPipe?.fileHandleForReading.readabilityHandler = nil
                    self.input = nil
                    if self.active { self.uncertain = true; self.active = false }
                    if child.terminationStatus != 0 {
                        self.error = "连接程序已停止。可点击刷新重新启动，连接手机后手动恢复。"
                    }
                }
            }
            try child.run()
            process = child
        } catch {
            logger.error("Worker launch failed: \(error.localizedDescription, privacy: .public)")
            self.error = "无法启动连接程序：\(error.localizedDescription)"
            busy = false
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: 0..<end)
            buffer.removeSubrange(0...end)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let event = message["event"] as? String else { continue }
            switch event {
            case "ready": workerReady = true
            case "devices":
                discoveryError = nil
                phones = (message["devices"] as? [[String: Any]] ?? []).compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    return Phone(id: id, name: item["name"] as? String ?? "iPhone",
                                 version: item["version"] as? String ?? "",
                                 ready: item["ready"] as? Bool ?? false,
                                 detail: item["detail"] as? String ?? "")
                }
                if selectedID.isEmpty, phones.count == 1 { selectedID = phones[0].id }
            case "active":
                active = true; uncertain = false; error = nil
                notice = "模拟位置已应用。"
                if let lat = message["latitude"] as? Double, let lon = message["longitude"] as? Double {
                    notice = String(format: "已发送坐标  %.7f, %.7f", lat, lon)
                    if let offset = message["offset_m"] as? Double, offset > 0 {
                        notice += String(format: "\n本次随机偏移 %.2f 米", offset)
                    }
                }
            case "cleared":
                active = false; uncertain = false; error = nil
                notice = message["message"] as? String ?? "已发送恢复指令，请在手机上确认。"
            case "disconnected":
                active = false; uncertain = true
                notice = message["message"] as? String ?? "连接已断开，重新连接后可手动恢复。"
            case "connection_error":
                phones = []
                if active {
                    active = false; uncertain = true
                    notice = "连接曾中断，请在手机上确认定位，必要时手动恢复。"
                }
                discoveryError = message["message"] as? String
            case "error":
                error = message["message"] as? String ?? "操作失败，请重试。"
                if message["action"] as? String == "set" || message["action"] as? String == "clear" {
                    uncertain = true; active = false
                }
            case "done": busy = false
            default: break
            }
        }
    }

    func send(_ action: String) {
        guard !busy, workerReady else { return }
        var command: [String: Any] = ["action": action, "device_id": selectedID]
        if action == "set" {
            guard let point = coordinate else { error = "请输入有效的经纬度。"; return }
            guard let radiusMeters else { error = "请输入有效的随机偏移半径。"; return }
            command["latitude"] = point.latitude
            command["longitude"] = point.longitude
            command["radius_m"] = radiusMeters
        }
        do {
            var data = try JSONSerialization.data(withJSONObject: command)
            data.append(10)
            try input?.write(contentsOf: data)
            busy = true; error = nil
        } catch {
            logger.error("Command write failed: \(error.localizedDescription, privacy: .public)")
            self.error = "操作未能发送：\(error.localizedDescription)"
        }
    }

    func refresh() {
        if process == nil { buffer.removeAll(); startWorker() }
        else { send("refresh") }
    }

    func useExample() {
        choose(CLLocationCoordinate2D(latitude: 40.690008, longitude: -74.045843), focus: true)
    }

    func choose(_ point: CLLocationCoordinate2D, focus: Bool) {
        var updated = target
        updated.latitude = String(format: "%.6f", point.latitude)
        updated.longitude = String(format: "%.6f", point.longitude)
        target = updated
        if focus { mapFocusID = UUID() }
    }

    func selectFavorite(_ favorite: FavoriteCoordinate) {
        choose(CLLocationCoordinate2D(latitude: favorite.latitude, longitude: favorite.longitude), focus: true)
    }

    func saveFavorite(_ draft: FavoriteDraft, name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        var updated = favorites
        let favorite = FavoriteCoordinate(id: draft.favoriteID ?? UUID(), name: name,
                                          latitude: draft.latitude, longitude: draft.longitude)
        if let index = updated.firstIndex(where: { $0.id == favorite.id }) { updated[index] = favorite }
        else { updated.append(favorite) }
        return persistFavorites(updated)
    }

    func deleteFavorite(_ favorite: FavoriteCoordinate) {
        _ = persistFavorites(favorites.filter { $0.id != favorite.id })
    }

    private func persistFavorites(_ updated: [FavoriteCoordinate]) -> Bool {
        guard let favoritesFile else { return false }
        do {
            try favoritesFile.save(updated)
            favorites = updated
            favoritesError = nil
            return true
        } catch {
            logger.error("Favorites saving failed: \(error.localizedDescription, privacy: .public)")
            favoritesError = "收藏保存失败，请检查磁盘空间和目录权限。"
            return false
        }
    }

    func showLog() { if let logURL { NSWorkspace.shared.open(logURL) } }

    func shutdown() {
        // Quit never pretends to restore. Its confirmation explains that behavior.
        if let data = "{\"action\":\"quit\"}\n".data(using: .utf8) { try? input?.write(contentsOf: data) }
        try? input?.close()
    }
}

struct ContentView: View {
    @ObservedObject var model: LocationModel
    @ViewState private var favoriteEditor: FavoriteDraft?
    @ViewState private var favoriteToDelete: FavoriteCoordinate?
    @ViewState private var mapError: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        header
                        deviceCard
                        targetEditor
                        favoritesSection
                    }.padding(22)
                }
                Divider()
                VStack(alignment: .leading, spacing: 16) {
                    actions
                    status
                    HStack {
                        Text("手动修改 · 手动恢复").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Button("日志") { model.showLog() }.buttonStyle(.link).font(.caption2)
                    }
                }.padding(22)
            }
            .frame(width: 360)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("选点地图").font(.headline)
                        Text(model.target.randomizeLocation ? "标记是圆心，每次应用时在圆内随机选一个点。" : "点击地图选择目标，应用后才会修改手机定位。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.mapFocusID = UUID() } label: {
                        Label("回到目标点", systemImage: "scope")
                    }.disabled(model.coordinate == nil)
                }.padding(18)
                Divider()
                TargetMap(coordinate: model.coordinate, radiusMeters: model.radiusMeters ?? 0, focusID: model.mapFocusID,
                          onPick: { model.choose($0, focus: false) },
                          onFailure: { if mapError != $0 { mapError = $0 } })
                    .allowsHitTesting(!model.busy)
                    .overlay(alignment: .top) {
                        if let mapError {
                            Label(mapError, systemImage: "wifi.exclamationmark")
                                .font(.caption).padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                                .padding(14)
                        }
                    }
            }
            .frame(minWidth: 500, maxWidth: .infinity)
        }
        .textFieldStyle(.roundedBorder)
        .frame(minWidth: 900, minHeight: 720)
        .onAppear { model.startWorker() }
        .sheet(item: $favoriteEditor) { draft in
            FavoriteEditor(draft: draft, error: model.favoritesError,
                           onSave: { model.saveFavorite(draft, name: $0) })
        }
        .alert("删除收藏", isPresented: Binding(get: { favoriteToDelete != nil },
                                              set: { if !$0 { favoriteToDelete = nil } }),
               presenting: favoriteToDelete) { favorite in
            Button("删除", role: .destructive) { model.deleteFavorite(favorite) }
            Button("取消", role: .cancel) {}
        } message: { favorite in
            Text("删除“\(favorite.name)”？当前填入的坐标不会改变。")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSImage(contentsOf: Bundle.main.url(forResource: "AppIcon", withExtension: "png")!)!)
                .resizable().frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text("定点").font(.title2.bold())
                Text("iPhone 定位工具").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("USB").font(.caption2.weight(.semibold))
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(.quaternary, in: Capsule())
        }
    }

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("连接的设备", systemImage: "iphone").font(.subheadline.weight(.semibold))
                Spacer()
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("刷新连接").accessibilityLabel("刷新连接")
                    .disabled(model.busy)
            }
            if !model.phones.isEmpty && (model.phones.count > 1 || model.phone == nil) {
                Picker("设备", selection: $model.selectedID) {
                    if model.phone == nil {
                        Text(model.selectedID.isEmpty ? "请选择设备" : "原设备已断开").tag(model.selectedID)
                    }
                    ForEach(model.phones) { Text($0.name).tag($0.id) }
                }.labelsHidden().disabled(model.busy || model.active)
            }
            Text(model.phone?.name ?? "尚未连接").font(.headline)
            if let error = model.discoveryError {
                Text(error).font(.caption).foregroundStyle(.orange)
            } else {
                Text(model.phone.map { "iOS \($0.version) · \($0.detail)" } ?? "用数据线连接手机，并保持解锁。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var targetEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("目标坐标").font(.headline)
                Spacer()
                Button("纽约示例") { model.useExample() }
                    .buttonStyle(.link).font(.caption).disabled(model.busy)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("纬度").font(.caption).foregroundStyle(.secondary)
                TextField("-90 … 90", text: $model.target.latitude).accessibilityLabel("纬度")
                Text("经度").font(.caption).foregroundStyle(.secondary).padding(.top, 3)
                TextField("-180 … 180", text: $model.target.longitude).accessibilityLabel("经度")
            }.font(.system(.body, design: .monospaced)).disabled(model.busy)
            HStack {
                Text("WGS 84 经纬度").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button {
                    if let point = model.coordinate {
                        favoriteEditor = FavoriteDraft(favoriteID: nil, name: "", latitude: point.latitude, longitude: point.longitude)
                    }
                } label: {
                    Label("收藏当前坐标", systemImage: "star")
                }.buttonStyle(.borderless).font(.caption).disabled(!model.canSaveFavorite)
            }
            if model.coordinate == nil {
                Text("纬度应在 -90 至 90，经度应在 -180 至 180。")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Toggle("随机偏移", isOn: $model.target.randomizeLocation)
                    .onChange(of: model.target.randomizeLocation) {
                        if model.target.randomizeLocation { model.mapFocusID = UUID() }
                    }
                Spacer()
                HStack(spacing: 6) {
                    Text("半径")
                    TextField("20", text: $model.target.radiusText)
                        .frame(width: 74).multilineTextAlignment(.trailing)
                        .accessibilityLabel("随机偏移半径（米）")
                    Text("米")
                }.disabled(!model.target.randomizeLocation)
            }.disabled(model.busy)
            if model.radiusMeters == nil {
                Text("半径需大于 0 米且不超过 10000 米。")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let error = model.targetError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("收藏坐标").font(.headline)
                Spacer()
                Text("\(model.favorites.count)").font(.caption).foregroundStyle(.secondary)
            }
            if model.favorites.isEmpty {
                Text("把常用地点收藏起来，下次点击即可选用。")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
            }
            ForEach(model.favorites) { favorite in
                HStack(spacing: 8) {
                    Button { model.selectFavorite(favorite) } label: {
                        HStack(spacing: 9) {
                            Image(systemName: "star.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(favorite.name).font(.callout.weight(.medium)).lineLimit(1)
                                Text(String(format: "%.6f, %.6f", favorite.latitude, favorite.longitude))
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(model.busy)
                    Menu {
                        Button("重命名…") {
                            favoriteEditor = FavoriteDraft(favoriteID: favorite.id, name: favorite.name,
                                                           latitude: favorite.latitude, longitude: favorite.longitude)
                        }
                        Button("删除收藏…", role: .destructive) { favoriteToDelete = favorite }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("管理收藏：" + favorite.name)
                }.padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
            }
            if let error = model.favoritesError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 9) {
            Button { model.send("set") } label: {
                Label(model.active ? "更新模拟位置" : "应用模拟位置", systemImage: "location.fill")
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
            }.buttonStyle(.borderedProminent).disabled(!model.canOperate || model.coordinate == nil || model.radiusMeters == nil)
            Button { model.send("clear") } label: {
                Label("恢复真实定位", systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
            }.buttonStyle(.bordered).disabled(!model.canOperate)
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if model.busy { ProgressView().controlSize(.mini) }
                else { Circle().fill(model.stateColor).frame(width: 8, height: 8) }
                Text(model.stateTitle).font(.subheadline.weight(.semibold))
            }
            Text(model.notice).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FavoriteEditor: View {
    let draft: FavoriteDraft
    let error: String?
    let onSave: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name: String
    @FocusState private var nameFocused: Bool

    init(draft: FavoriteDraft, error: String?, onSave: @escaping (String) -> Bool) {
        self.draft = draft
        self.error = error
        self.onSave = onSave
        _name = ViewState(initialValue: draft.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.favoriteID == nil ? "收藏当前坐标" : "重命名收藏").font(.title3.bold())
            TextField("给这个地点起个名字", text: $name).textFieldStyle(.roundedBorder)
                .focused($nameFocused).accessibilityLabel("收藏名称")
            Text(String(format: "%.6f, %.6f", draft.latitude, draft.longitude))
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { if onSave(name) { dismiss() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 350)
            .onAppear { nameFocused = true }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = LocationModel()
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            NSApp.applicationIconImage = NSImage(contentsOf: url)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.busy {
            let alert = NSAlert()
            alert.messageText = "请等待当前操作结束"
            alert.informativeText = "操作完成后可以手动恢复定位，再退出工具。"
            alert.addButton(withTitle: "返回")
            alert.runModal()
            return .terminateCancel
        }
        if model.active || model.uncertain {
            let alert = NSAlert()
            alert.messageText = "退出前需要恢复定位吗？"
            alert.informativeText = "退出会关闭连接，但不发送恢复指令，也不能保证保留模拟位置。需要恢复时，请返回点击“恢复真实定位”。"
            alert.addButton(withTitle: "返回工具")
            alert.addButton(withTitle: "直接退出")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        model.shutdown()
        return .terminateNow
    }
}

@main
struct LocationApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("定点", id: "main") {
            ContentView(model: delegate.model)
        }
        .defaultSize(width: 1080, height: 780)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
