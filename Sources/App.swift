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
    var delayMs: Double // Độ trễ sau điểm trước (trước khi bấm điểm này)

    var position: CGPoint {
        get { CGPoint(x: x, y: y) }
        set {
            x = Double(newValue.x)
            y = Double(newValue.y)
        }
    }
}

struct SavedPreset: Identifiable, Codable {
    var id: Int // 1...5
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

    let webView: WKWebView

    private var currentIndex: Int = 0
    private var pendingWork: DispatchWorkItem?
    private var countdownTimer: Timer?
    private var endTime: Date?

    private let slotsKey = "AutoClickWeb.SavedSlots.v2"
    private let currentStateKey = "AutoClickWeb.CurrentState.v2"

    init() {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true

        let js = """
        (function() {
          if (window.__autoClickReady) return;
          window.__autoClickReady = true;

          function fireClick(x, y) {
            const el = document.elementFromPoint(x, y);
            if (!el) return;
            if (el.tagName === 'IFRAME') {
              const rect = el.getBoundingClientRect();
              el.contentWindow.postMessage({
                type: '__AUTO_CLICK__',
                x: x - rect.left,
                y: y - rect.top
              }, '*');
              return;
            }
            const opts = { bubbles: true, cancelable: true, view: window, clientX: x, clientY: y, button: 0, buttons: 1 };
            try { el.dispatchEvent(new PointerEvent('pointerdown', Object.assign({}, opts, { pointerId: 1, pointerType: 'touch', isPrimary: true }))); } catch (e) {}
            el.dispatchEvent(new MouseEvent('mousedown', opts));
            try {
              const t = new Touch({ identifier: Date.now(), target: el, clientX: x, clientY: y, pageX: x + window.scrollX, pageY: y + window.scrollY });
              el.dispatchEvent(new TouchEvent('touchstart', { bubbles: true, cancelable: true, touches: [t], targetTouches: [t], changedTouches: [t] }));
              el.dispatchEvent(new TouchEvent('touchend', { bubbles: true, cancelable: true, touches: [], targetTouches: [], changedTouches: [t] }));
            } catch (e) {}
            try { el.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, opts, { pointerId: 1, pointerType: 'touch', isPrimary: true, buttons: 0 }))); } catch (e) {}
            el.dispatchEvent(new MouseEvent('mouseup', Object.assign({}, opts, { buttons: 0 })));
            el.dispatchEvent(new MouseEvent('click', Object.assign({}, opts, { buttons: 0 })));
          }

          window.__triggerAutoClick = fireClick;
          window.addEventListener('message', function(e) {
            if (e.data && e.data.type === '__AUTO_CLICK__') fireClick(e.data.x, e.data.y);
          });
        })();
        """
        let script = WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(script)

        self.webView = WKWebView(frame: .zero, configuration: config)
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
        let js = "if (window.__triggerAutoClick) window.__triggerAutoClick(\(sx), \(sy));"
        webView.evaluateJavaScript(js, completionHandler: nil)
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

    // MARK: - Lưu / Tải 5 bản cấu hình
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

    var body: some View {
        VStack(spacing: 0) {
            // Thanh địa chỉ web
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

            // Vùng Game + Điểm chạm + Thanh điều khiển nổi
            GeometryReader { geo in
                ZStack {
                    WebViewContainer(webView: engine.webView)

                    // Các điểm chạm có tâm chữ thập + chấm đỏ nhỏ chính xác
                    if !engine.hideTargets {
                        ForEach($engine.points) { $pt in
                            TargetMarkerView(
                                number: pt.number,
                                delayMs: pt.delayMs,
                                isRunning: engine.isRunning
                            )
                            .position(x: pt.x, y: pt.y)
                            .allowsHitTesting(!engine.isRunning)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        let nx = min(max(0, value.location.x), geo.size.width)
                                        let ny = min(max(0, value.location.y), geo.size.height)
                                        pt.x = Double(nx)
                                        pt.y = Double(ny)
                                    }
                                    .onEnded { _ in
                                        engine.saveCurrentState()
                                    }
                            )
                        }
                    }

                    // Thông báo ngắn (toast)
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

                    // Thanh điều khiển nổi (kéo thả + thu gọn được)
                    floatingControlBar(in: geo.size)
                        .position(engine.barPosition)
                        .gesture(
                            DragGesture()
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
                // Tay nắm kéo thanh điều khiển
                Image(systemName: "line.3.horizontal")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                    .padding(.top, 2)

                // Nút Play / Pause
                Button { engine.toggleAutoClick() } label: {
                    Image(systemName: engine.isRunning ? "pause.fill" : "play.fill")
                        .foregroundColor(engine.isRunning ? .orange : .green)
                }

                // Hiển thị đếm trực tiếp khi đang chạy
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

                // Thêm / Bớt điểm
                Button { engine.addPoint() } label: {
                    Image(systemName: "plus")
                }
                Button { engine.removeLastPoint() } label: {
                    Image(systemName: "minus")
                }

                // Ẩn / Hiện vòng tròn bấm (vẫn hoạt động)
                Button {
                    engine.hideTargets.toggle()
                } label: {
                    Image(systemName: engine.hideTargets ? "eye.slash.fill" : "eye")
                        .foregroundColor(engine.hideTargets ? .purple : .primary)
                }

                // Cài đặt
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape.fill")
                }

                // Thu gọn thanh điều khiển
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
    let delayMs: Double
    let isRunning: Bool

    var body: some View {
        ZStack {
            // Vòng tròn ngoài để dễ dùng ngón tay kéo thả
            Circle()
                .fill(Color.blue.opacity(isRunning ? 0.08 : 0.18))
                .frame(width: 48, height: 48)
            Circle()
                .stroke(Color.blue.opacity(isRunning ? 0.45 : 0.9), lineWidth: 1.5)
                .frame(width: 48, height: 48)

            // Đường chữ thập chỉ đúng tâm
            Rectangle()
                .fill(Color.white.opacity(0.85))
                .frame(width: 18, height: 1)
            Rectangle()
                .fill(Color.white.opacity(0.85))
                .frame(width: 1, height: 18)

            // Chấm nhỏ chính giữa — APP BẤM ĐÚNG VÀO TÂM CHẤM NÀY
            Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
                .overlay(
                    Circle().stroke(Color.white, lineWidth: 1)
                )

            // Số thứ tự lệch ở góc trên phải để không che chấm đỏ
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
    }
}

struct SettingsSheet: View {
    @ObservedObject var engine: AutoClickEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                // 1. Chế độ dừng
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

                // 2. Độ trễ riêng cho từng điểm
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

                // 3. Lưu / Tải 5 bản sao cấu hình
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
