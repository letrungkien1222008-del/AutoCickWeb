import SwiftUI
import WebKit
import Combine

// MARK: - Models

enum StopMode: String, Codable, CaseIterable, Identifiable {
    case infinite = "infinite"
    case clickCount = "clickCount"
    case timer = "timer"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .infinite: return "Vô hạn"
        case .clickCount: return "Số lần"
        case .timer: return "Hẹn giờ"
        }
    }
}

enum TapEngineMode: String, Codable, CaseIterable, Identifiable {
    case ultraLight = "ultraLight"
    case compatible = "compatible"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ultraLight: return "Siêu nhẹ"
        case .compatible: return "Tương thích"
        }
    }
}

struct ClickPoint: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var x: Double
    var y: Double
    var delayMs: Double = 300
}

struct SavedPreset: Codable, Equatable {
    var name: String
    var urlString: String
    var points: [ClickPoint]
    var stopMode: StopMode
    var maxClicks: Int
    var timerMinutes: Int
    var timerSeconds: Int
    var offsetX: Double
    var offsetY: Double
}

struct CurrentStatePayload: Codable {
    var urlString: String
    var points: [ClickPoint]
    var stopMode: StopMode
    var maxClicks: Int
    var timerMinutes: Int
    var timerSeconds: Int
    var offsetX: Double
    var offsetY: Double
}

// MARK: - Engine

final class AutoClickEngine: ObservableObject {
    @Published var urlString: String = "https://www.facebook.com/gaming/play/"
    @Published var points: [ClickPoint] = [ClickPoint(x: 190, y: 360, delayMs: 300)]
    @Published var isRunning: Bool = false
    @Published var showMarkers: Bool = true
    @Published var isBarCollapsed: Bool = false
    @Published var isDimmed: Bool = false
    @Published var showSettings: Bool = false
    @Published var showTapDebug: Bool = false
    @Published var lastHitInfo: String = "Sẵn sàng"
    @Published var cacheStatus: String = ""

    @Published var stopMode: StopMode = .infinite
    @Published var maxClicks: Int = 100
    @Published var timerMinutes: Int = 5
    @Published var timerSeconds: Int = 0
    @Published var totalClicksDone: Int = 0
    @Published var remainingSeconds: Int = 0

    @Published var offsetX: Double = 0
    @Published var offsetY: Double = 0
    @Published var tapMode: TapEngineMode = .ultraLight {
        didSet {
            UserDefaults.standard.set(tapMode.rawValue, forKey: tapModeKey)
        }
    }

    @Published var slots: [SavedPreset?] = Array(repeating: nil, count: 5)
    @Published var selectedPointId: UUID?

    weak var webView: WKWebView?
    var webAreaSize: CGSize = .zero

    private let slotsKey = "AutoClickWeb.SavedSlots.v7"
    private let currentStateKey = "AutoClickWeb.CurrentState.v7"
    private let tapModeKey = "AutoClickWeb.TapMode.v10"

    private let rhythmQueue = DispatchQueue(label: "autoclick.rhythm", qos: .userInteractive)
    private var rhythmToken: Int = 0
    private var runActive: Bool = false
    private var internalClicksDone: Int = 0
    private var pointIndex: Int = 0
    private var nextFireTime: DispatchTime = .now()
    private var countdownTimer: Timer?

    init() {
        loadTapMode()
        loadSlots()
        loadCurrentState()
        if selectedPointId == nil {
            selectedPointId = points.first?.id
        }
    }

    // MARK: - Controls

    func loadURL() {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        urlString = trimmed
        guard let url = URL(string: trimmed) else { return }
        webView?.load(URLRequest(url: url))
        saveCurrentState()
    }

    func reloadPage() {
        webView?.reload()
    }

    func goBack() {
        if webView?.canGoBack == true {
            webView?.goBack()
        }
    }

    func addPoint() {
        let baseX = webAreaSize.width > 40 ? webAreaSize.width / 2 : 190
        let baseY = webAreaSize.height > 40 ? webAreaSize.height / 2 : 360
        let shift = Double((points.count % 6) * 22)
        let newPoint = ClickPoint(
            x: min(max(24, baseX + shift - 44), max(40, Double(webAreaSize.width) - 24)),
            y: min(max(24, baseY + shift - 44), max(40, Double(webAreaSize.height) - 24)),
            delayMs: points.last?.delayMs ?? 300
        )
        points.append(newPoint)
        selectedPointId = newPoint.id
        saveCurrentState()
    }

