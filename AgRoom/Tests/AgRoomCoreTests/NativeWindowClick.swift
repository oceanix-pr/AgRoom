import AppKit
import Carbon.HIToolbox
import Testing
import Vision
@testable import AgRoomUI
import AgRoomCore

/// AppKit has one key window, tracking loop and event queue per process. Hold this
/// lease across awaits in a host test. Other suites and independent work stay parallel.
struct AppKitHostTrait: TestTrait, SuiteTrait, TestScoping {
    private static let gate = AsyncFairGate()
    let wholeSuite: Bool
    var isRecursive: Bool { !wholeSuite }

    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        if wholeSuite { return test.isSuite ? self : nil }
        return testCase == nil ? nil : self
    }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing body: @Sendable () async throws -> Void) async throws {
        let lease = try await Self.gate.acquire()
        defer { lease.release() }
        try await body()
    }
}

extension Trait where Self == AppKitHostTrait {
    static var appKitHost: Self { Self(wholeSuite: false) }
    // Use with .serialized to acquire the window before per-case time limits begin.
    static var appKitSuite: Self { Self(wholeSuite: true) }
}

extension NSWindow {
    // SwiftUI can render a control without exposing an NSButton or an accessibility
    // child in a test host. Match its label in this window and use its real action.
    func clickRenderedText(_ title: String) async throws {
        let view = try #require(contentView), data = try renderedTestImage()
        let language = LanguageManager.shared.activeLanguageCode
        let point = try await Task.detached { () throws -> CGPoint in
            try autoreleasepool {
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.customWords = [title]
                request.recognitionLanguages = language == "en" ? ["en-US"] : [language, "en-US"]
                try VNImageRequestHandler(data: data).perform([request])
                for observation in (request.results ?? []).sorted(by: { $0.boundingBox.midY > $1.boundingBox.midY }) {
                    guard let candidate = observation.topCandidates(1).first else { continue }
                    let indices = candidate.string.indices.filter { !candidate.string[$0].isWhitespace }
                    let compact = String(indices.map { candidate.string[$0] }), target = String(title.filter { !$0.isWhitespace })
                    guard let match = compact.range(of: target, options: [.caseInsensitive, .widthInsensitive]), !match.isEmpty else { continue }
                    let start = compact.distance(from: compact.startIndex, to: match.lowerBound), end = compact.distance(from: compact.startIndex, to: match.upperBound)
                    let range = indices[start]..<candidate.string.index(after: indices[end - 1])
                    if let box = try candidate.boundingBox(for: range) { return .init(x: box.boundingBox.midX, y: box.boundingBox.midY) }
                }
                throw NativeControlFailure(title: title, visible: (request.results ?? []).compactMap { $0.topCandidates(1).first?.string })
            }
        }.value
        try sendTestClick(at: view.convert(NSPoint(x: point.x * view.bounds.width, y: (view.isFlipped ? 1 - point.y : point.y) * view.bounds.height), to: nil), matching: title)
    }
    private struct NativeControlFailure: Error { let title: String; let visible: [String] }

