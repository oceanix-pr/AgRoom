import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Resizable sheet window constraints", .serialized, .appKitHost)
@MainActor
struct ResizableSheetTests {
    private func mount<Content: View>(
        _ content: Content,
        identifier: NSUserInterfaceItemIdentifier? = nil,
        styleMask: NSWindow.StyleMask = [.titled, .closable],
        size: NSSize = NSSize(width: 720, height: 540),
        sizingOptions: NSHostingSizingOptions? = nil,
        initialContentMinSize: NSSize? = nil
    ) async -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = identifier
        let host = NSHostingView(rootView: content)
        if let sizingOptions {
            host.sizingOptions = sizingOptions
        }
        window.contentView = host
        window.layoutIfNeeded()
        if let initialContentMinSize {
            window.contentMinSize = initialContentMinSize
        }
        // 等待 viewDidMoveToWindow 内的异步补设完成
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(30))
        window.layoutIfNeeded()
        return window
    }

    @Test("resizableSheet adds resizable style mask and explicit contentMinSize")
    func enablesResizingAndLowerBound() async {
        let view = Text("Sheet")
            .resizableSheet(minWidth: 520, idealWidth: 800, minHeight: 380, idealHeight: 600)
        // 即使关闭 NSHostingView 的自动尺寸回写，SheetResizeEnabler 仍应主动写入 .resizable 与 contentMinSize
        let window = await mount(view, sizingOptions: [])
        defer { window.close() }

        #expect(window.styleMask.contains(.resizable))
        #expect(window.contentMinSize == NSSize(width: 520, height: 380))
    }

    @Test("resizableSheet(enabled: false) leaves host window untouched")
    func disabledModifierDoesNotModifyWindow() async {
        let nonResizable = Text("Embedded")
            .resizableSheet(enabled: false, minWidth: 520, idealWidth: 800, minHeight: 380, idealHeight: 600)
        let fixedWindow = await mount(nonResizable, styleMask: [.titled, .closable])
        defer { fixedWindow.close() }
        #expect(!fixedWindow.styleMask.contains(.resizable))

        let initialMin = NSSize(width: 300, height: 200)
        let hostContent = nonResizable.frame(minWidth: initialMin.width, minHeight: initialMin.height)
        let resizableWindow = await mount(
            hostContent,
            styleMask: [.titled, .closable, .resizable]
        )
        defer { resizableWindow.close() }
        #expect(resizableWindow.contentMinSize == initialMin)
    }

    @Test("resizableSheet never overwrites main or mail compose window constraints")
    func skipsProtectedHostWindows() async {
        let mainMin = NSSize(width: 1120, height: 640)
        let embeddedSheet = Text("Embedded in main")
            .resizableSheet(minWidth: 520, idealWidth: 700, minHeight: 380, idealHeight: 500)
        let mainFixedWindow = await mount(
            embeddedSheet,
            identifier: AgRoomWindowIdentifier.main,
            styleMask: [.titled, .closable],
            size: NSSize(width: 1200, height: 760)
        )
        defer { mainFixedWindow.close() }
        #expect(!mainFixedWindow.styleMask.contains(.resizable))

        let mainContent = VStack { embeddedSheet }
            .frame(minWidth: mainMin.width, minHeight: mainMin.height)
        let mainWindow = await mount(
            mainContent,
            identifier: AgRoomWindowIdentifier.main,
            styleMask: [.titled, .closable, .resizable],
            size: NSSize(width: 1200, height: 760)
        )
        defer { mainWindow.close() }
        #expect(mainWindow.contentMinSize == mainMin)

        let composeMin = NSSize(width: 640, height: 480)
        let composeView = VStack {
            Text("Embedded in compose")
                .resizableSheet(minWidth: 480, idealWidth: 600, minHeight: 320, idealHeight: 420)
        }
        .frame(minWidth: composeMin.width, minHeight: composeMin.height)
        let composeWindow = await mount(
            composeView,
            identifier: AgRoomWindowIdentifier.mailCompose,
            styleMask: [.titled, .closable, .resizable],
            size: NSSize(width: 820, height: 640)
        )
        defer { composeWindow.close() }
        #expect(composeWindow.contentMinSize == composeMin)
    }

    @Test("FilePreviewSheet applies resizable sheet constraints with lower bound")
    func filePreviewSheetAppliesMinimumSize() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agroom-sheet-test.txt")
        let window = await mount(FilePreviewSheet(url: url))
        defer { window.close() }

        #expect(window.styleMask.contains(.resizable))
        #expect(window.contentMinSize == NSSize(width: 520, height: 400))
    }

    @Test("ArtifactDiffSheet applies resizable sheet constraints with lower bound")
    func artifactDiffSheetAppliesMinimumSize() async {
        let artifact = TaskArtifact(path: "/tmp/Demo.swift")
        let comparison = TaskArtifactComparison.compare(
            before: Data("let a = 1\n".utf8),
            after: Data("let a = 2\n".utf8),
            kind: .modified,
            interleaved: false
        )
        let window = await mount(ArtifactDiffSheet(artifact: artifact, comparison: comparison, onClose: {}))
        defer { window.close() }

        #expect(window.styleMask.contains(.resizable))
        #expect(window.contentMinSize == NSSize(width: 680, height: 480))
    }

    @Test("Floating note windows enforce minimum sizes")
    func floatingNoteWindowsEnforceMinimumSizes() throws {
        _ = NSApplication.shared

        let ocrBefore = Set(NSApp.windows.map(ObjectIdentifier.init))
        let ocrPanel = NoteOCRPanel()
        ocrPanel.show(text: "OCR sample")
        defer { ocrPanel.close() }
        let createdOCR = NSApp.windows.first { !ocrBefore.contains(ObjectIdentifier($0)) }
        let ocrWindow = try #require(createdOCR)
        #expect(ocrWindow.styleMask.contains(.resizable))
        #expect(ocrWindow.contentMinSize == NSSize(width: 300, height: 200))

        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let pinBefore = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pins = NoteImagePins()
        try pins.show(png)
        defer { pins.close() }
        let createdPin = NSApp.windows.first { !pinBefore.contains(ObjectIdentifier($0)) }
        let pinWindow = try #require(createdPin)
        #expect(pinWindow.styleMask.contains(.resizable))
        #expect(pinWindow.minSize == NSSize(width: 240, height: 180))
    }
}
