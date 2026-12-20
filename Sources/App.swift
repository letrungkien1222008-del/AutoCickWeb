import SwiftUI
import WebKit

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
}

final class AutoClickEngine: ObservableObject {
    @Published var urlText: String = "https://www.facebook.com"
    @Published var points: [ClickPoint] = [
        ClickPoint(number: 1, x: 180, y: 320, delayMs: 500)
    ]
    @Published var isRunning: Bool = false
    @Published var hideTargets: Bool = false
    @Published var showTapDebug: Bool = true
    @Published var barCollapsed: Bool = false
    @Published var barPosition: CGPoint = CGPoint(x: 42, y: 260)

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

    private var currentIndex: Int = 0
    private var pendingWork: DispatchWorkItem?
    private var countdownTimer: Timer?
    private var endTime: Date?

    private let slotsKey = "AutoClickWeb.SavedSlots.v4"
    private let currentStateKey = "AutoClickWeb.CurrentState.v4"

    static let injectedJS = """
    (function() {
      if (window.__autoClickReadyV4) return 'ALREADY';
      window.__autoClickReadyV4 = true;

      function showRipple(x, y, color) {
        try {
          const dot = document.createElement('div');
          dot.style.position = 'fixed';
          dot.style.left = x + 'px';
          dot.style.top = y + 'px';
          dot.style.width = '18px';
          dot.style.height = '18px';
          dot.style.marginLeft = '-9px';
          dot.style.marginTop = '-9px';
          dot.style.borderRadius = '50%';
          dot.style.background = color || 'rgba(0, 255, 100, 0.85)';
          dot.style.border = '2px solid #ffffff';
          dot.style.boxShadow = '0 0 10px rgba(0,255,100,0.95)';
          dot.style.zIndex = '2147483647';
          dot.style.pointerEvents = 'none';
          dot.style.transition = 'opacity 0.25s ease-out, transform 0.25s ease-out';
          (document.body || document.documentElement).appendChild(dot);
          requestAnimationFrame(function() {
            dot.style.opacity = '0';
            dot.style.transform = 'scale(1.6)';
          });
          setTimeout(function() {
            if (dot.parentNode) dot.parentNode.removeChild(dot);
          }, 280);
        } catch (e) {}
      }

      function toViewportCoords(x, y, isTop) {
        if (!isTop || !window.visualViewport) return { x: x, y: y };
        const vv = window.visualViewport;
        const scale = vv.scale || 1;
        return {
          x: x / scale + (vv.offsetLeft || 0),
          y: y / scale + (vv.offsetTop || 0)
        };
      }

      function fireClick(rawX, rawY, isTop, debug) {
        const pt = toViewportCoords(rawX, rawY, isTop);
        const vx = pt.x;
        const vy = pt.y;

        if (debug && isTop) showRipple(vx, vy, 'rgba(0, 255, 100, 0.9)');

        const el = document.elementFromPoint(vx, vy);
        if (!el) return 'NO_EL';

        if (el.tagName === 'IFRAME') {
          const rect = el.getBoundingClientRect();
          const innerW = el.clientWidth || rect.width;
          const innerH = el.clientHeight || rect.height;
          const sx = rect.width > 0 ? innerW / rect.width : 1;
          const sy = rect.height > 0 ? innerH / rect.height : 1;
          const ix = (vx - rect.left - (el.clientLeft || 0)) * sx;
          const iy = (vy - rect.top - (el.clientTop || 0)) * sy;
          try {
            el.contentWindow.postMessage({
              type: '__AUTO_CLICK_V4__',
              x: ix,
              y: iy,
              debug: !!debug
            }, '*');
          } catch (e) {}
          return 'IFRAME (' + Math.round(ix) + ',' + Math.round(iy) + ')';
        }

        if (debug && !isTop) showRipple(vx, vy, 'rgba(0, 200, 255, 0.9)');

        const pageX = vx + window.scrollX;
        const pageY = vy + window.scrollY;
        const screenX = vx + (window.screenX || 0);
        const screenY = vy + (window.screenY || 0);
        const opts = {
          bubbles: true,
          cancelable: true,
          view: window,
          clientX: vx,
          clientY: vy,
          screenX: screenX,
          screenY: screenY,
          button: 0,
          buttons: 1
        };

        try {
          el.dispatchEvent(new PointerEvent('pointerdown', Object.assign({}, opts, {
            pointerId: 1,
            pointerType: 'touch',
            isPrimary: true
          })));
        } catch (e) {}

        el.dispatchEvent(new MouseEvent('mousedown', opts));

        try {
          const t = new Touch({
            identifier: Date.now() % 100000,
            target: el,
            clientX: vx,
            clientY: vy,
            pageX: pageX,
            pageY: pageY,
            screenX: screenX,
            screenY: screenY
          });
          el.dispatchEvent(new TouchEvent('touchstart', {
            bubbles: true,
            cancelable: true,
            touches: [t],
            targetTouches: [t],
            changedTouches: [t]
          }));
          el.dispatchEvent(new TouchEvent('touchend', {
            bubbles: true,
            cancelable: true,
            touches: [],
            targetTouches: [],
            changedTouches: [t]
          }));
        } catch (e) {}

        try {
          el.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, opts, {
            pointerId: 1,
            pointerType: 'touch',
            isPrimary: true,
            buttons: 0
          })));
        } catch (e) {}

        el.dispatchEvent(new MouseEvent('mouseup', Object.assign({}, opts, { buttons: 0 })));
        el.dispatchEvent(new MouseEvent('click', Object.assign({}, opts, { buttons: 0 })));
        return 'HIT:' + el.tagName + ' (' + Math.round(vx) + ',' + Math.round(vy) + ')';
      }

      window.__triggerAutoClick = function(x, y, debug) {
        return fireClick(x, y, true, debug);
      };

      window.addEventListener('message', function(e) {
        if (e.data && e.data.type === '__AUTO_CLICK_V4__') {
          fireClick(e.data.x, e.data.y, false, e.data.debug);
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

        loadSlots()
        loadCurrentState()
        loadURL(urlText)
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
        let sx = String(format: "%.2f", point.x)
        let sy = String(format: "%.2f", point.y)
        let dbg = showTapDebug ? "true" : "false"
        let js = """
        (function() {
          if (!window.__triggerAutoClick) {
            \(AutoClickEngine.injectedJS)
          }
          return window.__triggerAutoClick ? window.__triggerAutoClick(\(sx), \(sy), \(dbg)) : 'NO_FN';
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] result, error in
            DispatchQueue.main.async {
                if let err = error {
                    self?.lastHitInfo = "ERR: \(err.localizedDescription)"
                } else if let str = result as? String {
                    self?.lastHitInfo = str
                } else {
                    self?.lastHitInfo = "NIL"
                }
            }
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
        currentIndex = 0
        totalClicksDone = 0

        if stopMode == .timer {
            let totalSec = max(1, timerMinutes * 60 + timerSeconds)
            remainingSeconds = totalSec
            endTime = Date().addingTimeInterval(TimeInterval(totalSec))
            countdownTimer?.invalidate()
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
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
        pendingWork?.cancel()
        pendingWork = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        endTime = nil
    }

    private func scheduleNextClick() {
        guard isRunning, !points.isEmpty else { return }
        let idx = currentIndex % points.count
        let delaySec = max(0.02, points[idx].delayMs / 1000.0)

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isRunning, !self.points.isEmpty else { return }
            let targetIdx = self.currentIndex % self.points.count
            let pt = self.points[targetIdx]

            self.click(at: pt.position)
            self.totalClicksDone += 1
            self.currentIndex += 1

            if self.stopMode == .clickCount && self.totalClicksDone >= max(1, self.maxClicks) {
                self.stopAutoClick()
                self.showToast("Đã bấm đủ \(self.totalClicksDone) lần")
                return
            }
            if self.stopMode == .timer, let end = self.endTime, Date() >= end {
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
                    timerSeconds: 0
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
            timerSeconds: timerSeconds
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
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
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
                                        let nx = min(max(24, start.x + value.translation.width), geo.size.width - 24)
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
        .sheet(isPresented: $showSettings) {
            SettingsSheet(engine: engine)
        }
    }

    @ViewBuilder
    private func floatingControlBar(in size: CGSize) -> some View {
        if engine.barCollapsed {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    engine.barCollapsed = false
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(engine.isRunning ? Color.green : Color.blue)
                        .frame(width: 42, height: 42)
                    Image(systemName: engine.isRunning ? "pause.fill" : "slider.horizontal.3")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                }
                .shadow(radius: 4)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "line.3.horizontal")
                    .font(.caption.bold())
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
                    } else {
                        Text("\(engine.totalClicksDone)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.green)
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

                Button { showSettings = true } label: {
                    Image(systemName: "gearshape.fill")
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        engine.barCollapsed = true
                    }
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .font(.title3)
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.primary.opacity(0.15), lineWidth: 1)
            )
            .shadow(radius: 5)
        }
    }
}