    func removeLastPoint() {
        guard !points.isEmpty else { return }
        let removed = points.removeLast()
        if selectedPointId == removed.id {
            selectedPointId = points.last?.id
        }
        if points.isEmpty && isRunning {
            stop()
        }
        saveCurrentState()
    }

    func nudgeSelected(dx: Double, dy: Double) {
        guard let id = selectedPointId,
              let idx = points.firstIndex(where: { $0.id == id }) else { return }
        points[idx].x = max(0, points[idx].x + dx)
        points[idx].y = max(0, points[idx].y + dy)
        saveCurrentState()
    }

    func updateDelay(for id: UUID, delta: Double) {
        guard let idx = points.firstIndex(where: { $0.id == id }) else { return }
        points[idx].delayMs = max(60, min(60000, points[idx].delayMs + delta))
        saveCurrentState()
    }

    func toggleRun() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !points.isEmpty else { return }
        saveCurrentState()
        rhythmToken += 1
        let token = rhythmToken

        internalClicksDone = 0
        totalClicksDone = 0
        pointIndex = 0
        runActive = true
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true

        // Snapshot config for lock-free high-priority loop
        let snapshotPoints = points
        let snapshotMode = stopMode
        let snapshotMaxClicks = max(1, maxClicks)
        let snapshotOffX = offsetX
        let snapshotOffY = offsetY
        let snapshotDebug = showTapDebug
        let snapshotFull = (tapMode == .compatible)

