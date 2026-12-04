import SwiftUI
import Testing
@testable import InterleaveMac

struct LayoutTests {
    @Test @MainActor
    func actionButtonsStackOnlyWhenTheirRowDoesNotFit() {
        let content = AdaptiveControls {
            Button("Review") {}.frame(width: 90, height: 24)
            Button("Cancel") {}.frame(width: 90, height: 24)
        }
        let renderer = ImageRenderer(content: content)

        func measure(width: CGFloat) -> CGSize? {
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            var measured: CGSize?
            renderer.render { size, _ in measured = size }
            return measured
        }

        #expect(measure(width: 220) == CGSize(width: 188, height: 24))
        #expect(measure(width: 120) == CGSize(width: 90, height: 56))
    }
}
