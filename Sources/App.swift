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

struct ClickPoint: Identifiable {
    let id = UUID()
    var number: Int
    var position: CGPoint
}

struct ContentView: View {
    @StateObject private var webViewStore = WebViewStore()
    @State private var urlText = "https://www.facebook.com"
    @State private var points: [ClickPoint] = [
        ClickPoint(number: 1, position: CGPoint(x: 180, y: 320))
    ]
    @State private var isRunning = false
    @State private var intervalMs: Double = 500
    @State private var showSettings = false
    @State private var currentIndex = 0
    @State private var timer: Timer?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { webViewStore.webView.goBack() } label: {
                    Image(systemName: "chevron.left")
                }
                Button { webViewStore.webView.goForward() } label: {
                    Image(systemName: "chevron.right")
                }
                TextField("Nhập URL...", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { webViewStore.load(urlText) }
                Button { webViewStore.webView.reload() } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .padding(8)
            .background(Color(.systemGray6))

            ZStack(alignment: .leading) {
                WebViewContainer(store: webViewStore, initialURL: urlText)

                ForEach($points) { $pt in
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(isRunning ? 0.18 : 0.35))
                            .frame(width: 44, height: 44)
                        Circle()
                            .stroke(Color.blue, lineWidth: 2)
                            .frame(width: 44, height: 44)
                        Text("\(pt.number)")
                            .font(.headline.bold())
                            .foregroundColor(.white)
                    }
                    .position(pt.position)
                    .allowsHitTesting(!isRunning)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                pt.position = value.location
                            }
                    )
                }

                VStack(spacing: 16) {
                    Button { toggleAutoClick() } label: {
                        Image(systemName: isRunning ? "pause.fill" : "play.fill")
                            .foregroundColor(isRunning ? .orange : .green)
                    }
                    Button { addPoint() } label: {
                        Image(systemName: "plus")
                    }
                    Button { removeLastPoint() } label: {
                        Image(systemName: "minus")
                    }
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                }
                .font(.title3)
                .padding(.vertical, 12)
                .padding(.horizontal, 10)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                .shadow(radius: 4)
                .padding(.leading, 8)
            }
        }
        .sheet(isPresented: $showSettings) {
            VStack(spacing: 20) {
                Text("Cài đặt tốc độ bấm").font(.headline)
                Slider(value: $intervalMs, in: 50...3000, step: 50)
                Text("Chu kỳ: \(Int(intervalMs)) ms / lần")
                Button("Đóng") { showSettings = false }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
            .presentationDetents([.height(220)])
        }
    }

    private func addPoint() {
        let nextNum = points.count + 1
        points.append(ClickPoint(number: nextNum, position: CGPoint(x: 180, y: min(600, 260 + CGFloat(nextNum * 28)))))
    }

    private func removeLastPoint() {
        guard points.count > 1 else { return }
        points.removeLast()
    }

    private func toggleAutoClick() {
        if isRunning {
            timer?.invalidate()
            timer = nil
            isRunning = false
        } else {
            guard !points.isEmpty else { return }
            isRunning = true
            currentIndex = 0
            timer = Timer.scheduledTimer(withTimeInterval: intervalMs / 1000.0, repeats: true) { _ in
                guard !points.isEmpty else { return }
                let pt = points[currentIndex % points.count]
                webViewStore.click(at: pt.position)
                currentIndex += 1
            }
        }
    }
}

final class WebViewStore: ObservableObject {
    let webView: WKWebView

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
    }

    func load(_ urlString: String) {
        let formatted = urlString.hasPrefix("http") ? urlString : "https://\(urlString)"
        if let url = URL(string: formatted) {
            webView.load(URLRequest(url: url))
        }
    }

    func click(at point: CGPoint) {
        let js = "if (window.__triggerAutoClick) window.__triggerAutoClick(\(point.x), \(point.y));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }
}

struct WebViewContainer: UIViewRepresentable {
    let store: WebViewStore
    let initialURL: String

    func makeUIView(context: Context) -> WKWebView {
        store.load(initialURL)
        return store.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
