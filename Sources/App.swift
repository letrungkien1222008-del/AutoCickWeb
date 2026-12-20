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
    @Published var tapMode: TapEngineMode = .ultraLight {
        didSet { UserDefaults.standard.set(tapMode.rawValue, forKey: tapModeKey) }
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
            var el = document.elementFromPoint(d.x, d.y) || document.body ||
