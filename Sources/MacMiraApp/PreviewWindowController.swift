import AppKit
import QuartzCore
import CoreGraphics
import MacMiraCore

private struct SendableSurface: @unchecked Sendable {
    let value: AnyObject
}

@MainActor
final class TVPreviewWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var canvasView: PreviewCanvasView?
    private var previewStream: DisplayPreviewStream?
    private var currentDisplayID: CGDirectDisplayID?

    var isVisible: Bool {
        window?.isVisible == true
    }

    func show(displayID: CGDirectDisplayID) {
        if let existing = window, currentDisplayID == displayID {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        close()
        currentDisplayID = displayID

        let view = PreviewCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 360), targetDisplayID: displayID)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "MacMira TV Preview (⌥-click to jump cursor, Esc to return)"
        win.contentView = view
        win.contentAspectRatio = NSSize(width: 16, height: 9)
        win.minSize = NSSize(width: 320, height: 180)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)

        self.window = win
        self.canvasView = view

        let stream = DisplayPreviewStream()
        stream.onSurface = { [weak view] surface in
            let boxed = SendableSurface(value: surface)
            DispatchQueue.main.async {
                view?.render(surface: boxed.value)
            }
        }
        self.previewStream = stream

        Task {
            try? await stream.start(displayID: displayID, width: 1280, height: 720)
        }
    }

    func close() {
        previewStream?.stop()
        previewStream = nil
        window?.delegate = nil
        window?.close()
        window = nil
        canvasView = nil
        currentDisplayID = nil
    }

    func windowWillClose(_ notification: Notification) {
        previewStream?.stop()
        previewStream = nil
        window = nil
        canvasView = nil
        currentDisplayID = nil
    }
}

private final class PreviewCanvasView: NSView {
    private let targetDisplayID: CGDirectDisplayID

    init(frame: NSRect, targetDisplayID: CGDirectDisplayID) {
        self.targetDisplayID = targetDisplayID
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func render(surface: AnyObject) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = surface
        CATransaction.commit()
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            CGWarpMouseCursorPosition(CGPoint(x: mainBounds.midX, y: mainBounds.midY))
            return
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        // Require Option-click to warp the cursor so normal clicks on the preview never trap the mouse.
        guard event.modifierFlags.contains(.option) else {
            super.mouseDown(with: event)
            return
        }
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let normX = max(0.0, min(1.0, loc.x / bounds.width))
        let normY = max(0.0, min(1.0, 1.0 - (loc.y / bounds.height)))

        let tvBounds = CGDisplayBounds(targetDisplayID)
        guard tvBounds.width > 0, tvBounds.height > 0 else { return }
        let dest = CGPoint(
            x: tvBounds.origin.x + normX * tvBounds.width,
            y: tvBounds.origin.y + normY * tvBounds.height
        )
        CGWarpMouseCursorPosition(dest)
    }
}
