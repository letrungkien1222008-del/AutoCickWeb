import SwiftUI
import WebKit
import UIKit

@main
struct AutoClickWebApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

enum StopMode: String, Codable, CaseIterable, Identifiable {
    case infinite = "Vô hạn"
    case clickCount = "Số lần"
    case timer = "Hẹn giờ"

    var id: String { rawValue }
}

enum TapEngineMode: String, Codable, CaseIterable, Identifiable {
    case lite = "Siêu nhẹ"
    case full = "Tương thích"

    var id: String { rawValue }
}

struct ClickPoint: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var number: Int
    var x: Double
    var y: Double
    var delayMs: Double

    var position: CGPoint {
        get { CGPoint(x: x, y: y) }
        set {
            x = Double(newValue.x)
            y = Double(newValue.y)
        }
    }
}

struct SavedPreset: Identifiable, Codable {
    var id: Int
    var name: String
    var urlText: String
    var points: [ClickPoint]
    var stopMode: StopMode
    var maxClicks: Int
    var timerMinutes: Int
    var timerSeconds: Int
    var offsetX: Double?
    var offsetY: Double?
}

final class AutoClickEngine: ObservableObject {
    @Published var urlText: String = "https://www.facebook.com"
    @Published var points: [ClickPoint] = [
        ClickPoint(number: 1, x: 180, y: 320, delayMs: 500)
    ]
    @Published var isRunning: Bool = false
    @Published var hideTargets: Bool = false
    @Published var showTapDebug: Bool = false
    @Published var barCollapsed: Bool = false
    @Published var barPosition: CGPoint = CGPoint(x: 38, y: 260)

    @Published var tapMode: TapEngineMode = .lite
    @Published var isScreenDimmed: Bool = false

    @Published var offsetX: Double = 0
    @Published var offsetY: Double = 0

    @Published var stopMode: StopMode = .infinite
    @Published var maxClicks: Int = 100
    @Published var timerMinutes: Int = 5
    @Published var timerSeconds: Int = 0

    @Published var totalClicksDone: Int = 0
    @Published var remainingSeconds: Int = 0

    @Published var slots: [SavedPreset] = []
    @Published var lastToast: String? = nil
    @Published var lastHitInfo: String = ""

    let webView: WKWebView

    private let clickQueue = DispatchQueue(label: "autoclick.rhythm", qos: .userInteractive)
    private var nextFireTime: DispatchTime = .now()
    private var internalClicksDone: Int = 0
    private var currentIndex: Int = 0
    private var pendingWork: DispatchWorkItem?
    private var countdownTimer: Timer?
    private var endTime: Date?

    private let slotsKey = "AutoClickWeb.SavedSlots.v7"
    private let currentStateKey = "AutoClickWeb.CurrentState.v7"
    private let tapModeKey = "AutoClickWeb.TapMode.v10"

