import SwiftUI
import WebKit
import AgRoomCore

// MARK: - Shared Browser Components (used by ChatBrowserPanel)

struct WebViewRepresentable: NSViewRepresentable {
    let tab: BrowserTabModel

    func makeNSView(context: Context) -> WKWebView {
        tab.webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct BrowserSleepAction: ViewModifier {
    @ObservedObject var service: BrowserService
    let tab: BrowserTabModel
    @State private var request: BrowserService.SleepRequest?

    func body(content: Content) -> some View {
        content.contextMenu {
            Button(L.string("browser.sleep")) { request = service.sleepRequest(for: tab) }
                .disabled(service.sleepRequest(for: tab) == nil)
        }
        .alert(L.string("browser.sleep"), isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
               presenting: request) { candidate in
            Button(L.string("browser.sleep"), role: .destructive) { service.sleep(candidate) }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { _ in Text(L.string("browser.sleep.warning")) }
    }
}

struct SleepingTabButtons: View {
    @ObservedObject var service: BrowserService

    var body: some View {
        ForEach(service.sleepingTabs) { tab in
            Button { service.wake(tab.id) } label: {
                Label(tab.title.isEmpty ? tab.url.host ?? tab.url.absoluteString : tab.title, systemImage: "moon.zzz")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .help(L.string("browser.wake"))
            .contextMenu {
                Button(L.string("browser.wake")) { service.wake(tab.id) }
                Button(L.string("common.close")) { service.closeSleepingTab(tab.id) }
            }
        }
    }
}