struct TargetMarkerView: View {
    let number: Int
    let isRunning: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.blue.opacity(isRunning ? 0.08 : 0.18))
                .frame(width: 48, height: 48)
            Circle()
                .stroke(Color.blue.opacity(isRunning ? 0.45 : 0.9), lineWidth: 1.5)
                .frame(width: 48, height: 48)

            Rectangle()
                .fill(Color.white.opacity(0.85))
                .frame(width: 18, height: 1)
            Rectangle()
                .fill(Color.white.opacity(0.85))
                .frame(width: 1, height: 18)

            Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
                .overlay(
                    Circle().stroke(Color.white, lineWidth: 1)
                )

            Text("\(number)")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.blue)
                .clipShape(Capsule())
                .offset(x: 20, y: -20)
        }
        .frame(width: 48, height: 48)
        .contentShape(Circle())
    }
}

struct SettingsSheet: View {
    @ObservedObject var engine: AutoClickEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Hiển thị kiểm tra") {
                    Toggle("Hiện chấm xanh & dòng báo vị trí bấm", isOn: $engine.showTapDebug)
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

                Section("Độ trễ riêng từng điểm (sau điểm trước)") {
                    ForEach($engine.points) { $pt in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Điểm \(pt.number)")
                                    .font(.headline)
                                Spacer()
                                Text("Tâm: (\(Int(pt.x)), \(Int(pt.y)))")
                                    .font(.caption)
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

                            HStack(spacing: 8) {
                                Button("−50") {
                                    pt.delayMs = max(20, pt.delayMs - 50)
                                    engine.saveCurrentState()
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)

                                TextField("500", value: $pt.delayMs, format: .number)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.center)
                                Text("ms")
                                    .font(.subheadline)

                                Button("+50") {
                                    pt.delayMs = min(60000, pt.delayMs + 50)
                                    engine.saveCurrentState()
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)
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
