import AppKit
import CoreLocation
import OSLog
import SwiftUI
import WebKit

private let mapLogger = Logger(subsystem: "local.neutrino.iphone-location", category: "map")

/// An independent target picker; this view has no access to the device worker.
struct TargetMap: NSViewRepresentable {
    var coordinate: CLLocationCoordinate2D?
    var radiusMeters: Double
    var focusID: UUID
    var onPick: (CLLocationCoordinate2D) -> Void
    var onFailure: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(context.coordinator, name: "mapEvents")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.customUserAgent = "DingDian/0.2 (+https://github.com/Neutrino1998/iphone-location-tool)"
        web.navigationDelegate = context.coordinator
        context.coordinator.webView = web
        if let folder = Bundle.main.resourceURL?.appendingPathComponent("Map", isDirectory: true) {
            web.loadFileURL(folder.appendingPathComponent("index.html"), allowingReadAccessTo: folder)
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.updateTarget()
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "mapEvents")
        web.navigationDelegate = nil
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var parent: TargetMap
        weak var webView: WKWebView?
        private var ready = false
        private var sentFocusID: UUID?
        private var sentLatitude: Double?
        private var sentLongitude: Double?
        private var sentRadius = 0.0
        private var lastFailure: String?

        init(_ parent: TargetMap) { self.parent = parent }

        func updateTarget() {
            guard ready, let webView else { return }
            let latitude = parent.coordinate?.latitude
            let longitude = parent.coordinate?.longitude
            let radius = parent.radiusMeters
            let focus = sentFocusID != parent.focusID
            guard focus || latitude != sentLatitude || longitude != sentLongitude || radius != sentRadius else { return }
            let script: String
            if let latitude, let longitude {
                script = "window.setTarget(\(latitude), \(longitude), \(radius), \(focus));"
            } else { script = "window.setTarget(null, null, 0, false);" }
            sentFocusID = parent.focusID
            sentLatitude = latitude
            sentLongitude = longitude
            sentRadius = radius
            webView.evaluateJavaScript(script) { [weak self] _, error in
                if let error {
                    mapLogger.error("Map target update failed: \(error.localizedDescription, privacy: .public)")
                    self?.failure("地图更新失败，请重新打开工具。")
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "ready": ready = true; updateTarget()
            case "pick":
                guard let lat = body["latitude"] as? Double, let lon = body["longitude"] as? Double,
                      lat.isFinite, lon.isFinite else { return }
                let point = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                if CLLocationCoordinate2DIsValid(point) { parent.onPick(point) }
            case "status": failure(body["error"] as? String)
            default: break
            }
        }

        private func failure(_ message: String?) {
            guard lastFailure != message else { return }
            lastFailure = message
            if let message { mapLogger.warning("\(message, privacy: .public)") }
            DispatchQueue.main.async { [weak self] in self?.parent.onFailure(message) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            mapLogger.error("Map page loading failed: \(error.localizedDescription, privacy: .public)")
            failure("地图页面加载失败，请重新打开工具。")
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // External attribution links open in a browser, never in the native bridge's page.
            if action.request.url?.isFileURL == true { decisionHandler(.allow); return }
            if action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "https" {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
}
