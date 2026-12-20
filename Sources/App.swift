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
    @Published var adBlockEnabled: Bool = true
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

    private var internalClicksDone: Int = 0
    private var currentIndex: Int = 0
    private var pendingWork: DispatchWorkItem?
    private var countdownTimer: Timer?
    private var endTime: Date?
    private var compiledRuleList: WKContentRuleList?

    private let slotsKey = "AutoClickWeb.SavedSlots.v7"
    private let currentStateKey = "AutoClickWeb.CurrentState.v7"
    private let adBlockKey = "AutoClickWeb.AdBlockEnabled.v7"
    private let tapModeKey = "AutoClickWeb.TapMode.v10"

    static let adBlockRulesJSON = """
    [
      {"trigger":{"url-filter":".*doubleclick\\\\.net.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*googlesyndication\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*google-analytics\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*googletagmanager\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*adservice\\\\.google\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*scorecardresearch\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*taboola\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*outbrain\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*criteo\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*pubmatic\\\\.com.*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*rubiconproject\\\\.com.*"},"action":{"type":"block"}}
    ]
    """

    static let injectedJS = """
    (function() {
      if (window.__autoClickReadyV10) return 'ALREADY';
      window.__autoClickReadyV10 = true;
      window.__tapSeqV10 = 1;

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
            type: '__AUTO_CLICK_V10__',
            x: ix,
            y: iy,
            d: debug ? 1 : 0,
            f: fullMode ? 1 : 0
          }, '*');
          return debug ? ('IFRAME (' + Math.round(ix) + ',' + Math.round(iy) + ')') : 'OK';
        }

        if (debug && !isTop) showRipple(vx, vy, 'rgba(0, 200, 255, 0.95)');

        const pid = (window.__tapSeqV10 = (window.__tapSeqV10 % 9000) + 1);

        if (!fullMode) {
          // Chế độ Siêu nhẹ: chỉ bắn 3 sự kiện gọn nhất, không Object.assign / new Touch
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

        // Chế độ Tương thích tối đa (có đủ Mouse + Touch)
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
        if (e.data && e.data.type === '__AUTO_CLICK_V10__') {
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

        if UserDefaults.standard.object(forKey: adBlockKey) != nil {
            self.adBlockEnabled = UserDefaults.standard.bool(forKey: adBlockKey)
        }
        if let rawMode = UserDefaults.standard.string(forKey: tapModeKey),
           let mode = TapEngineMode(rawValue: rawMode) {
            self.tapMode = mode
        }

        loadSlots()
        loadCurrentState()
        setupContentBlocker()
        loadURL(urlText)
    }

    func saveTapMode() {
        UserDefaults.standard.set(tapMode.rawValue, forKey: tapModeKey)
    }

    func setupContentBlocker() {
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "AutoClickTrackerBlock",
            encodedContentRuleList: AutoClickEngine.adBlockRulesJSON
        ) { [weak self] ruleList, _ in
            guard let self = self, let list = ruleList else { return }
            DispatchQueue.main.async {
                self.compiledRuleList = list
                self.applyAdBlockSetting()
            }
        }
    }

    func applyAdBlockSetting() {
        UserDefaults.standard.set(adBlockEnabled, forKey: adBlockKey)
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if adBlockEnabled, let list = compiledRuleList {
            controller.add(list)
        }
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

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isRunning, !self.points.isEmpty else { return }
            let targetIdx = self.currentIndex % self.points.count
            let pt = self.points[targetIdx]

            self.click(at: pt.position)
            self.internalClicksDone += 1
            self.currentIndex += 1

            // Ở chế độ Vô hạn: KHÔNG vẽ lại SwiftUI trong lúc chạy để chống khựng tuyệt đối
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
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: work)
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
                    urlText: "https://www.facebook.com",
                    points: [],
                    stopMode: .infinite,
                    maxClicks: 100,
                    timerMinutes: 5,
                    timerSeconds: 0,
                    offsetX: 0,
                    offsetY: 0
                )
            }
        }
    }

    func saveCurrentState() {
        let current = SavedPreset(
            id: 0,
            name: "Current",
            urlText: urlText,
            points: points,
            stopMode: stopMode,
            maxClicks: maxClicks,
            timerMinutes: timerMinutes,
            timerSeconds: timerSeconds,
            offsetX: offsetX,
            offsetY: offsetY
        )
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: currentStateKey)
        }
    }

    private func loadCurrentState() {
        if let data = UserDefaults.standard.data(forKey: currentStateKey),
           let decoded = try? JSONDecoder().decode(SavedPreset.self, from: data),
           !decoded.points.isEmpty {
            urlText = decoded.urlText
            points = decoded.points
            stopMode = decoded.stopMode
            maxClicks = decoded.maxClicks
            timerMinutes = decoded.timerMinutes
            timerSeconds = decoded.timerSeconds
            offsetX = decoded.offsetX ?? 0
            offsetY = decoded.offsetY ?? 0
        }
    }

    func formattedTime(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%02d:%02d", m, s)
    }
}

struct ContentView: View {
    @StateObject private var engine = AutoClickEngine()
    @State private var showSettings = false
    @State private var dragBarStart: CGPoint? = nil
    @State private var draggingPointID: UUID? = nil
    @State private var dragPointStart: CGPoint? = nil

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button { engine.webView.goBack() } label: {
                        Image(systemName: "chevron.left")
                    }
                    Button { engine.webView.goForward() } label: {
                        Image(systemName: "chevron.right")
                    }
                    TextField("Nhập URL...", text: $engine.urlText)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { engine.loadURL(engine.urlText) }
                    Button { engine.webView.reload() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(.systemGray6))

                if engine.showTapDebug && !engine.lastHitInfo.isEmpty {
                    Text(engine.lastHitInfo)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.8))
                }

                GeometryReader { geo in
                    ZStack {
                        WebViewContainer(webView: engine.webView)
                            .frame(width: geo.size.width, height: geo.size.height)

                        if !engine.hideTargets {
                            ForEach($engine.points) { $pt in
                                TargetMarkerView(
                                    number: pt.number,
                                    isRunning: engine.isRunning
                                )
                                .position(x: pt.x, y: pt.y)
                                .allowsHitTesting(!engine.isRunning)
                                .gesture(
                                    DragGesture(minimumDistance: 0, coordinateSpace: .named("webArea"))
                                        .onChanged { value in
                                            if draggingPointID != pt.id {
                                                draggingPointID = pt.id
                                                dragPointStart = CGPoint(x: pt.x, y: pt.y)
                                            }
                                            if let start = dragPointStart {
                                                let nx = min(max(0, start.x + value.translation.width), geo.size.width)
                                                let ny = min(max(0, start.y + value.translation.height), geo.size.height)
                                                pt.x = Double(nx)
                                                pt.y = Double(ny)
                                            }
                                        }
                                        .onEnded { _ in
                                            draggingPointID = nil
                                            dragPointStart = nil
                                            engine.saveCurrentState()
                                        }
                                )
                            }
                        }

                        if let toast = engine.lastToast {
                            VStack {
                                Text(toast)
                                    .font(.footnote.bold())
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Color.black.opacity(0.75))
                                    .clipShape(Capsule())
                                    .padding(.top, 12)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                        }

                        floatingControlBar(in: geo.size)
                            .position(engine.barPosition)
                            .gesture(
                                DragGesture(coordinateSpace: .named("webArea"))
                                    .onChanged { value in
                                        if dragBarStart == nil {
                                            dragBarStart = engine.barPosition
                                        }
                                        if let start = dragBarStart {
                                            let nx = min(max(22, start.x + value.translation.width), geo.size.width - 22)
                                            let ny = min(max(36, start.y + value.translation.height), geo.size.height - 36)
                                            engine.barPosition = CGPoint(x: nx, y: ny)
                                        }
                                    }
                                    .onEnded { _ in
                                        dragBarStart = nil
                                    }
                            )
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .coordinateSpace(name: "webArea")
                    .clipped()
                }
            }

            if engine.isScreenDimmed {
                Color.black.opacity(0.95)
                    .ignoresSafeArea()
                    .overlay(
                        VStack(spacing: 10) {
                            Image(systemName: "moon.zzz.fill")
                                .font(.title2)
                                .foregroundColor(.white.opacity(0.35))
                            if engine.isRunning {
                                Text("Đang chạy auto click")
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.45))
                            } else {
                                Text("Đang tạm dừng")
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.35))
                            }
                            Text("Chạm đúp để mở sáng")
                                .font(.caption2)
                                .foregroundColor(.white.opacity(0.28))
                        }
                    )
                    .onTapGesture(count: 2) {
                        engine.isScreenDimmed = false
                    }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(engine: engine)
        }
    }

    @ViewBuilder
    private func floatingControlBar(in size: CGSize) -> some View {
        if engine.barCollapsed {
            Button {
                engine.barCollapsed = false
            } label: {
                ZStack {
                    Circle()
                        .fill(engine.isRunning ? Color.green : Color.blue)
                        .frame(width: 38, height: 38)
                    Image(systemName: engine.isRunning ? "pause.fill" : "slider.horizontal.3")
                        .font(.footnote.bold())
                        .foregroundColor(.white)
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "line.3.horizontal")
                    .font(.caption2.bold())
                    .foregroundColor(.secondary)
                    .padding(.top, 2)

                Button { engine.toggleAutoClick() } label: {
                    Image(systemName: engine.isRunning ? "pause.fill" : "play.fill")
                        .foregroundColor(engine.isRunning ? .orange : .green)
                }

                if engine.isRunning {
                    if engine.stopMode == .timer {
                        Text(engine.formattedTime(engine.remainingSeconds))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.orange)
                    } else if engine.stopMode == .clickCount {
                        Text("\(engine.totalClicksDone)/\(engine.maxClicks)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                }

                Button { engine.addPoint() } label: {
                    Image(systemName: "plus")
                }
                Button { engine.removeLastPoint() } label: {
                    Image(systemName: "minus")
                }

                Button {
                    engine.hideTargets.toggle()
                } label: {
                    Image(systemName: engine.hideTargets ? "eye.slash.fill" : "eye")
                        .foregroundColor(engine.hideTargets ? .purple : .primary)
                }

                Button {
                    engine.isScreenDimmed = true
                } label: {
                    Image(systemName: "moon.fill")
                        .foregroundColor(.indigo)
                }

                Button { showSettings = true } label: {
                    Image(systemName: "gearshape.fill")
                }

                Button {
                    engine.barCollapsed = true
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .font(.headline)
            .padding(.vertical, 9)
            .padding(.horizontal, 9)
            .background(Color(.systemBackground).opacity(0.88))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.primary.opacity(0.2), lineWidth: 1)
            )
        }
    }
}

struct TargetMarkerView: View {
    let number: Int
    let isRunning: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.blue.opacity(isRunning ? 0.04 : 0.10))
                .frame(width: 32, height: 32)
            Circle()
                .stroke(Color.blue.opacity(isRunning ? 0.4 : 0.85), lineWidth: 1)
                .frame(width: 32, height: 32)

            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 6, height: 0.8).offset(x: -7)
            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 6, height: 0.8).offset(x: 7)
            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 0.8, height: 6).offset(y: -7)
            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 0.8, height: 6).offset(y: 7)

            Circle()
                .fill(Color.red)
                .frame(width: 3, height: 3)

            Text("\(number)")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.blue)
                .clipShape(Capsule())
                .offset(x: 16, y: -16)
        }
        .frame(width: 32, height: 32)
        .contentShape(Circle())
    }
}

struct SettingsSheet: View {
    @ObservedObject var engine: AutoClickEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Tối ưu máy & mạng (không chạy ngầm)") {
                    Picker("Chế độ chạm", selection: $engine.tapMode) {
                        ForEach(TapEngineMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: engine.tapMode) { _ in
                        engine.saveTapMode()
                    }

                    Toggle("Chặn quảng cáo & tracking web", isOn: $engine.adBlockEnabled)
                        .onChange(of: engine.adBlockEnabled) { _ in
                            engine.applyAdBlockSetting()
                        }

                    Button {
                        engine.clearWebCacheKeepLogin()
                        dismiss()
                    } label: {
                        Label("Dọn bộ nhớ đệm web (giữ đăng nhập)", systemImage: "sparkles")
                    }

                    Button {
                        dismiss()
                        engine.isScreenDimmed = true
                    } label: {
                        Label("Bật màn hình tối treo game", systemImage: "moon.fill")
                    }
                }

                Section("Hiển thị & Bù lệch tinh (pixel)") {
                    Toggle("Hiện chấm xanh & dòng báo vị trí bấm", isOn: $engine.showTapDebug)

                    HStack {
                        Text("Bù ngang X: \(Int(engine.offsetX)) px")
                            .font(.subheadline)
                        Spacer()
                        Button("−1") { engine.offsetX = max(-20, engine.offsetX - 1); engine.saveCurrentState() }
                            .buttonStyle(.bordered).font(.caption)
                        Button("0") { engine.offsetX = 0; engine.saveCurrentState() }
                            .buttonStyle(.bordered).font(.caption)
                        Button("+1") { engine.offsetX = min(20, engine.offsetX + 1); engine.saveCurrentState() }
                            .buttonStyle(.bordered).font(.caption)
                    }

                    HStack {
                        Text("Bù dọc Y: \(Int(engine.offsetY)) px")
                            .font(.subheadline)
                        Spacer()
                        Button("−1") { engine.offsetY = max(-20, engine.offsetY - 1); engine.saveCurrentState() }
                            .buttonStyle(.bordered).font(.caption)
                        Button("0") { engine.offsetY = 0; engine.saveCurrentState() }
                            .buttonStyle(.bordered).font(.caption)
                        Button("+1") { engine.offsetY = min(20, engine.offsetY + 1); engine.saveCurrentState() }
                            .buttonStyle(.bordered).font(.caption)
                    }
                }

                Section("Chế độ chạy & Dừng") {
                    Picker("Chế độ", selection: $engine.stopMode) {
                        ForEach(StopMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if engine.stopMode == .clickCount {
                        HStack {
                            Text("Tổng số lần bấm")
                            Spacer()
                            TextField("100", value: $engine.maxClicks, format: .number)
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .multilineTextAlignment(.trailing)
                        }
                    } else if engine.stopMode == .timer {
                        HStack {
                            Text("Thời gian chạy")
                            Spacer()
                            TextField("5", value: $engine.timerMinutes, format: .number)
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 55)
                                .multilineTextAlignment(.trailing)
                            Text("phút")
                            TextField("0", value: $engine.timerSeconds, format: .number)
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 55)
                                .multilineTextAlignment(.trailing)
                            Text("giây")
                        }
                    } else {
                        Text("Chạy liên tục cho đến khi bạn bấm nút Tạm dừng.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section("Từng điểm chạm & Độ trễ (sau điểm trước)") {
                    ForEach($engine.points) { $pt in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Điểm \(pt.number)")
                                    .font(.headline)
                                Spacer()
                                Text("(\(Int(pt.x)), \(Int(pt.y)))")
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                                if engine.points.count > 1 {
                                    Button(role: .destructive) {
                                        engine.removePoint(id: pt.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.footnote)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }

                            HStack(spacing: 6) {
                                Button("−50") {
                                    pt.delayMs = max(60, pt.delayMs - 50)
                                    engine.saveCurrentState()
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)

                                TextField("500", value: $pt.delayMs, format: .number)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.center)
                                Text("ms")
                                    .font(.caption)

                                Button("+50") {
                                    pt.delayMs = min(60000, pt.delayMs + 50)
                                    engine.saveCurrentState()
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            }

                            HStack(spacing: 6) {
                                Text("Nhích 1px:")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Button("←") { pt.x = max(0, pt.x - 1); engine.saveCurrentState() }
                                    .buttonStyle(.bordered).font(.caption)
                                Button("→") { pt.x += 1; engine.saveCurrentState() }
                                    .buttonStyle(.bordered).font(.caption)
                                Button("↑") { pt.y = max(0, pt.y - 1); engine.saveCurrentState() }
                                    .buttonStyle(.bordered).font(.caption)
                                Button("↓") { pt.y += 1; engine.saveCurrentState() }
                                    .buttonStyle(.bordered).font(.caption)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Button {
                        engine.addPoint()
                    } label: {
                        Label("Thêm điểm mới", systemImage: "plus.circle.fill")
                    }
                }

                Section("Lưu 5 bản vị trí điểm chạm") {
                    ForEach(engine.slots.indices, id: \.self) { idx in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                TextField("Tên bản", text: $engine.slots[idx].name)
                                    .font(.subheadline.bold())
                                    .onSubmit { engine.persistSlots() }
                                if engine.slots[idx].points.isEmpty {
                                    Text("Trống")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("\(engine.slots[idx].points.count) điểm • \(engine.slots[idx].stopMode.rawValue)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            Spacer()

                            Button("Lưu") {
                                engine.persistSlots()
                                engine.saveToSlot(index: idx)
                            }
                            .buttonStyle(.borderedProminent)
                            .font(.caption)

                            Button("Tải") {
                                engine.loadFromSlot(index: idx)
                                dismiss()
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            .disabled(engine.slots[idx].points.isEmpty)
                        }
                    }
                }
            }
            .navigationTitle("Cài đặt Auto Click")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") {
                        engine.saveCurrentState()
                        engine.persistSlots()
                        dismiss()
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