    static let injectedJS = """
    (function() {
      if (window.__autoClickReadyV11) return 'ALREADY';
      window.__autoClickReadyV11 = true;
      window.__tapSeqV11 = 1;

      let cachedIframe = null;
      let cachedInfo = null;
      let cachedAt = 0;

      function invalidateCache() {
        cachedIframe = null;
        cachedInfo = null;
        cachedAt = 0;
      }
      window.addEventListener('resize', invalidateCache, { passive: true });
      window.addEventListener('scroll', invalidateCache, { passive: true });

      function mul2x2(m1, m2) {
        return [
          m1[0]*m2[0] + m1[2]*m2[1],
          m1[1]*m2[0] + m1[3]*m2[1],
          m1[0]*m2[2] + m1[2]*m2[3],
          m1[1]*m2[2] + m1[3]*m2[3]
        ];
      }

      function inv2x2(m) {
        const det = m[0]*m[3] - m[1]*m[2];
        if (Math.abs(det) < 1e-8) return [1, 0, 0, 1];
        return [m[3]/det, -m[1]/det, -m[2]/det, m[0]/det];
      }

      function parseTransform(str) {
        if (!str || str === 'none') return [1, 0, 0, 1];
        const m = str.match(/matrix\\(([^)]+)\\)/);
        if (m) {
          const p = m[1].split(',').map(Number);
          return [p[0], p[1], p[2], p[3]];
        }
        const m3 = str.match(/matrix3d\\(([^)]+)\\)/);
        if (m3) {
          const p = m3[1].split(',').map(Number);
          return [p[0], p[1], p[4], p[5]];
        }
        return [1, 0, 0, 1];
      }

      function getIframeInfo(el) {
        const now = Date.now();
        if (cachedIframe === el && cachedInfo && (now - cachedAt) < 10000) {
          return cachedInfo;
        }
        const chain = [];
        let node = el;
        while (node && node.nodeType === 1) {
          const t = window.getComputedStyle(node).transform;
          if (t && t !== 'none') chain.push(parseTransform(t));
          node = node.parentElement;
        }
        let mat = [1, 0, 0, 1];
        for (let i = chain.length - 1; i >= 0; i--) mat = mul2x2(mat, chain[i]);
        const rect = el.getBoundingClientRect();
        cachedIframe = el;
        cachedInfo = {
          cx: rect.left + rect.width / 2,
          cy: rect.top + rect.height / 2,
          hw: (el.clientWidth || rect.width) / 2,
          hh: (el.clientHeight || rect.height) / 2,
          inv: inv2x2(mat)
        };
        cachedAt = now;
        return cachedInfo;
      }

      function showRipple(x, y, color) {
        try {
          const dot = document.createElement('div');
          dot.style.position = 'fixed';
          dot.style.left = x + 'px';
          dot.style.top = y + 'px';
          dot.style.width = '8px';
          dot.style.height = '8px';
          dot.style.marginLeft = '-4px';
          dot.style.marginTop = '-4px';
          dot.style.borderRadius = '50%';
          dot.style.background = color || 'rgba(0, 255, 100, 0.95)';
          dot.style.border = '1px solid #ffffff';
          dot.style.zIndex = '2147483647';
          dot.style.pointerEvents = 'none';
          (document.body || document.documentElement).appendChild(dot);
          setTimeout(function() {
            if (dot.parentNode) dot.parentNode.removeChild(dot);
          }, 180);
        } catch (e) {}
      }

      function toViewportCoords(x, y, isTop) {
        if (!isTop || !window.visualViewport) return { x: x, y: y };
        const vv = window.visualViewport;
        const scale = vv.scale || 1;
        const ox = vv.offsetLeft || 0;
        const oy = vv.offsetTop || 0;
        if (Math.abs(scale - 1) <= 0.01 && Math.abs(ox) <= 0.5 && Math.abs(oy) <= 0.5) {
          return { x: x, y: y };
        }
        return { x: x / scale + ox, y: y / scale + oy };
      }

      function fireClick(rawX, rawY, isTop, debug, fullMode) {
        const pt = toViewportCoords(rawX, rawY, isTop);
        const vx = pt.x;
        const vy = pt.y;

        if (debug && isTop) showRipple(vx, vy, 'rgba(0, 255, 100, 0.95)');

        const el = document.elementFromPoint(vx, vy);
        if (!el) return 'NO_EL';

        if (el.tagName === 'IFRAME') {
          const info = getIframeInfo(el);
          const dx = vx - info.cx;
          const dy = vy - info.cy;
          const ix = info.hw + info.inv[0]*dx + info.inv[2]*dy;
          const iy = info.hh + info.inv[1]*dx + info.inv[3]*dy;
          el.contentWindow.postMessage({
            type: '__AUTO_CLICK_V11__',
            x: ix,
            y: iy,
            d: debug ? 1 : 0,
            f: fullMode ? 1 : 0
          }, '*');
          return debug ? ('IFRAME (' + Math.round(ix) + ',' + Math.round(iy) + ')') : 'OK';
        }

        if (debug && !isTop) showRipple(vx, vy, 'rgba(0, 200, 255, 0.95)');

        const pid = (window.__tapSeqV11 = (window.__tapSeqV11 % 9000) + 1);

        if (!fullMode) {
          el.dispatchEvent(new PointerEvent('pointerdown', {
            bubbles: true, cancelable: true, view: window,
            clientX: vx, clientY: vy, button: 0, buttons: 1,
            pointerId: pid, pointerType: 'touch', isPrimary: true
          }));
          setTimeout(function() {
            el.dispatchEvent(new PointerEvent('pointerup', {
              bubbles: true, cancelable: true, view: window,
              clientX: vx, clientY: vy, button: 0, buttons: 0,
              pointerId: pid, pointerType: 'touch', isPrimary: true
            }));
            el.dispatchEvent(new MouseEvent('click', {
              bubbles: true, cancelable: true, view: window,
              clientX: vx, clientY: vy, button: 0, buttons: 0
            }));
          }, 35);
          return debug ? ('LITE:' + el.tagName) : 'OK';
        }

        el.dispatchEvent(new PointerEvent('pointerdown', {
          bubbles: true, cancelable: true, view: window,
          clientX: vx, clientY: vy, button: 0, buttons: 1,
          pointerId: pid, pointerType: 'touch', isPrimary: true
        }));
        el.dispatchEvent(new MouseEvent('mousedown', {
          bubbles: true, cancelable: true, view: window,
          clientX: vx, clientY: vy, button: 0, buttons: 1
        }));
        let touchObj = null;
        try {
          touchObj = new Touch({
            identifier: pid, target: el, clientX: vx, clientY: vy,
            pageX: vx + window.scrollX, pageY: vy + window.scrollY
          });
          el.dispatchEvent(new TouchEvent('touchstart', {
            bubbles: true, cancelable: true,
            touches: [touchObj], targetTouches: [touchObj], changedTouches: [touchObj]
          }));
        } catch (e) {}

        setTimeout(function() {
          if (touchObj) {
            try {
              el.dispatchEvent(new TouchEvent('touchend', {
                bubbles: true, cancelable: true,
                touches: [], targetTouches: [], changedTouches: [touchObj]
              }));
            } catch (e) {}
          }
          el.dispatchEvent(new PointerEvent('pointerup', {
            bubbles: true, cancelable: true, view: window,
            clientX: vx, clientY: vy, button: 0, buttons: 0,
            pointerId: pid, pointerType: 'touch', isPrimary: true
          }));
          el.dispatchEvent(new MouseEvent('mouseup', {
            bubbles: true, cancelable: true, view: window,
            clientX: vx, clientY: vy, button: 0, buttons: 0
          }));
          el.dispatchEvent(new MouseEvent('click', {
            bubbles: true, cancelable: true, view: window,
            clientX: vx, clientY: vy, button: 0, buttons: 0
          }));
        }, 35);
        return debug ? ('FULL:' + el.tagName) : 'OK';
      }

      window.__triggerAutoClick = function(x, y, debug, fullMode) {
        return fireClick(x, y, true, !!debug, !!fullMode);
      };

      window.addEventListener('message', function(e) {
        if (e.data && e.data.type === '__AUTO_CLICK_V11__') {
          fireClick(e.data.x, e.data.y, false, e.data.d === 1, e.data.f === 1);
        }
      });
      return 'OK';
    })();
    """

