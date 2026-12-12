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

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        segmentCount = categories.count
        for (index, category) in categories.enumerated() { setLabel(category.title, forSegment: index) }
        segmentDistribution = .fillEqually
        controlSize = .small
        borderShape = .capsule
        role = .tabs
        trackingMode = .selectOne
        target = self
        action = #selector(selectSegmentFromControl)
        setAccessibilityLabel("候选分类")
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(selection: GridCategory, onSelect: @escaping (GridCategory) -> Void) {
        self.onSelect = onSelect
        guard let index = categories.firstIndex(of: selection), selectedSegment == -1 || selection != committed else { return }
        committed = selection
        selectedSegment = index
    }

    @objc private func selectSegmentFromControl() {
        guard categories.indices.contains(selectedSegment) else { return }
        let category = categories[selectedSegment]
        if category != committed {
            committed = category
            onSelect?(category)
        }
    }
}
