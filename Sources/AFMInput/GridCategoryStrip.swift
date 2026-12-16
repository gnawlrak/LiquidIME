import AppKit
import SwiftUI

struct GridCategoryStrip: View {
    static let maxWidth = CGFloat(GridCategory.allCases.count) * 44
    let selection: GridCategory
    let onSelect: (GridCategory) -> Void

    var body: some View {
        CategorySegments(selection: selection, onSelect: onSelect)
            .frame(maxWidth: Self.maxWidth)
            .frame(height: CandidatePanelLayout.categoryPillHeight)
            .padding(.top, CandidatePanelLayout.insetV)
    }
}

private struct CategorySegments: NSViewRepresentable {
    let selection: GridCategory
    let onSelect: (GridCategory) -> Void

    func makeNSView(context: Context) -> CategoryTrackingControl { CategoryTrackingControl(frame: .zero) }

    func updateNSView(_ control: CategoryTrackingControl, context: Context) {
        control.update(selection: selection, onSelect: onSelect)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CategoryTrackingControl, context: Context) -> CGSize? {
        CGSize(width: min(proposal.width ?? GridCategoryStrip.maxWidth, GridCategoryStrip.maxWidth),
               height: CandidatePanelLayout.categoryPillHeight)
    }
}

final class CategoryTrackingControl: NSSegmentedControl {
    private let categories = GridCategory.allCases
    private var committed = GridCategory.frequency
    private var onSelect: ((GridCategory) -> Void)?
    private var trackingGlass: NSGlassEffectView?
    private var dragOrigin: CGFloat?

    private var usesNativeTabs: Bool {
        #if canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *) { return true }
        #endif
        return false
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        segmentCount = categories.count
        for (index, category) in categories.enumerated() { setLabel(category.title, forSegment: index) }
        segmentDistribution = .fillEqually
        controlSize = .small
        borderShape = .capsule
        #if canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *) { role = .tabs }
        #endif
        trackingMode = .selectOne
        target = self
        action = #selector(selectSegmentFromControl)
        setAccessibilityLabel("候选分类")
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var segmentWidth: CGFloat { bounds.width / CGFloat(segmentCount) }

    private func glassFrame(at position: CGFloat, lifted: Bool) -> NSRect {
        let center = min(max(position, segmentWidth / 2), bounds.width - segmentWidth / 2)
        let rect = NSRect(x: center - segmentWidth / 2, y: 0, width: segmentWidth, height: bounds.height)
        return lifted && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? rect.insetBy(dx: -3, dy: -2) : rect
    }

    private func resetTrackingGlass() {
        trackingGlass?.removeFromSuperview()
        trackingGlass = nil
        dragOrigin = nil
        selectedSegment = categories.firstIndex(of: committed) ?? 0
    }

    override func mouseDown(with event: NSEvent) {
        guard !usesNativeTabs else { super.mouseDown(with: event); return }
        guard isEnabled, segmentWidth > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        if trackingGlass != nil { resetTrackingGlass() }
        let activeIndex = selectedSegment >= 0 ? selectedSegment : (categories.firstIndex(of: committed) ?? 0)
        let center = (CGFloat(activeIndex) + 0.5) * segmentWidth
        dragOrigin = abs(point.x - center) < segmentWidth / 2 ? point.x - center : 0
        let glass = NSGlassEffectView(frame: glassFrame(at: center, lifted: false))
        glass.cornerRadius = bounds.height / 2
        glass.setAccessibilityElement(false)
        addSubview(glass)
        trackingGlass = glass
        selectedSegment = -1
        let targetFrame = glassFrame(at: point.x - (dragOrigin ?? 0), lifted: true)
        glass.cornerRadius = targetFrame.height / 2
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            glass.animator().frame = targetFrame
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let trackingGlass, let dragOrigin else { super.mouseDragged(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        trackingGlass.frame = glassFrame(at: point.x - dragOrigin, lifted: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard let glass = trackingGlass else { super.mouseUp(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        let previous = categories.firstIndex(of: committed) ?? 0
        let index = bounds.contains(point) && segmentWidth > 0
            ? min(segmentCount - 1, Int(point.x / segmentWidth)) : previous
        trackingGlass = nil
        dragOrigin = nil
        selectedSegment = index
        let targetFrame = glassFrame(at: (CGFloat(index) + 0.5) * segmentWidth, lifted: false)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
            glass.animator().frame = targetFrame
            glass.animator().alphaValue = 0
        } completionHandler: {
            glass.removeFromSuperview()
        }
        selectSegmentFromControl()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, trackingGlass != nil {
            resetTrackingGlass()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func hasExpectedIndicator(duringDragAt fraction: CGFloat?) -> Bool {
        #if canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *) { return role == .tabs }
        #endif
        guard let fraction else { return trackingGlass == nil && selectedSegment >= 0 }
        guard let trackingGlass, trackingGlass.superview === self, selectedSegment == -1 else { return false }
        return abs(trackingGlass.frame.midX - fraction * bounds.width) <= 1
    }

    func update(selection: GridCategory, onSelect: @escaping (GridCategory) -> Void) {
        self.onSelect = onSelect
        guard trackingGlass == nil, let index = categories.firstIndex(of: selection), selectedSegment == -1 || selection != committed else { return }
        committed = selection
        selectedSegment = index
    }

    @objc private func selectSegmentFromControl() {
        if usesNativeTabs, let event = NSApp.currentEvent, event.type == .leftMouseUp,
           event.window === window, !bounds.contains(convert(event.locationInWindow, from: nil)) {
            selectedSegment = categories.firstIndex(of: committed) ?? 0
            return
        }
        guard categories.indices.contains(selectedSegment) else { return }
        let category = categories[selectedSegment]
        if category != committed {
            committed = category
            onSelect?(category)
        }
    }
}