    init() {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true

        let script = WKUserScript(source: AutoClickEngine.injectedJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(script)

        self.webView = WKWebView(frame: .zero, configuration: config)
        self.webView.scrollView.contentInsetAdjustmentBehavior = .never
        self.webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/120.0.6099.119 Mobile/15E148 Safari/604.1"

        if let rawMode = UserDefaults.standard.string(forKey: tapModeKey),
           let mode = TapEngineMode(rawValue: rawMode) {
            self.tapMode = mode
        }

        loadSlots()
        loadCurrentState()
        loadURL(urlText)
    }

    func saveTapMode() {
        UserDefaults.standard.set(tapMode.rawValue, forKey: tapModeKey)
    }

    func clearWebCacheKeepLogin() {
        let cacheTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache
        ]
        WKWebsiteDataStore.default().removeData(ofTypes: cacheTypes, modifiedSince: .distantPast) { [weak self] in
            DispatchQueue.main.async {
                self?.showToast("Đã dọn cache (vẫn giữ đăng nhập)")
            }
        }
    }

    func loadURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let formatted = trimmed.hasPrefix("http") ? trimmed : "https://\(trimmed)"
        urlText = formatted
        if let url = URL(string: formatted) {
            webView.load(URLRequest(url: url))
        }
        saveCurrentState()
    }

    func click(at point: CGPoint) {
        let tx = point.x + CGFloat(offsetX)
        let ty = point.y + CGFloat(offsetY)
        let sx = String(format: "%.2f", tx)
        let sy = String(format: "%.2f", ty)
        let dbg = showTapDebug ? "1" : "0"
        let full = tapMode == .full ? "1" : "0"
        let js = "window.__triggerAutoClick&&window.__triggerAutoClick(\(sx),\(sy),\(dbg),\(full))"
        if showTapDebug {
            webView.evaluateJavaScript(js) { [weak self] result, error in
                guard let self = self, self.showTapDebug else { return }
                DispatchQueue.main.async {
                    if let err = error {
                        self.lastHitInfo = "ERR: \(err.localizedDescription)"
                    } else if let str = result as? String {
                        self.lastHitInfo = str
                    }
                }
            }
        } else {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func addPoint() {
        let nextNum = points.count + 1
        let newY = min(560.0, 220.0 + Double(nextNum * 32))
        let newX = min(320.0, 150.0 + Double((nextNum % 4) * 24))
        let defaultDelay = points.last?.delayMs ?? 500
        points.append(ClickPoint(number: nextNum, x: newX, y: newY, delayMs: defaultDelay))
        saveCurrentState()
    }

    func removeLastPoint() {
        guard points.count > 1 else { return }
        points.removeLast()
        renumberPoints()
        saveCurrentState()
    }

    func removePoint(id: UUID) {
        guard points.count > 1 else { return }
        points.removeAll { $0.id == id }
        renumberPoints()
        saveCurrentState()
    }

    private func renumberPoints() {
        for i in points.indices {
            points[i].number = i + 1
        }
    }

    func toggleAutoClick() {
        if isRunning {
            stopAutoClick()
        } else {
            startAutoClick()
        }
    }

    func startAutoClick() {
        guard !points.isEmpty else { return }
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        currentIndex = 0
        internalClicksDone = 0
        totalClicksDone = 0
        nextFireTime = .now()

        if stopMode == .timer {
            let totalSec = max(1, timerMinutes * 60 + timerSeconds)
            remainingSeconds = totalSec
            endTime = Date().addingTimeInterval(TimeInterval(totalSec))
            countdownTimer?.invalidate()
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self = self, self.isRunning, let end = self.endTime else { return }
                let left = max(0, Int(ceil(end.timeIntervalSinceNow)))
                self.remainingSeconds = left
                if left <= 0 {
                    self.stopAutoClick()
                }
            }
        } else {
            endTime = nil
            remainingSeconds = 0
        }

        scheduleNextClick()
    }

    func stopAutoClick() {
        isRunning = false
        totalClicksDone = internalClicksDone
        UIApplication.shared.isIdleTimerDisabled = false
        pendingWork?.cancel()
        pendingWork = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        endTime = nil
    }

    private func scheduleNextClick() {
        guard isRunning, !points.isEmpty else { return }
        let idx = currentIndex % points.count
        let delaySec = max(0.06, points[idx].delayMs / 1000.0)

        let now = DispatchTime.now()
        let target = nextFireTime + delaySec
        nextFireTime = target > now ? target : now

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard self.isRunning, !self.points.isEmpty else { return }
                let targetIdx = self.currentIndex % self.points.count
                let pt = self.points[targetIdx]

                self.click(at: pt.position)
                self.internalClicksDone += 1
                self.currentIndex += 1

                if self.stopMode == .clickCount {
                    self.totalClicksDone = self.internalClicksDone
                    if self.internalClicksDone >= max(1, self.maxClicks) {
                        self.stopAutoClick()
                        self.showToast("Đã bấm đủ \(self.internalClicksDone) lần")
                        return
                    }
                } else if self.stopMode == .timer, let end = self.endTime, Date() >= end {
                    self.stopAutoClick()
                    self.showToast("Đã hết giờ hẹn")
                    return
                }

                self.scheduleNextClick()
            }
        }
        pendingWork = work
        clickQueue.asyncAfter(deadline: nextFireTime, execute: work)
    }

    func showToast(_ text: String) {
        lastToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            if self?.lastToast == text {
                self?.lastToast = nil
            }
        }
    }

    func saveToSlot(index: Int) {
        guard slots.indices.contains(index) else { return }
        slots[index].urlText = urlText
        slots[index].points = points
        slots[index].stopMode = stopMode
        slots[index].maxClicks = maxClicks
        slots[index].timerMinutes = timerMinutes
        slots[index].timerSeconds = timerSeconds
        slots[index].offsetX = offsetX
        slots[index].offsetY = offsetY
        persistSlots()
        saveCurrentState()
        showToast("Đã lưu vào \(slots[index].name)")
    }

    func loadFromSlot(index: Int) {
        guard slots.indices.contains(index) else { return }
        let preset = slots[index]
        guard !preset.points.isEmpty else {
            showToast("\(preset.name) đang trống")
            return
        }
        stopAutoClick()
        points = preset.points
        stopMode = preset.stopMode
        maxClicks = preset.maxClicks
        timerMinutes = preset.timerMinutes
        timerSeconds = preset.timerSeconds
        offsetX = preset.offsetX ?? 0
        offsetY = preset.offsetY ?? 0
        if !preset.urlText.isEmpty && preset.urlText != urlText {
            loadURL(preset.urlText)
        }
        saveCurrentState()
        showToast("Đã tải \(preset.name)")
    }

    func persistSlots() {
        if let data = try? JSONEncoder().encode(slots) {
            UserDefaults.standard.set(data, forKey: slotsKey)
        }
    }

    private func loadSlots() {
        if let data = UserDefaults.standard.data(forKey: slotsKey),
           let decoded = try? JSONDecoder().decode([SavedPreset].self, from: data),
           decoded.count == 5 {
            slots = decoded
        } else {
            slots = (1...5).map { i in
                SavedPreset(
                    id: i,
                    name: "Bản \(i)",
