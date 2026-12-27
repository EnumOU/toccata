import Testing
@testable import ToccataCore

struct HomeShelfLayoutTests {
    private func layout(_ first: Int, width: Double = 900, count: Int = 20, largeText: Bool = false) -> HomeShelfLayout {
        HomeShelfLayout(availableWidth: width, itemCount: count, firstVisibleIndex: first, isAccessibilityTextSize: largeText)
    }

    @Test func shelvesShareColumnsEvenWhenShort() {
        #expect(layout(0, width: 0).columns == 1)
        #expect(layout(0, width: 350).columns == 2)
        #expect(layout(0, width: 350, largeText: true).columns == 1)
        #expect(layout(0, width: 540).columns == 3)
        #expect(layout(0, width: 760).columns == 5)
        #expect(layout(0).columns == 5)
        for count in 0...5 {
            let shelf = layout(9, count: count)
            #expect(shelf.columns == 5)
            #expect(shelf.visibleIndices == 0..<count)
            #expect(shelf.previousPage == nil)
            #expect(shelf.nextPage == nil)
        }
    }

    @Test func pagingAfterASwipeReturnsToPageBoundaries() {
        #expect(layout(0).previousPage == nil)
        #expect(layout(0).nextPage == 5)
        #expect(layout(7).previousPage == 5)
        #expect(layout(7).nextPage == 10)
        #expect(layout(10).previousPage == 5)
        #expect(layout(10).nextPage == 15)
        #expect(layout(15).nextPage == nil)
    }

    @Test func shortDragsAdvanceOneCoverInEitherDirection() {
        let shelf = layout(0, width: 764)
        let stride = shelf.coverStride(in: 764)
        #expect(stride == 155.6)
        #expect(shelf.snapOffset(from: 0, proposed: 77, viewportWidth: 764) == stride)
        // The actual starting offset may have been rounded to the nearest screen pixel.
        #expect(shelf.snapOffset(from: 311, proposed: 255.5, viewportWidth: 764) == stride)
        #expect(shelf.snapOffset(from: 311, proposed: 326, viewportWidth: 764) == 2 * stride)

        let large = layout(0, width: 764, largeText: true)
        #expect(large.snapOffset(from: 0, proposed: 40, viewportWidth: 764) == large.coverStride(in: 764))
    }

    @Test func flicksKeepTheirMomentumAndCanBeInterruptedBetweenCovers() {
        let shelf = layout(0, width: 786)
        #expect(shelf.snapOffset(from: 0, proposed: 690, viewportWidth: 786) == 640)
        #expect(shelf.snapOffset(from: 640, proposed: 145, viewportWidth: 786) == 160)
        #expect(shelf.snapOffset(from: 105, proposed: 150, viewportWidth: 786) == 160)
        #expect(shelf.snapOffset(from: 215, proposed: 170, viewportWidth: 786) == 160)
    }

    @Test func snappingRespectsBothEndsOfAShortShelf() {
        let shelf = layout(0, width: 786, count: 7)
        #expect(shelf.snapOffset(from: 0, proposed: -50, viewportWidth: 786) == 0)
        #expect(shelf.snapOffset(from: 0, proposed: 950, viewportWidth: 786) == 320)
        #expect(shelf.snapOffset(from: 320, proposed: 370, viewportWidth: 786) == 320)
        #expect(shelf.snapOffset(from: 320, proposed: 275, viewportWidth: 786) == 160)
        #expect(layout(0, width: 786, count: 4).snapOffset(from: 0, proposed: 60, viewportWidth: 786) == 0)
    }

    @Test func incompleteLastPageIsFullWidthAndReversible() {
        #expect(layout(10, count: 16).nextPage == 11)
        let last = layout(11, count: 16)
        #expect(last.visibleIndices == 11..<16)
        #expect(last.previousPage == 10)
        #expect(last.nextPage == nil)
    }

    @Test func resizingAndRemovingItemsKeepsTheRangeInBounds() {
        #expect(layout(18, width: 350).visibleIndices == 18..<20)
        #expect(layout(18, width: 900).visibleIndices == 15..<20)
        #expect(layout(18, count: 8).visibleIndices == 3..<8)
        #expect(layout(-1).visibleIndices == 0..<5)
    }
}