    func renderedTestImage() throws -> Data {
        let view = try #require(contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let surface = NSImage(size: bitmap.size), foreground = NSImage(size: bitmap.size)
        foreground.addRepresentation(bitmap); surface.lockFocus()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill(); NSRect(origin: .zero, size: bitmap.size).fill()
            foreground.draw(in: NSRect(origin: .zero, size: bitmap.size), from: .zero, operation: .sourceOver, fraction: 1)
        }
        surface.unlockFocus()
        let tiff = try #require(surface.tiffRepresentation), opaque = try #require(NSBitmapImageRep(data: tiff))
        return try #require(opaque.representation(using: .png, properties: [:]))
    }

    /// Activate a control only at the point located in this test window.
    @MainActor
    func sendTestClick(at point: NSPoint, matching title: String? = nil,
                       sourceLocation: SourceLocation = #_sourceLocation) throws {
        let root = try #require(contentView, sourceLocation: sourceLocation)
        var hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
        while let view = hit {
            if let control = view as? NSControl, let cell = control.cell as? NSSegmentedCell {
                // NSCell tracks mouseDown synchronously in a nested event loop.
                // Use the visible segment's own action in the SwiftPM test host.
                let label = try #require(title, sourceLocation: sourceLocation)
                let index = try #require((0..<cell.segmentCount).first { cell.label(forSegment: $0) == label },
                                         "No segment with the requested label", sourceLocation: sourceLocation)
                try #require(control.isEnabled && cell.isEnabled(forSegment: index), sourceLocation: sourceLocation)
                let action = try #require(control.action, sourceLocation: sourceLocation)
                if cell.trackingMode == .selectAny {
                    cell.setSelected(!cell.isSelected(forSegment: index), forSegment: index)
                } else {
                    cell.selectedSegment = index
                }
                defer {
                    if cell.trackingMode == .momentary || cell.trackingMode == .momentaryAccelerator {
                        cell.setSelected(false, forSegment: index)
                    }
                }
                try #require(control.sendAction(action, to: control.target), sourceLocation: sourceLocation)
                return
            }
            if let control = view as? NSControl, let cell = control.cell as? NSButtonCell,
               !(cell is NSPopUpButtonCell), let action = control.action {
                // A plain AppKit button also waits for a mouse-up inside mouseDown.
                // Invoke the hit control's action without entering the tracking loop.
                try #require(control.isEnabled, sourceLocation: sourceLocation)
                switch cell.accessibilityRole() {
                case .radioButton: cell.state = .on
                case .checkBox, .disclosureTriangle: cell.setNextState()
                default: break
                }
                try #require(control.sendAction(action, to: control.target), sourceLocation: sourceLocation)
                return
            }
            hit = view.superview
        }
        func mouseEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0), sourceLocation: sourceLocation)
        }
        let down = try mouseEvent(.leftMouseDown)
        let up = try mouseEvent(.leftMouseUp)
        // A hosting view can forward mouseDown into a native tracking loop. Put its
        // matching release in this process's queue before dispatching the press.
        // NSApp.postEvent would also stop SwiftPM's main run loop.
        try withExtendedLifetime(up) {
            let queue = GetMainEventQueue()
            let reference = OpaquePointer(try #require(up.eventRef, sourceLocation: sourceLocation))
            try #require(PostEventToQueue(queue, reference, EventPriority(kEventPriorityHigh)) == noErr,
                         sourceLocation: sourceLocation)
            sendEvent(down)
            if IsEventInQueue(queue, reference) {
                try #require(RemoveEventFromQueue(queue, reference) == noErr, sourceLocation: sourceLocation)
                sendEvent(up)
            }
        }
    }
}

@MainActor
@Suite("Native window click delivery", .serialized, .appKitHost)
struct NativeWindowClickTests {
    private final class Probe: NSView {
        var received: [NSEvent.EventType] = []
        var selections: [Int] = []
        var checked: [NSControl.StateValue] = []
        var forwardedButton: NSButton?
        var exports = 0
        override func hitTest(_ point: NSPoint) -> NSView? {
            forwardedButton == nil ? super.hitTest(point) : self
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            received.append(event.type)
            forwardedButton?.mouseDown(with: event)
        }
        override func mouseUp(with event: NSEvent) { received.append(event.type) }
        @objc func selected(_ control: NSSegmentedControl) { selections.append(control.selectedSegment) }
        @objc func toggle(_ control: NSButton) { checked.append(control.state) }
        @objc func export(_ control: NSButton) { exports += 1 }
    }

    @Test("Native controls activate once and a custom view receives its mouse release")
    func activatesControlAndCustomView() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 180, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let probe = Probe(frame: .zero)
        window.contentView = probe
        let control = NSSegmentedControl(labels: ["One", "Two"], trackingMode: .selectOne,
                                         target: probe, action: #selector(Probe.selected(_:)))
        control.frame = .init(x: 10, y: 55, width: 140, height: 28)
        control.selectedSegment = 0
        probe.addSubview(control)
        let checkbox = NSButton(checkboxWithTitle: "Enable", target: probe, action: #selector(Probe.toggle(_:)))
        checkbox.frame = .init(x: 10, y: 30, width: 110, height: 20)
        probe.addSubview(checkbox)
        window.orderFront(nil)
        try window.sendTestClick(at: .init(x: 110, y: 69), matching: "Two")
        #expect(probe.selections == [1] && control.selectedSegment == 1)
        try window.sendTestClick(at: .init(x: 20, y: 20))
        #expect(probe.received == [.leftMouseDown, .leftMouseUp])
        try window.sendTestClick(at: .init(x: 30, y: 40), matching: "Enable")
        #expect(probe.checked == [.on] && checkbox.state == .on)
        let export = NSButton(title: "Export", target: probe, action: #selector(Probe.export(_:)))
        export.frame = .init(x: 10, y: 4, width: 100, height: 24)
        probe.addSubview(export)
        probe.forwardedButton = export
        try window.sendTestClick(at: .init(x: 35, y: 16), matching: "Export")
        #expect(probe.exports == 1)
    }
}
