// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

/// Custom AppKit `NSTableView` for the cutscene queue preserving native macOS HIG selection,
/// non-destructive right-click `clickedRow` menus, `Space` batch-checkbox toggling, and `⌫` removal.
@MainActor
public final class QueueTableView: NSTableView {
    /// Supplies the dynamic context menu for `clickedRow` (without mutating `selectedRowIndexes` or `isChecked`).
    public var contextMenuProvider: ((_ clickedRow: Int) -> NSMenu?)?
    /// Invoked when the user presses `Space` to toggle Column 0 batch checkmarks on focused rows.
    public var onSpaceToggleChecked: (() -> Void)?
    /// Invoked when the user presses `⌫` / `⌘⌫` while idle to remove focused rows.
    public var onDeleteSelection: (() -> Void)?

    public override func menu(for event: NSEvent) -> NSMenu? {
        let localPoint = convert(event.locationInWindow, from: nil)
        let targetRow = row(at: localPoint)
        return contextMenuProvider?(targetRow)
    }

    /// Draw horizontal separators strictly below populated rows (`0..<numberOfRows`)
    /// so empty space and empty-filter tables never display ghost horizontal grid lines.
    public override func drawGrid(inClipRect clipRect: NSRect) {
        guard gridStyleMask.contains(.solidHorizontalGridLineMask), numberOfRows > 0 else {
            return
        }
        let visibleRange = rows(in: clipRect)
        guard visibleRange.length > 0 else { return }

        let upper = min(visibleRange.location + visibleRange.length, numberOfRows)
        gridColor.setFill()
        let lineThickness = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        for rowIdx in visibleRange.location..<upper {
            let rowRect = rect(ofRow: rowIdx)
            let lineRect = NSRect(
                x: clipRect.minX,
                y: rowRect.maxY - lineThickness,
                width: clipRect.width,
                height: lineThickness
            )
            lineRect.fill()
        }
    }

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isPlainOrShift = flags.subtracting(.shift).isEmpty

        if isPlainOrShift, event.charactersIgnoringModifiers == " " {
            onSpaceToggleChecked?()
            return
        }

        // Backspace (51) or Forward Delete (117), plain or with Command.
        if (event.keyCode == 51 || event.keyCode == 117),
           flags.subtracting([.command, .numericPad, .function]).isEmpty {
            onDeleteSelection?()
            return
        }

        super.keyDown(with: event)
    }
}