        countdownTimer?.invalidate()
        if stopMode == .timer {
            let totalSec = max(1, timerMinutes * 60 + timerSeconds)
            remainingSeconds = totalSec
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
                guard let self = self, self.isRunning else {
                    t.invalidate()
                    return
                }
                if self.remainingSeconds <= 1 {
                    self.remainingSeconds = 0
                    self.stop()
                } else {
                    self.remainingSeconds -= 1
                }
            }
        } else {
            remainingSeconds = 0
        }

        nextFireTime = DispatchTime.now()
        scheduleNextStep(
            token: token,
            snapshotPoints: snapshotPoints,
            snapshotMode: snapshotMode,
            snapshotMaxClicks: snapshotMaxClicks,
            snapshotOffX: snapshotOffX,
            snapshotOffY: snapshotOffY,
            snapshotDebug: snapshotDebug,
            snapshotFull: snapshotFull
        )
    }

    func stop() {
        rhythmToken += 1
        runActive = false
        countdownTimer?.invalidate()
        countdownTimer = nil
        if Thread.isMainThread {
            isRunning = false
            isDimmed = false
            UIApplication.shared.isIdleTimerDisabled = false
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.isRunning = false
                self?.isDimmed = false
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    private func scheduleNextStep(
        token: Int,
        snapshotPoints: [ClickPoint],
        snapshotMode: StopMode,
        snapshotMaxClicks: Int,
        snapshotOffX: Double,
        snapshotOffY: Double,
        snapshotDebug: Bool,
        snapshotFull: Bool
    ) {
        guard runActive, token == rhythmToken, !snapshotPoints.isEmpty else { return }

        let idx = pointIndex % snapshotPoints.count
        let pt = snapshotPoints[idx]
        let delaySec = max(0.06, pt.delayMs / 1000.0)
        let tx = pt.x + snapshotOffX
        let ty = pt.y + snapshotOffY

        let dbgFlag = snapshotDebug ? "1" : "0"
        let fullFlag = snapshotFull ? "1" : "0"
        let jsCall = String(format: "window.__triggerAutoClick&&window.__triggerAutoClick(%.1f,%.1f,%@,%@)", tx, ty, dbgFlag, fullFlag)

        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.runActive, token == self.rhythmToken else { return }
            self.webView?.evaluateJavaScript(jsCall, completionHandler: nil)
            if snapshotMode == .clickCount {
                self.internalClicksDone += 1
                self.totalClicksDone = self.internalClicksDone
                if self.internalClicksDone >= snapshotMaxClicks {
                    self.stop()
                }
            }
        }

        pointIndex = (idx + 1) % snapshotPoints.count
        let now = DispatchTime.now()
        let next = nextFireTime + delaySec
        nextFireTime = next > now ? next : now + delaySec

        rhythmQueue.asyncAfter(deadline: nextFireTime) { [weak self] in
            self?.scheduleNextStep(
                token: token,
                snapshotPoints: snapshotPoints,
                snapshotMode: snapshotMode,
                snapshotMaxClicks: snapshotMaxClicks,
                snapshotOffX: snapshotOffX,
                snapshotOffY: snapshotOffY,
                snapshotDebug: snapshotDebug,
                snapshotFull: snapshotFull
            )
        }
    }

    func injectEngineScriptIfNeeded() {
        webView?.evaluateJavaScript(Self.injectedJS, completionHandler: nil)
    }

    func clearWebCacheKeepLogin() {
        let store = WKWebsiteDataStore.default()
        let cacheTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache
        ]
        store.removeData(ofTypes: cacheTypes, modifiedSince: .distantPast) { [weak self] in
            DispatchQueue.main.async {
                self?.cacheStatus = "Đã dọn bộ nhớ đệm (vẫn giữ đăng nhập FB)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    self?.cacheStatus = ""
                }
            }
        }
    }

    // MARK: - Persistence (5 Slots)

    func saveSlot(_ index: Int) {
        guard (0..<5).contains(index) else { return }
        slots[index] = SavedPreset(
            name: "Bản \(index + 1)",
            urlString: urlString,
            points: points,
            stopMode: stopMode,
            maxClicks: maxClicks,
            timerMinutes: timerMinutes,
            timerSeconds: timerSeconds,
            offsetX: offsetX,
            offsetY: offsetY
        )
        if let data = try? JSONEncoder().encode(slots) {
            UserDefaults.standard.set(data, forKey: slotsKey)
        }
        saveCurrentState()
    }

    func loadSlot(_ index: Int) {
        guard (0..<5).contains(index), let preset = slots[index] else { return }
        if isRunning { stop() }
        urlString = preset.urlString
        points = preset.points.isEmpty ? [ClickPoint(x: 190, y: 360, delayMs: 300)] : preset.points
        selectedPointId = points.first?.id
        stopMode = preset.stopMode
        maxClicks = preset.maxClicks
        timerMinutes = preset.timerMinutes
        timerSeconds = preset.timerSeconds
        offsetX = preset.offsetX
        offsetY = preset.offsetY
        saveCurrentState()
    }

    func saveCurrentState() {
        let payload = CurrentStatePayload(
            urlString: urlString,
            points: points,
            stopMode: stopMode,
            maxClicks: maxClicks,
            timerMinutes: timerMinutes,
            timerSeconds: timerSeconds,
            offsetX: offsetX,
            offsetY: offsetY
        )
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: currentStateKey)
        }
    }

    private func loadCurrentState() {
        guard let data = UserDefaults.standard.data(forKey: currentStateKey),
              let payload = try? JSONDecoder().decode(CurrentStatePayload.self, from: data) else { return }
        urlString = payload.urlString
        points = payload.points.isEmpty ? [ClickPoint(x: 190, y: 360, delayMs: 300)] : payload.points
        stopMode = payload.stopMode
        maxClicks = payload.maxClicks
        timerMinutes = payload.timerMinutes
        timerSeconds = payload.timerSeconds
        offsetX = payload.offsetX
        offsetY = payload.offsetY
    }

    private func loadSlots() {
        guard let data = UserDefaults.standard.data(forKey: slotsKey),
              let decoded = try? JSONDecoder().decode([SavedPreset?].self, from: data),
              decoded.count == 5 else { return }
        slots = decoded
    }

    private func loadTapMode() {
        if let raw = UserDefaults.standard.string(forKey: tapModeKey),
           let mode = TapEngineMode(rawValue: raw) {
            tapMode = mode
        }
    }

    // MARK: - Injected JS Engine (v11)

    static let injectedJS: String = """
    (function() {
        if (window.__autoClickReadyV11) return;
        window.__autoClickReadyV11 = true;
        window.__tapSeqV11 = 1;

        var cacheMap = new WeakMap();
        var cacheTTL = 10000;
        var clearCache = function() { cacheMap = new WeakMap(); };
        window.addEventListener('resize', clearCache, { passive: true });
        window.addEventListener('scroll', clearCache, { passive: true, capture: true });

        function mul2x2(A, B) {
            return [
                A[0]*B[0] + A[2]*B[1],
                A[1]*B[0] + A[3]*B[1],
                A[0]*B[2] + A[2]*B[3],
                A[1]*B[2] + A[3]*B[3]
            ];
        }

        function inv2x2(M) {
            var det = M[0]*M[3] - M[1]*M[2];
            if (Math.abs(det) < 1e-6) return [1, 0, 0, 1];
            return [M[3]/det, -M[1]/det, -M[2]/det, M[0]/det];
        }

        function parseTransform(t) {
            if (!t || t === 'none') return [1, 0, 0, 1];
            var m = t.match(/matrix\\(([^)]+)\\)/);
            if (m) {
                var p = m[1].split(',').map(parseFloat);
                if (p.length >= 4) return [p[0], p[1], p[2], p[3]];
            }
            return [1, 0, 0, 1];
        }

        function getCumulativeLinearMatrix(el) {
            var now = Date.now();
            var cached = cacheMap.get(el);
            if (cached && (now - cached.ts) < cacheTTL) return cached;

            var M = [1, 0, 0, 1];
            var cur = el;
            while (cur && cur !== document.documentElement) {
                var st = window.getComputedStyle(cur);
                M = mul2x2(parseTransform(st.transform), M);
                cur = cur.parentElement;
            }
            var rect = el.getBoundingClientRect();
            var res = {
                inv: inv2x2(M),
                cx: rect.left + rect.width / 2,
                cy: rect.top + rect.height / 2,
                w: el.clientWidth || rect.width,
                h: el.clientHeight || rect.height,
                ts: now
            };
            cacheMap.set(el, res);
            return res;
        }

        function showRipple(x, y, color) {
            var d = document.createElement('div');
            d.style.cssText = 'position:fixed;left:' + (x-4) + 'px;top:' + (y-4) +
                'px;width:8px;height:8px;border-radius:50%;background:' + color +
                ';pointer-events:none;z-index:2147483647;opacity:0.9;transition:opacity 0.25s ease-out;';
            (document.body || document.documentElement).appendChild(d);
            setTimeout(function() { d.style.opacity = '0'; setTimeout(function() { d.remove(); }, 260); }, 80);
        }

        function dispatchTap(target, x, y, full) {
            var pid = (window.__tapSeqV11 = (window.__tapSeqV11 % 100000) + 1);
            var base = {
                bubbles: true, cancelable: true, view: window,
                clientX: x, clientY: y, screenX: x, screenY: y,
                pointerId: pid, pointerType: 'touch', isPrimary: true, button: 0, buttons: 1
            };

            try {
                target.dispatchEvent(new PointerEvent('pointerdown', base));
            } catch (e) {}

            if (full) {
                try {
                    target.dispatchEvent(new MouseEvent('mousedown', {
                        bubbles: true, cancelable: true, view: window,
                        clientX: x, clientY: y, button: 0, buttons: 1
                    }));
                } catch (e) {}
                try {
                    if (typeof Touch === 'function' && typeof TouchEvent === 'function') {
                        var touch = new Touch({
                            identifier: pid, target: target,
                            clientX: x, clientY: y, pageX: x, pageY: y,
                            radiusX: 4, radiusY: 4, force: 1
                        });
                        target.dispatchEvent(new TouchEvent('touchstart', {
                            bubbles: true, cancelable: true,
                            touches: [touch], targetTouches: [touch], changedTouches: [touch]
                        }));
                    }
                } catch (e) {}
            }

            setTimeout(function() {
                try {
                    target.dispatchEvent(new PointerEvent('pointerup', {
                        bubbles: true, cancelable: true, view: window,
                        clientX: x, clientY: y, screenX: x, screenY: y,
                        pointerId: pid, pointerType: 'touch', isPrimary: true, button: 0, buttons: 0
                    }));
                } catch (e) {}

                if (full) {
                    try {
                        target.dispatchEvent(new MouseEvent('mouseup', {
                            bubbles: true, cancelable: true, view: window,
                            clientX: x, clientY: y, button: 0, buttons: 0
                        }));
                    } catch (e) {}
                    try {
                        if (typeof Touch === 'function' && typeof TouchEvent === 'function') {
                            var touchEnd = new Touch({
                                identifier: pid, target: target,
                                clientX: x, clientY: y, pageX: x, pageY: y,
                                radiusX: 4, radiusY: 4, force: 0
                            });
                            target.dispatchEvent(new TouchEvent('touchend', {
                                bubbles: true, cancelable: true,
                                touches: [], targetTouches: [], changedTouches: [touchEnd]
                            }));
                        }
                    } catch (e) {}
                }

                try {
                    target.dispatchEvent(new MouseEvent('click', {
                        bubbles: true, cancelable: true, view: window,
                        clientX: x, clientY: y, button: 0, buttons: 0
                    }));
                } catch (e) {}
            }, 35);
        }

        function postStatus(msg) {
            try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.autoClickStatus) {
                    window.webkit.messageHandlers.autoClickStatus.postMessage(msg);
                }
            } catch (e) {}
        }

        window.addEventListener('message', function(ev) {
            var data = ev.data;
            if (!data || data.type !== '__AUTO_CLICK_V11__') return;
            var ix = data.x, iy = data.y, dbg = data.dbg, full = data.full;
            if (dbg) showRipple(ix, iy, '#00e5ff');
            var el = document.elementFromPoint(ix, iy) || document.body || document.documentElement;
            if (!el) return;
            if (el.tagName === 'IFRAME') {
                var info = getCumulativeLinearMatrix(el);
                var dx = ix - info.cx, dy = iy - info.cy;
                var lx = info.inv[0]*dx + info.inv[2]*dy + info.w / 2;
                var ly = info.inv[1]*dx + info.inv[3]*dy + info.h / 2;
                try {
                    el.contentWindow.postMessage({ type: '__AUTO_CLICK_V11__', x: lx, y: ly, dbg: dbg, full: full }, '*');
                } catch (e) {}
                return;
            }
            dispatchTap(el, ix, iy, full);
        });

        window.__triggerAutoClick = function(x, y, dbgNum, fullNum) {
            var dbg = !!dbgNum;
            var full = !!fullNum;
            var vv = window.visualViewport;
            var vx = vv ? (x - vv.offsetLeft) : x;
            var vy = vv ? (y - vv.offsetTop) : y;

            if (dbg) showRipple(vx, vy, '#00ff66');
            var el = document.elementFromPoint(vx, vy);
            if (!el) {
                if (dbg) postStatus('Miss (' + Math.round(vx) + ',' + Math.round(vy) + ')');
                return;
            }
            if (el.tagName === 'IFRAME') {
                var info = getCumulativeLinearMatrix(el);
                var dx = vx - info.cx, dy = vy - info.cy;
                var lx = info.inv[0]*dx + info.inv[2]*dy + info.w / 2;
                var ly = info.inv[1]*dx + info.inv[3]*dy + info.h / 2;
                if (dbg) postStatus('IFRAME (' + Math.round(lx) + ',' + Math.round(ly) + ')');
                try {
                    el.contentWindow.postMessage({ type: '__AUTO_CLICK_V11__', x: lx, y: ly, dbg: dbg, full: full }, '*');
                } catch (e) {}
                return;
            }
            if (dbg) postStatus(el.tagName + ' (' + Math.round(vx) + ',' + Math.round(vy) + ')');
            dispatchTap(el, vx, vy, full);
        };
    })();
    """
}

// MARK: - WebView Wrapper

struct AutoClickWebView: UIViewRepresentable {
    @ObservedObject var engine: AutoClickEngine

    func makeCoordinator() -> Coordinator {
        Coordinator(engine: engine)
    }

    func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        let userScript = WKUserScript(
            source: AutoClickEngine.injectedJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        contentController.addUserScript(userScript)
        contentController.add(context.coordinator, name: "autoClickStatus")

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = true

        engine.webView = webView
        if let url = URL(string: engine.urlString) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private weak var engine: AutoClickEngine?

        init(engine: AutoClickEngine) {
