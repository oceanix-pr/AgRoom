import AppKit

/// Only this inert window may receive native input from the acceptance host.
@main
@MainActor
enum DesktopFixture {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = Target()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class Target: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var count = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screens = NSScreen.screens
        let index = CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 0
        guard screens.indices.contains(index) else { exit(64) }
        let bounds = screens[index].visibleFrame
        let size = CGSize(width: 440, height: 240)
        let frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                           width: size.width, height: size.height)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Desktop coordinate fixture"
        let button = NSButton(title: "Count 0", target: self, action: #selector(increment(_:)))
        button.frame = CGRect(x: 95, y: 85, width: 250, height: 60)
        button.setAccessibilityIdentifier("count")
        window.contentView?.addSubview(button)
        let field = NSTextField(string: "before")
        field.setAccessibilityIdentifier("background-field")
        field.frame = CGRect(x: 95, y: 30, width: 250, height: 26)
        window.contentView?.addSubview(field)
        self.window = window
        if CommandLine.arguments.contains("--background") {
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }
    @objc private func increment(_ sender: NSButton) {
        count += 1
        sender.title = "Count \(count)"
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
