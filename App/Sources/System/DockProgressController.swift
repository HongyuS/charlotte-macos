// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

/// 3-state Dock tile progress mode mirroring upstream taskbar feedback.
public enum DockProgressState: Sendable, Equatable {
    case none
    case normal
    case error
}

/// Renders a throttled 3-state progress bar onto the macOS Dock icon during active processing runs
/// (never during probing or idle states), and restores the default Dock icon cleanly on completion.
@MainActor
public final class DockProgressController {
    public private(set) var currentState: DockProgressState = .none
    public private(set) var currentProgress: Double?
    public private(set) var activeCount: Int = 0

    private let throttleInterval: TimeInterval
    private let minimumDelta: Double
    private var lastDisplayTimestamp: TimeInterval = 0
    private var lastDisplayedProgress: Double = -1
    private var lastDisplayedState: DockProgressState = .none

    private var tileContainerView: NSView?
    private var fillLayer: CALayer?
    private var trackFrame: NSRect = .zero

    public init(throttleInterval: TimeInterval = 0.12, minimumDelta: Double = 0.005) {
        self.throttleInterval = max(0, throttleInterval)
        self.minimumDelta = max(0, minimumDelta)
    }

    public func update(progress: Double?, state: DockProgressState, activeCount: Int) {
        self.activeCount = max(0, activeCount)
        guard state != .none, let progress, activeCount > 0 else {
            clear()
            return
        }

        let clamped = min(max(progress, 0.0), 1.0)
        currentState = state
        currentProgress = clamped

        let now = ProcessInfo.processInfo.systemUptime
        let shouldRedraw = lastDisplayedState != state
            || abs(clamped - lastDisplayedProgress) >= minimumDelta
            || (now - lastDisplayTimestamp) >= throttleInterval
            || clamped >= 1.0

        guard shouldRedraw else { return }

        lastDisplayedProgress = clamped
        lastDisplayedState = state
        lastDisplayTimestamp = now

        applyToDockTile(progress: clamped, state: state, activeCount: activeCount)
    }

    public func clear() {
        let wasActive = currentState != .none || tileContainerView != nil
        currentState = .none
        currentProgress = nil
        activeCount = 0
        lastDisplayedProgress = -1
        lastDisplayedState = .none
        lastDisplayTimestamp = 0

        guard wasActive else { return }
        tileContainerView = nil
        fillLayer = nil

        guard let app = NSApp else { return }
        app.dockTile.contentView = nil
        app.dockTile.badgeLabel = nil
        app.dockTile.display()
    }

    private func applyToDockTile(progress: Double, state: DockProgressState, activeCount: Int) {
        guard let app = NSApp else { return }
        let dockTile = app.dockTile
        let tileSize = dockTile.size
        guard tileSize.width > 0, tileSize.height > 0 else { return }

        if tileContainerView == nil {
            let container = NSView(frame: NSRect(origin: .zero, size: tileSize))
            container.wantsLayer = true

            let iconView = NSImageView(frame: container.bounds)
            iconView.image = app.applicationIconImage
            iconView.imageScaling = .scaleProportionallyUpOrDown
            container.addSubview(iconView)

            let pillHeight: CGFloat = 18
            let horizontalInset: CGFloat = 10
            let pillFrame = NSRect(
                x: horizontalInset,
                y: 12,
                width: max(24, tileSize.width - horizontalInset * 2),
                height: pillHeight
            )
            let pillBackdrop = NSView(frame: pillFrame)
            pillBackdrop.wantsLayer = true
            pillBackdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
            pillBackdrop.layer?.cornerRadius = pillHeight / 2
            pillBackdrop.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
            pillBackdrop.layer?.borderWidth = 1
            container.addSubview(pillBackdrop)

            let innerTrack = NSRect(
                x: 5,
                y: 5,
                width: max(12, pillFrame.width - 10),
                height: pillHeight - 10
            )
            let track = CALayer()
            track.frame = innerTrack
            track.cornerRadius = innerTrack.height / 2
            track.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
            pillBackdrop.layer?.addSublayer(track)

            let fill = CALayer()
            fill.frame = NSRect(x: innerTrack.minX, y: innerTrack.minY, width: 0, height: innerTrack.height)
            fill.cornerRadius = innerTrack.height / 2
            pillBackdrop.layer?.addSublayer(fill)

            dockTile.contentView = container
            tileContainerView = container
            fillLayer = fill
            trackFrame = innerTrack
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer?.frame = NSRect(
            x: trackFrame.minX,
            y: trackFrame.minY,
            width: max(0, trackFrame.width * CGFloat(progress)),
            height: trackFrame.height
        )
        let tint: NSColor = (state == .error)
            ? CharlotteTheme.error
            : NSColor(srgbRed: 0.894, green: 0.627, blue: 0.702, alpha: 1.0)
        fillLayer?.backgroundColor = tint.cgColor
        CATransaction.commit()

        dockTile.badgeLabel = activeCount > 1 ? "\(activeCount)" : nil
        dockTile.display()
    }
}
