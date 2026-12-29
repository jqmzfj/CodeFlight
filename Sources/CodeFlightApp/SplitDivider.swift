import SwiftUI
import AppKit

enum SplitAxis { case vertical, horizontal }

/// Pure SwiftUI split divider with native `.onHover` (zero `NSViewRepresentable`
/// hover interception, zero `NSTrackingArea`, zero global cursor stack leaks)
/// and `.global` `DragGesture` with 1pt pixel-snapped coalescing.
struct SplitDivider: View {
    let axis: SplitAxis
    @Binding var dimension: CGFloat
    let range: ClosedRange<CGFloat>
    var inverted = false
    var reset: (() -> Void)? = nil
    var commit: (() -> Void)? = nil

    @State private var isHovered = false
    @State private var isDragging = false
    @State private var dragStartDimension: CGFloat?
    @State private var lastEmittedDimension: CGFloat?

    private var activeCursor: NSCursor { axis == .vertical ? .resizeLeftRight : .resizeUpDown }

    var body: some View {
        ZStack {
            Color.clear
            if isHovered || isDragging {
                if axis == .vertical {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(Color.accentColor.opacity(isDragging ? 0.72 : 0.42))
                        .frame(width: 2)
                        .padding(.vertical, 4)
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.accentColor.opacity(isDragging ? 0.92 : 0.72))
                        .frame(width: 3, height: 28)
                } else {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(Color.accentColor.opacity(isDragging ? 0.72 : 0.42))
                        .frame(height: 2)
                        .padding(.horizontal, 4)
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.accentColor.opacity(isDragging ? 0.92 : 0.72))
                        .frame(width: 28, height: 3)
                }
            }
        }
        .contentShape(Rectangle())
        .help("拖动调整，双击恢复默认 / Drag to resize; double-click to reset")
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                activeCursor.set()
            } else if !isDragging {
                NSCursor.arrow.set()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartDimension == nil {
                        dragStartDimension = dimension
                        lastEmittedDimension = dimension.rounded()
                        isDragging = true
                    }
                    activeCursor.set()
                    let startDim = dragStartDimension ?? dimension
                    let rawDelta = axis == .vertical ? value.translation.width : -value.translation.height
                    let delta = rawDelta * (inverted ? -1 : 1)
                    let snapped = SplitSizing.fitted(startDim + delta, to: range).rounded()
                    if abs(snapped - (lastEmittedDimension ?? startDim)) >= 1.0 {
                        lastEmittedDimension = snapped
                        dimension = snapped
                    }
                }
                .onEnded { _ in
                    dragStartDimension = nil
                    lastEmittedDimension = nil
                    isDragging = false
                    commit?()
                    if isHovered {
                        activeCursor.set()
                    } else {
                        NSCursor.arrow.set()
                    }
                }
        )
        .onTapGesture(count: 2) {
            dragStartDimension = nil
            lastEmittedDimension = nil
            isDragging = false
            reset?()
            if !isHovered { NSCursor.arrow.set() }
        }
        .onDisappear {
            isHovered = false
            isDragging = false
            dragStartDimension = nil
            lastEmittedDimension = nil
            NSCursor.arrow.set()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(axis == .vertical ? "调整左右分栏 / Resize columns" : "调整上下分栏 / Resize rows")
        .accessibilityValue("\(Int(dimension))")
        .accessibilityAdjustableAction { direction in
            let delta: CGFloat = (direction == .increment ? 24 : -24) * (inverted ? -1 : 1)
            let value = SplitSizing.fitted(dimension + delta, to: range).rounded()
            dimension = value
            commit?()
        }
    }
}
