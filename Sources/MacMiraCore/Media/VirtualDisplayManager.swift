import Foundation
import CoreGraphics
import MacMiraVirtualDisplay

public final class VirtualDisplayManager: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: MMVirtualDisplayHandle?

    public init() {}

    public var displayID: CGDirectDisplayID? {
        lock.withLock {
            guard let id = handle?.displayID, id != 0 else { return nil }
            return id
        }
    }

    public var isActive: Bool {
        displayID != nil
    }

    @discardableResult
    public func ensureDisplay(width: Int = 1920, height: Int = 1080, refreshRate: Double = 60.0) -> CGDirectDisplayID? {
        lock.withLock {
            if let existing = handle, existing.displayID != 0 {
                if Int(existing.width) != width || Int(existing.height) != height {
                    _ = existing.applyWidth(UInt32(width), height: UInt32(height), refreshRate: refreshRate, hiDPI: false)
                    existing.positionRightOfMainDisplay()
                }
                return existing.displayID
            }

            let created = MMVirtualDisplayHandle(
                name: "MacMira TV",
                width: UInt32(width),
                height: UInt32(height),
                refreshRate: refreshRate,
                hiDPI: false
            )
            self.handle = created
            guard let id = created?.displayID, id != 0 else {
                self.handle = nil
                return nil
            }
            return id
        }
    }

    public func destroy() {
        lock.withLock {
            handle?.invalidate()
            handle = nil
        }
    }

    deinit {
        destroy()
    }
}
