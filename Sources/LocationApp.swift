import AppKit
import SwiftUI
import CoreLocation
import OSLog

private let logger = Logger(subsystem: "local.neutrino.iphone-location", category: "app")

struct Phone: Identifiable {
    let id: String
    let name: String
    let version: String
    let ready: Bool
    let detail: String
}

@MainActor
final class LocationModel: ObservableObject {
    @Published var phones: [Phone] = []
    @Published var selectedID = ""
    @Published var latitude = "40.690008"
    @Published var longitude = "-74.045843"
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

    var phone: Phone? { phones.first { $0.id == selectedID } }
    var canOperate: Bool { workerReady && !busy && phone?.ready == true }
    var coordinate: CLLocationCoordinate2D? {
        guard let lat = Double(latitude), let lon = Double(longitude),
              lat.isFinite, lon.isFinite, (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
    var stateTitle: String {
        if busy { return "正在与 iPhone 通信" }
        if uncertain { return "定位状态待确认" }
        if active { return "正在模拟位置" }
        if phone != nil { return "iPhone 已连接" }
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
                phones = (message["devices"] as? [[String: Any]] ?? []).compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    return Phone(id: id, name: item["name"] as? String ?? "iPhone",
                                 version: item["version"] as? String ?? "",
                                 ready: item["ready"] as? Bool ?? false,
                                 detail: item["detail"] as? String ?? "")
                }
                if selectedID.isEmpty { selectedID = phones.first?.id ?? "" }
            case "active":
                active = true; uncertain = false; error = nil
                notice = "模拟位置已应用。持续时间由你决定，随时可以手动恢复。"
            case "cleared":
                active = false; uncertain = false; error = nil
                notice = message["message"] as? String ?? "已发送恢复指令，请在手机上确认。"
            case "disconnected":
                active = false; uncertain = true
                notice = message["message"] as? String ?? "连接已断开，重新连接后可手动恢复。"
            case "connection_error":
                phones = []
                if active { active = false; uncertain = true }
                error = message["message"] as? String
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
            command["latitude"] = point.latitude
            command["longitude"] = point.longitude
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
        latitude = "40.690008"
        longitude = "-74.045843"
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
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 13) {
                Image(systemName: "location.circle.fill")
                    .font(.system(size: 42)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 4) {
                    Text("定点").font(.title.bold())
                    Text("iPhone 定位工具").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Text("USB").font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.quaternary, in: Capsule())
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("连接的设备", systemImage: "iphone").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("刷新连接").accessibilityLabel("刷新连接")
                        .disabled(model.busy)
                }
                if model.phones.count > 1 || (!model.selectedID.isEmpty && model.phone == nil && !model.phones.isEmpty) {
                    Picker("设备", selection: $model.selectedID) {
                        if !model.selectedID.isEmpty && model.phone == nil { Text("原设备已断开").tag(model.selectedID) }
                        ForEach(model.phones) { Text($0.name).tag($0.id) }
                    }.labelsHidden().disabled(model.busy || model.active)
                }
                Text(model.phone?.name ?? "尚未连接").font(.headline)
                Text(model.phone.map { "iOS \($0.version) · \($0.detail)" } ?? "用数据线连接手机，并保持解锁。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("目标坐标").font(.headline)
                    Spacer()
                    Button("填入纽约示例") { model.useExample() }
                        .buttonStyle(.link).font(.caption).disabled(model.busy)
                }
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("纬度").font(.caption).foregroundStyle(.secondary)
                        TextField("-90 … 90", text: $model.latitude).accessibilityLabel("纬度")
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        Text("经度").font(.caption).foregroundStyle(.secondary)
                        TextField("-180 … 180", text: $model.longitude).accessibilityLabel("经度")
                    }
                }.font(.system(.body, design: .monospaced)).disabled(model.busy)
                Text("使用 WGS 84 经纬度。示例位于纽约自由女神像附近。")
                    .font(.caption).foregroundStyle(.secondary)
                if model.coordinate == nil {
                    Text("纬度应在 -90 至 90，经度应在 -180 至 180。")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            HStack(spacing: 12) {
                Button { model.send("set") } label: {
                    Label(model.active ? "更新模拟位置" : "应用模拟位置", systemImage: "location.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }.buttonStyle(.borderedProminent).disabled(!model.canOperate || model.coordinate == nil)
                Button { model.send("clear") } label: {
                    Label("恢复真实定位", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }.buttonStyle(.bordered).disabled(!model.canOperate)
            }

            VStack(alignment: .leading, spacing: 9) {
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
            }.frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
            Spacer(minLength: 0)
            Divider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("手动修改 · 手动恢复").font(.caption.weight(.medium))
                    Text("拔线后状态可能变化；重连后可直接点恢复。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("日志") { model.showLog() }.buttonStyle(.link).font(.caption)
            }
        }
        .padding(28).textFieldStyle(.roundedBorder)
        .frame(minWidth: 510, idealWidth: 550, maxWidth: 700, minHeight: 580)
        .onAppear { model.startWorker() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = LocationModel()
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
        .defaultSize(width: 550, height: 620)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
