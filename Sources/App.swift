import SwiftUI
import UIKit
import WebKit
import Combine

// MARK: - Models

enum StopMode: String, Codable, CaseIterable, Identifiable {
    case infinite, clickCount, timer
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
    case ultraLight, compatible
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
    @Published var tapMode: TapEngineMode = .compatible {
        didSet { UserDefaults.standard.set(tapMode.rawValue, forKey: tapModeKey) }
    }

    @Published var slots: [SavedPreset?] = Array(repeating: nil, count: 5)
    @Published var selectedPointId: UUID?

    weak var webView: WKWebView?
    var webAreaSize: CGSize = .zero

    private let slotsKey = "AutoClickWeb.SavedSlots.v7"
    private let currentStateKey = "AutoClickWeb.CurrentState.v7"
    private let tapModeKey = "AutoClickWeb.TapMode.v12"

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
        if selectedPointId == nil { selectedPointId = points.first?.id }
    }

    func loadURL() {
        var s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        urlString = s
        if let url = URL(string: s) {
            webView?.load(URLRequest(url: url))
            saveCurrentState()
        }
    }

    func reloadPage() { webView?.reload() }
    func goBack() { if webView?.canGoBack == true { webView?.goBack() } }

    func addPoint() {
        let bx = webAreaSize.width > 40 ? Double(webAreaSize.width) / 2 : 190
        let by = webAreaSize.height > 40 ? Double(webAreaSize.height) / 2 : 360
        let shift = Double((points.count % 6) * 22)
        let p = ClickPoint(
            x: min(max(24, bx + shift - 44), max(40, Double(webAreaSize.width) - 24)),
            y: min(max(24, by + shift - 44), max(40, Double(webAreaSize.height) - 24)),
            delayMs: points.last?.delayMs ?? 300
        )
        points.append(p)
        selectedPointId = p.id
        saveCurrentState()
    }

    func removeLastPoint() {
        guard !points.isEmpty else { return }
        let removed = points.removeLast()
        if selectedPointId == removed.id { selectedPointId = points.last?.id }
        if points.isEmpty && isRunning { stop() }
        saveCurrentState()
    }

    func nudgeSelected(dx: Double, dy: Double) {
        guard let id = selectedPointId, let idx = points.firstIndex(where: { $0.id == id }) else { return }
        points[idx].x = max(0, points[idx].x + dx)
        points[idx].y = max(0, points[idx].y + dy)
        saveCurrentState()
    }

    func updateDelay(for id: UUID, delta: Double) {
        guard let idx = points.firstIndex(where: { $0.id == id }) else { return }
        points[idx].delayMs = max(60, min(60000, points[idx].delayMs + delta))
        saveCurrentState()
    }

    func toggleRun() { isRunning ? stop() : start() }

    func start() {
        guard !points.isEmpty else { return }
        saveCurrentState()
        injectEngineScriptIfNeeded()
        rhythmToken += 1
        let token = rhythmToken

        internalClicksDone = 0
        totalClicksDone = 0
        pointIndex = 0
        runActive = true
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true

        let snapPoints = points
        let snapMode = stopMode
        let snapMax = max(1, maxClicks)
        let snapOX = offsetX
        let snapOY = offsetY
        let snapDbg = showTapDebug ? "1" : "0"
        let snapFull = (tapMode == .compatible) ? "1" : "0"

        countdownTimer?.invalidate()
        if stopMode == .timer {
            remainingSeconds = max(1, timerMinutes * 60 + timerSeconds)
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
                guard let self = self, self.isRunning else { t.invalidate(); return }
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
        scheduleNextStep(token: token, pts: snapPoints, mode: snapMode, maxC: snapMax, ox: snapOX, oy: snapOY, dbg: snapDbg, full: snapFull)
    }

    func stop() {
        rhythmToken += 1
        runActive = false
        countdownTimer?.invalidate()
        countdownTimer = nil
        let finish = { [weak self] in
            self?.isRunning = false
            self?.isDimmed = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    }

    private func scheduleNextStep(token: Int, pts: [ClickPoint], mode: StopMode, maxC: Int, ox: Double, oy: Double, dbg: String, full: String) {
        guard runActive, token == rhythmToken, !pts.isEmpty else { return }

        let idx = pointIndex % pts.count
        let pt = pts[idx]
        let delaySec = max(0.06, pt.delayMs / 1000.0)
        let rx = ((pt.x + ox) * 10).rounded() / 10
        let ry = ((pt.y + oy) * 10).rounded() / 10
        let jsCall = "window.__triggerAutoClick&&window.__triggerAutoClick(\(rx),\(ry),\(dbg),\(full))"

        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.runActive, token == self.rhythmToken else { return }
            self.webView?.evaluateJavaScript(jsCall, completionHandler: nil)
            if mode == .clickCount {
                self.internalClicksDone += 1
                self.totalClicksDone = self.internalClicksDone
                if self.internalClicksDone >= maxC { self.stop() }
            }
        }

        pointIndex = (idx + 1) % pts.count
        let now = DispatchTime.now()
        let next = nextFireTime + delaySec
        nextFireTime = next > now ? next : now + delaySec

        rhythmQueue.asyncAfter(deadline: nextFireTime) { [weak self] in
            self?.scheduleNextStep(token: token, pts: pts, mode: mode, maxC: maxC, ox: ox, oy: oy, dbg: dbg, full: full)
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
                self?.cacheStatus = "Đã dọn rác web (vẫn giữ đăng nhập FB)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self?.cacheStatus = "" }
            }
        }
    }

    func saveSlot(_ index: Int) {
        guard (0..<5).contains(index) else { return }
        slots[index] = SavedPreset(
            name: "Bản \(index + 1)", urlString: urlString, points: points,
            stopMode: stopMode, maxClicks: maxClicks, timerMinutes: timerMinutes,
            timerSeconds: timerSeconds, offsetX: offsetX, offsetY: offsetY
        )
        if let data = try? JSONEncoder().encode(slots) {
            UserDefaults.standard.set(data, forKey: slotsKey)
        }
        saveCurrentState()
    }

    func loadSlot(_ index: Int) {
        guard (0..<5).contains(index), let p = slots[index] else { return }
        if isRunning { stop() }
        urlString = p.urlString
        points = p.points.isEmpty ? [ClickPoint(x: 190, y: 360, delayMs: 300)] : p.points
        selectedPointId = points.first?.id
        stopMode = p.stopMode
        maxClicks = p.maxClicks
        timerMinutes = p.timerMinutes
        timerSeconds = p.timerSeconds
        offsetX = p.offsetX
        offsetY = p.offsetY
        saveCurrentState()
    }

    func saveCurrentState() {
        let payload = CurrentStatePayload(
            urlString: urlString, points: points, stopMode: stopMode,
            maxClicks: maxClicks, timerMinutes: timerMinutes,
            timerSeconds: timerSeconds, offsetX: offsetX, offsetY: offsetY
        )
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: currentStateKey)
        }
    }

    private func loadCurrentState() {
        guard let data = UserDefaults.standard.data(forKey: currentStateKey),
              let p = try? JSONDecoder().decode(CurrentStatePayload.self, from: data) else { return }
        urlString = p.urlString
        points = p.points.isEmpty ? [ClickPoint(x: 190, y: 360, delayMs: 300)] : p.points
        stopMode = p.stopMode
        maxClicks = p.maxClicks
        timerMinutes = p.timerMinutes
        timerSeconds = p.timerSeconds
        offsetX = p.offsetX
        offsetY = p.offsetY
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
            return [A[0]*B[0]+A[2]*B[1], A[1]*B[0]+A[3]*B[1], A[0]*B[2]+A[2]*B[3], A[1]*B[2]+A[3]*B[3]];
        }
        function inv2x2(M) {
            var det = M[0]*M[3]-M[1]*M[2];
            if (Math.abs(det) < 1e-6) return [1,0,0,1];
            return [M[3]/det, -M[1]/det, -M[2]/det, M[0]/det];
        }
        function parseTransform(t) {
            if (!t || t === 'none') return [1,0,0,1];
            var m = t.match(/matrix\\(([^)]+)\\)/);
            if (m) {
                var p = m[1].split(',').map(parseFloat);
                if (p.length >= 4) return [p[0], p[1], p[2], p[3]];
            }
            return [1,0,0,1];
        }
        function getCumulativeLinearMatrix(el) {
            var now = Date.now();
            var c = cacheMap.get(el);
            if (c && (now - c.ts) < cacheTTL) return c;
            var M = [1,0,0,1], cur = el;
            while (cur && cur !== document.documentElement) {
                M = mul2x2(parseTransform(window.getComputedStyle(cur).transform), M);
                cur = cur.parentElement;
            }
            var r = el.getBoundingClientRect();
            var res = { inv: inv2x2(M), cx: r.left+r.width/2, cy: r.top+r.height/2, w: el.clientWidth||r.width, h: el.clientHeight||r.height, ts: now };
            cacheMap.set(el, res);
            return res;
        }
        function showRipple(x, y, color) {
            var d = document.createElement('div');
            d.style.cssText = 'position:fixed;left:'+(x-4)+'px;top:'+(y-4)+'px;width:8px;height:8px;border-radius:50%;background:'+color+';pointer-events:none;z-index:2147483647;opacity:0.9;transition:opacity 0.25s ease-out;';
            (document.body || document.documentElement).appendChild(d);
            setTimeout(function() { d.style.opacity = '0'; setTimeout(function() { d.remove(); }, 260); }, 80);
        }
        function dispatchTap(target, x, y, full) {
            var pid = (window.__tapSeqV11 = (window.__tapSeqV11 % 100000) + 1);
            try {
                target.dispatchEvent(new PointerEvent('pointerdown', {
                    bubbles: true, cancelable: true, view: window, clientX: x, clientY: y,
                    screenX: x, screenY: y, pointerId: pid, pointerType: 'touch', isPrimary: true, button: 0, buttons: 1
                }));
            } catch (e) {}
            if (full) {
                try { target.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true, view: window, clientX: x, clientY: y, button: 0, buttons: 1 })); } catch (e) {}
                try {
                    if (typeof Touch === 'function' && typeof TouchEvent === 'function') {
                        var t1 = new Touch({ identifier: pid, target: target, clientX: x, clientY: y, pageX: x, pageY: y, radiusX: 4, radiusY: 4, force: 1 });
                        target.dispatchEvent(new TouchEvent('touchstart', { bubbles: true, cancelable: true, touches: [t1], targetTouches: [t1], changedTouches: [t1] }));
                    }
                } catch (e) {}
            }
            setTimeout(function() {
                try {
                    target.dispatchEvent(new PointerEvent('pointerup', {
                        bubbles: true, cancelable: true, view: window, clientX: x, clientY: y,
                        screenX: x, screenY: y, pointerId: pid, pointerType: 'touch', isPrimary: true, button: 0, buttons: 0
                    }));
                } catch (e) {}
                if (full) {
                    try { target.dispatchEvent(new MouseEvent('mouseup', { bubbles: true, cancelable: true, view: window, clientX: x, clientY: y, button: 0, buttons: 0 })); } catch (e) {}
                    try {
                        if (typeof Touch === 'function' && typeof TouchEvent === 'function') {
                            var t2 = new Touch({ identifier: pid, target: target, clientX: x, clientY: y, pageX: x, pageY: y, radiusX: 4, radiusY: 4, force: 0 });
                            target.dispatchEvent(new TouchEvent('touchend', { bubbles: true, cancelable: true, touches: [], targetTouches: [], changedTouches: [t2] }));
                        }
                    } catch (e) {}
                }
                try { target.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window, clientX: x, clientY: y, button: 0, buttons: 0 })); } catch (e) {}
            }, 35);
        }
        function postStatus(msg) {
            try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.autoClickStatus) {
                    window.webkit.messageHandlers.autoClickStatus.postMessage(msg);
                }
            } catch (e) {}
        }
        function mapToIframe(el, x, y) {
            var info = getCumulativeLinearMatrix(el);
            var dx = x - info.cx, dy = y - info.cy;
            return { x: info.inv[0]*dx + info.inv[2]*dy + info.w/2, y: info.inv[1]*dx + info.inv[3]*dy + info.h/2 };
        }
        window.addEventListener('message', function(ev) {
            var d = ev.data;
            if (!d || d.type !== '__AUTO_CLICK_V11__') return;
            if (d.dbg) showRipple(d.x, d.y, '#00e5ff');
            var el = document.elementFromPoint(d.x, d.y) || document.body || document.documentElement;
            if (!el) return;
            if (el.tagName === 'IFRAME') {
                var p = mapToIframe(el, d.x, d.y);
                try { el.contentWindow.postMessage({ type: '__AUTO_CLICK_V11__', x: p.x, y: p.y, dbg: d.dbg, full: d.full }, '*'); } catch (e) {}
                return;
            }
            dispatchTap(el, d.x, d.y, d.full);
        });
        window.__triggerAutoClick = function(x, y, dbgNum, fullNum) {
            var dbg = !!dbgNum, full = !!fullNum;
            var vv = window.visualViewport;
            var vx = vv ? (x - vv.offsetLeft) : x;
            var vy = vv ? (y - vv.offsetTop) : y;
            if (dbg) showRipple(vx, vy, '#00ff66');
            var el = document.elementFromPoint(vx, vy);
            if (!el) { if (dbg) postStatus('Miss ('+Math.round(vx)+','+Math.round(vy)+')'); return; }
            if (el.tagName === 'IFRAME') {
                var p = mapToIframe(el, vx, vy);
                if (dbg) postStatus('IFRAME ('+Math.round(p.x)+','+Math.round(p.y)+')');
                try { el.contentWindow.postMessage({ type: '__AUTO_CLICK_V11__', x: p.x, y: p.y, dbg: dbg, full: full }, '*'); } catch (e) {}
                return;
            }
            if (dbg) postStatus(el.tagName+' ('+Math.round(vx)+','+Math.round(vy)+')');
            dispatchTap(el, vx, vy, full);
        };
    })();
    """
}

// MARK: - WebView

struct AutoClickWebView: UIViewRepresentable {
    @ObservedObject var engine: AutoClickEngine

    func makeCoordinator() -> Coordinator { Coordinator(engine: engine) }

    func makeUIView(context: Context) -> WKWebView {
        let cc = WKUserContentController()
        cc.addUserScript(WKUserScript(source: AutoClickEngine.injectedJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        cc.add(context.coordinator, name: "autoClickStatus")

        let cfg = WKWebViewConfiguration()
        cfg.userContentController = cc
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = true

        engine.webView = wv
        if let url = URL(string: engine.urlString) { wv.load(URLRequest(url: url)) }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private weak var engine: AutoClickEngine?
        init(engine: AutoClickEngine) { self.engine = engine }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            engine?.injectEngineScriptIfNeeded()
            if let cur = webView.url?.absoluteString, !cur.isEmpty {
                DispatchQueue.main.async { self.engine?.urlString = cur }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "autoClickStatus", let text = message.body as? String else { return }
            DispatchQueue.main.async { self.engine?.lastHitInfo = text }
        }
    }
}

// MARK: - Target Marker

struct TargetMarkerView: View {
    let number: Int
    let isSelected: Bool
    @Binding var point: ClickPoint
    let onSelect: () -> Void
    let onDragEnd: () -> Void
    @State private var dragStart: CGPoint?

    var body: some View {
        ZStack {
            Circle().stroke(isSelected ? Color.yellow : Color.red, lineWidth: 1.5).frame(width: 32, height: 32)
                .background(Circle().fill(Color.black.opacity(0.08)))
            Rectangle().fill(Color.red.opacity(0.85)).frame(width: 10, height: 1).offset(x: -11)
            Rectangle().fill(Color.red.opacity(0.85)).frame(width: 10, height: 1).offset(x: 11)
            Rectangle().fill(Color.red.opacity(0.85)).frame(width: 1, height: 10).offset(y: -11)
            Rectangle().fill(Color.red.opacity(0.85)).frame(width: 1, height: 10).offset(y: 11)
            Circle().fill(Color.red).frame(width: 3, height: 3)
            Text("\(number)").font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                .frame(width: 16, height: 16).background(isSelected ? Color.orange : Color.red)
                .clipShape(Circle()).offset(x: 16, y: -16)
        }
        .frame(width: 48, height: 48)
        .contentShape(Rectangle())
        .position(x: point.x, y: point.y)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("webArea"))
                .onChanged { v in
                    if dragStart == nil { onSelect(); dragStart = CGPoint(x: point.x, y: point.y) }
                    if let s = dragStart {
                        point.x = max(0, s.x + v.translation.width)
                        point.y = max(0, s.y + v.translation.height)
                    }
                }
                .onEnded { _ in dragStart = nil; onDragEnd() }
        )
    }
}

// MARK: - Settings

struct SettingsSheetView: View {
    @ObservedObject var engine: AutoClickEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Chế độ chạm & Tốc độ")) {
                    Picker("Chế độ chạm", selection: $engine.tapMode) {
                        ForEach(TapEngineMode.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    Text(engine.tapMode == .ultraLight
                         ? "Siêu nhẹ: chỉ gửi PointerEvent (một số game FB sẽ không nhận)."
                         : "Tương thích: gửi thêm sự kiện cảm ứng đầy đủ nếu nút game không nhận.")
                        .font(.caption).foregroundColor(.secondary)
                    Toggle("Hiện chấm debug xanh lá/xanh dương", isOn: $engine.showTapDebug)
                }

                Section(header: Text("Chế độ dừng")) {
                    Picker("Dừng theo", selection: $engine.stopMode) {
                        ForEach(StopMode.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    if engine.stopMode == .clickCount {
                        Stepper("Giới hạn: \(engine.maxClicks) lần", value: $engine.maxClicks, in: 1...999999)
                    } else if engine.stopMode == .timer {
                        Stepper("Phút: \(engine.timerMinutes)", value: $engine.timerMinutes, in: 0...240)
                        Stepper("Giây: \(engine.timerSeconds)", value: $engine.timerSeconds, in: 0...59)
                    }
                }

                Section(header: Text("Độ trễ từng điểm (ms)")) {
                    ForEach($engine.points) { $pt in
                        if let idx = engine.points.firstIndex(where: { $0.id == pt.id }) {
                            HStack(spacing: 8) {
                                Text("Điểm \(idx + 1)").font(.subheadline.bold()).frame(width: 62, alignment: .leading)
                                Button("−50") { engine.updateDelay(for: pt.id, delta: -50) }.buttonStyle(.bordered).controlSize(.small)
                                TextField("ms", value: $pt.delayMs, format: .number)
                                    .keyboardType(.decimalPad).multilineTextAlignment(.center)
                                    .textFieldStyle(.roundedBorder).frame(width: 68)
                                Button("+50") { engine.updateDelay(for: pt.id, delta: 50) }.buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                }

                Section(header: Text("Căn chỉnh tâm (±20px) & Nhích 1px")) {
                    HStack { Text("Offset X: \(Int(engine.offsetX)) px"); Slider(value: $engine.offsetX, in: -20...20, step: 1) }
                    HStack { Text("Offset Y: \(Int(engine.offsetY)) px"); Slider(value: $engine.offsetY, in: -20...20, step: 1) }
                    HStack(spacing: 12) {
                        Text("Nhích:").font(.caption)
                        Spacer()
                        Button("←") { engine.nudgeSelected(dx: -1, dy: 0) }.buttonStyle(.bordered)
                        Button("→") { engine.nudgeSelected(dx: 1, dy: 0) }.buttonStyle(.bordered)
                        Button("↑") { engine.nudgeSelected(dx: 0, dy: -1) }.buttonStyle(.bordered)
                        Button("↓") { engine.nudgeSelected(dx: 0, dy: 1) }.buttonStyle(.bordered)
                    }
                }

                Section(header: Text("5 Bản lưu cấu hình")) {
                    ForEach(0..<5, id: \.self) { i in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("Bản \(i + 1)").font(.subheadline.bold())
                                Text(engine.slots[i].map { "\($0.points.count) điểm • \($0.stopMode.title)" } ?? "Trống")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Lưu") { engine.saveSlot(i) }.buttonStyle(.borderedProminent).controlSize(.small)
                            Button("Nạp") { engine.loadSlot(i); dismiss() }
                                .buttonStyle(.bordered).controlSize(.small).disabled(engine.slots[i] == nil)
                        }
                    }
                }

                Section(header: Text("Bộ nhớ web")) {
                    Button { engine.clearWebCacheKeepLogin() } label: {
                        Label("Dọn rác web (giữ đăng nhập FB)", systemImage: "trash")
                    }
                    if !engine.cacheStatus.isEmpty {
                        Text(engine.cacheStatus).font(.caption).foregroundColor(.green)
                    }
                }
            }
            .navigationTitle("Cài đặt Auto Click")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { engine.saveCurrentState(); dismiss() }
                }
            }
        }
    }
}

// MARK: - Main View

struct ContentView: View {
    @StateObject private var engine = AutoClickEngine()
    @State private var barPosition: CGPoint = CGPoint(x: 195, y: 120)
    @State private var barDragStart: CGPoint?

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button { engine.goBack() } label: { Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold)) }
                    TextField("Nhập link game...", text: $engine.urlString)
                        .textInputAutocapitalization(.never).autocorrectionDisabled(true)
                        .keyboardType(.URL).textFieldStyle(.roundedBorder).font(.system(size: 13))
                        .onSubmit { engine.loadURL() }
                    Button("Đi") { engine.loadURL() }.buttonStyle(.borderedProminent).controlSize(.small)
                    Button { engine.reloadPage() } label: { Image(systemName: "arrow.clockwise") }
                }
                .padding(.horizontal, 10).padding(.vertical, 6).background(Color(.systemBackground))

                if engine.showTapDebug {
                    Text(engine.lastHitInfo).font(.system(size: 11, design: .monospaced)).foregroundColor(.green)
                        .frame(maxWidth: .infinity).padding(.vertical, 2).background(Color.black)
                }

                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        AutoClickWebView(engine: engine)
                            .onAppear { engine.webAreaSize = geo.size }
                            .onChange(of: geo.size) { engine.webAreaSize = $0 }
                        if engine.showMarkers {
                            ForEach(Array(engine.points.enumerated()), id: \.element.id) { idx, pt in
                                TargetMarkerView(
                                    number: idx + 1, isSelected: engine.selectedPointId == pt.id,
                                    point: $engine.points[idx],
                                    onSelect: { engine.selectedPointId = pt.id },
                                    onDragEnd: { engine.saveCurrentState() }
                                )
                            }
                        }
                    }
                    .coordinateSpace(name: "webArea")
                }
            }

            floatingControlBar
                .position(barPosition)
                .gesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { v in
                            if barDragStart == nil { barDragStart = barPosition }
                            if let s = barDragStart {
                                barPosition = CGPoint(x: max(28, s.x + v.translation.width), y: max(60, s.y + v.translation.height))
                            }
                        }
                        .onEnded { _ in barDragStart = nil }
                )

            if engine.isDimmed {
                Color.black.ignoresSafeArea()
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "moon.stars.fill").font(.title2).foregroundColor(.white.opacity(0.35))
                            Text("Chạm đúp để sáng lại").font(.caption).foregroundColor(.white.opacity(0.35))
                        }
                    )
                    .onTapGesture(count: 2) { engine.isDimmed = false }
            }
        }
        .sheet(isPresented: $engine.showSettings) { SettingsSheetView(engine: engine) }
    }

    private var floatingControlBar: some View {
        HStack(spacing: 10) {
            Button { engine.toggleRun() } label: {
                Image(systemName: engine.isRunning ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold)).foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(engine.isRunning ? Color.orange : Color.green).clipShape(Circle())
            }
            if !engine.isBarCollapsed {
                if engine.isRunning && engine.stopMode == .timer {
                    Text(String(format: "%02d:%02d", engine.remainingSeconds / 60, engine.remainingSeconds % 60))
                        .font(.system(size: 11, design: .monospaced))
                } else if engine.isRunning && engine.stopMode == .clickCount {
                    Text("\(engine.totalClicksDone)/\(engine.maxClicks)").font(.system(size: 11, design: .monospaced))
                }
                Button { engine.addPoint() } label: { Image(systemName: "plus.circle.fill").font(.system(size: 20)) }
                Button { engine.removeLastPoint() } label: { Image(systemName: "minus.circle.fill").font(.system(size: 20)).foregroundColor(.red) }
                Button { engine.showMarkers.toggle() } label: { Image(systemName: engine.showMarkers ? "eye" : "eye.slash.fill").font(.system(size: 18)) }
                Button { engine.isDimmed = true } label: { Image(systemName: "moon.fill").font(.system(size: 17)).foregroundColor(.purple) }
                Button { engine.showSettings = true } label: { Image(systemName: "gearshape.fill").font(.system(size: 18)) }
            }
            Button { withAnimation(.easeInOut(duration: 0.15)) { engine.isBarCollapsed.toggle() } } label: {
                Image(systemName: engine.isBarCollapsed ? "chevron.right" : "chevron.left")
                    .font(.system(size: 13, weight: .bold)).foregroundColor(.secondary).frame(width: 22, height: 28)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color(.systemBackground).opacity(0.88)).cornerRadius(22)
        .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 2)
    }
}

@main
struct AutoClickWebApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
// === HET FILE ===
