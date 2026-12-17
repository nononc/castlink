import CastLinkCore
import CastLinkPresentation
import XCTest

final class PreviewCapsuleTests: XCTestCase {
    private let stage = PreviewStageLayout(safeWidth: 726, safeHeight: 369, orientation: .landscape)

    func testSharedReferenceDimensionsAndNoOverlapWhenThereIsRoom() throws {
        let normal = try XCTUnwrap(stage.pictureRect(videoWidth: 1920, videoHeight: 1080))
        let side = PreviewCapsule(in: stage, picture: normal)
        XCTAssertTrue(side.isVertical)
        XCTAssertEqual(side.frame, PreviewRect(x: 663, y: 55.5, width: 56, height: 258))
        XCTAssertGreaterThan(side.frame.x, normal.x + normal.width)

        for (w, h) in [(1904, 672), (1920, 720)] {
            let wide = try XCTUnwrap(stage.pictureRect(videoWidth: w, videoHeight: h))
            let bottom = PreviewCapsule(in: stage, picture: wide)
            XCTAssertFalse(bottom.isVertical)
            XCTAssertEqual(bottom.frame, PreviewRect(x: 211, y: 315, width: 304, height: 52))
            XCTAssertGreaterThan(bottom.frame.y, wide.y + wide.height)
            XCTAssertEqual(wide.width, 726, accuracy: 0.001)
        }
        let full = try XCTUnwrap(stage.pictureRect(videoWidth: 1920, videoHeight: 960))
        let floating = PreviewCapsule(in: stage, picture: full)
        XCTAssertEqual(floating.frame, PreviewRect(x: 228, y: 306, width: 304, height: 52))
        XCTAssertLessThan(floating.frame.y, full.y + full.height)
    }

    func testFoldingASideRailNeverCoversOrSwallowsTheLastColumnOfVideo() throws {
        for gutter in [60.0, 70, 76, 120] {
            let layout = PreviewStageLayout(safeWidth: 656 + gutter, safeHeight: 369, orientation: .landscape)
            let picture = try XCTUnwrap(layout.pictureRect(videoWidth: 1920, videoHeight: 1080))
            let rail = PreviewCapsule(in: layout, picture: picture)
            let compact = rail.toggled()
            XCTAssertTrue(rail.isVertical)
            XCTAssertGreaterThanOrEqual(rail.frame.x, picture.x + picture.width)
            XCTAssertGreaterThanOrEqual(compact.frame.x, picture.x + picture.width, "右侧空白 \(gutter)")
            XCTAssertGreaterThanOrEqual(min(compact.frame.width, compact.frame.height), 44)
            XCTAssertLessThanOrEqual(compact.frame.x + compact.frame.width, layout.width)
            XCTAssertEqual(compact.toggled(), rail)
            var mapper = PreviewTouchMapper()
            let geometry = PreviewGeometry(
                containerWidth: picture.width, containerHeight: picture.height,
                videoWidth: 1920, videoHeight: 1080)
            let edge = mapper.map(
                fingerID: 1, phase: .began, x: picture.width - 0.5, y: picture.height / 2,
                in: geometry, excluding: compact.relative(to: picture))
            XCTAssertNotNil(edge, "收起后，画面最后一列仍然可操作")
        }
    }

    func testTuckingTheOverlayClearsTheBottomRowAndReopeningRestoresThePreviousPosition() throws {
        let full = try XCTUnwrap(stage.pictureRect(videoWidth: 1920, videoHeight: 960))
        let floating = PreviewCapsule(in: stage, picture: full)
        let small = floating.toggled()
        XCTAssertEqual(small.frame, PreviewRect(x: 642, y: 110, width: 70, height: 50))
        XCTAssertEqual(small.toggled(), floating)
        let moved = floating.moved(dx: -147, dy: -155, snap: true)
        XCTAssertEqual(moved.toggled().toggled(), moved, "不移动小胶囊时展开仍回到用户放的位置")
        let tucked = small.moved(dx: -1000, dy: 56, snap: true)
        let opened = tucked.toggled()
        XCTAssertTrue(opened.isVertical)
        XCTAssertLessThan(opened.frame.x, 10, "收起后拖到另一边，展开也留在新的那一边")
    }

    func testDragUsesStageAxesAndSnapsOnlyOnRelease() throws {
        let picture = try XCTUnwrap(stage.pictureRect(videoWidth: 1920, videoHeight: 1080))
        let start = PreviewCapsule(in: stage, picture: picture)
        let moving = start.moved(dx: -350, dy: -1000)
        XCTAssertTrue(moving.isVertical)
        XCTAssertEqual(moving.frame.x, 313)
        XCTAssertGreaterThanOrEqual(moving.frame.y, 0)
        let top = start.moved(dx: -350, dy: -1000, snap: true)
        XCTAssertFalse(top.isVertical)
        XCTAssertFalse(top.isCollapsed)
        XCTAssertLessThan(top.frame.y, 10)
        XCTAssertEqual(top.frame.x + top.frame.width / 2, 341)
        let middle = top.moved(dx: 32, dy: 110, snap: true)
        XCTAssertEqual(middle.frame.x, top.frame.x + 32)
        XCTAssertEqual(middle.frame.y, top.frame.y + 110)
        let left = middle.moved(dx: -900, dy: 0, snap: true)
        XCTAssertTrue(left.isVertical)
        XCTAssertLessThan(left.frame.x, 10)
        XCTAssertEqual(stage.pictureRect(videoWidth: 1920, videoHeight: 1080), picture)
    }

    func testCollapsedHandleMovesAndReopensWhollyInsideTheStage() throws {
        for (w, h) in [(320.0, 568.0), (726, 369), (390, 763), (844, 390), (280, 480)] {
            for orientation in [PreviewOperation.Orientation.portrait, .landscape] {
                let layout = PreviewStageLayout(safeWidth: w, safeHeight: h, orientation: orientation)
                let picture = try XCTUnwrap(layout.pictureRect(videoWidth: 1920, videoHeight: 960))
                let start = PreviewCapsule(in: layout, picture: picture)
                let small = start.toggled()
                XCTAssertTrue(small.isCollapsed)
                XCTAssertEqual(small.frame.width, start.isVertical ? 50 : 70)
                XCTAssertEqual(small.frame.height, 50)
                for dx in [-1000.0, 0, 1000] {
                    for dy in [-1000.0, 0, 1000] {
                        let moved = small.moved(dx: dx, dy: dy, snap: true)
                        XCTAssertTrue(moved.isCollapsed)
                        let opened = moved.toggled()
                        XCTAssertFalse(opened.isCollapsed)
                        for capsule in [start, small, moved, opened, opened.moved(dx: -dx, dy: -dy)] {
                            let rect = capsule.frame
                            XCTAssertGreaterThanOrEqual(rect.x, 0)
                            XCTAssertGreaterThanOrEqual(rect.y, 0)
                            XCTAssertLessThanOrEqual(rect.x + rect.width, layout.width)
                            XCTAssertLessThanOrEqual(rect.y + rect.height, layout.height)
                            XCTAssertGreaterThanOrEqual(min(rect.width, rect.height), 44)
                        }
                    }
                }
            }
        }
    }

    func testToolbarContactsDoNotStealSlotsOrInterruptAnExistingCarGesture() throws {
        let picture = try XCTUnwrap(stage.pictureRect(videoWidth: 1920, videoHeight: 960))
        let dock = PreviewCapsule(in: stage, picture: picture)
        let controls = dock.relative(to: picture)
        XCTAssertEqual(controls.y, 303)
        let geometry = PreviewGeometry(
            containerWidth: picture.width, containerHeight: picture.height, videoWidth: 1920, videoHeight: 960
        )
        var mapper = PreviewTouchMapper()
        XCTAssertNil(
            mapper.map(fingerID: 1, phase: .began, x: 249, y: 325, in: geometry, excluding: controls))
        XCTAssertNil(mapper.map(fingerID: 1, phase: .moved, x: 150, y: 200, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 1, phase: .ended, x: 150, y: 200, in: geometry))
        XCTAssertEqual(mapper.activeContactCount, 0)
        let down = mapper.map(fingerID: 2, phase: .began, x: 150, y: 200, in: geometry, excluding: controls)
        XCTAssertEqual(down?.pointerID, 0)
        let end = mapper.map(fingerID: 2, phase: .ended, x: 249, y: 325, in: geometry, excluding: controls)
        XCTAssertEqual(end?.phase, .ended)
        XCTAssertEqual(mapper.activeContactCount, 0)
        let compact = dock.toggled().moved(dx: 1000, dy: -200, snap: true)
        let covered = compact.relative(to: picture)
        XCTAssertNil(
            mapper.map(
                fingerID: 3, phase: .began, x: covered.x + 20, y: covered.y + 12, in: geometry,
                excluding: covered))
        XCTAssertNotNil(
            mapper.map(fingerID: 4, phase: .began, x: 249, y: 325, in: geometry, excluding: covered))
    }
}
