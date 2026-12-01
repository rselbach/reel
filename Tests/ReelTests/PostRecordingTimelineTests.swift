import AVFoundation
import CoreGraphics
import XCTest

@testable import Reel

final class PostRecordingTimelineTests: XCTestCase {
    func testRejectsInvalidSourceDurations() {
        for tc in [0.0, -1, .infinity, .nan] {
            XCTAssertNil(TimelineEdit(sourceDuration: tc))
        }
    }

    func testSplitsClipsInSourceOrderWithoutChangingOutput() throws {
        let initialID = UUID()
        let middleID = UUID()
        let finalID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 12, initialClipID: initialID))

        XCTAssertEqual(edit.splitClip(at: 8, rightClipID: finalID), finalID)
        XCTAssertEqual(edit.splitClip(at: 2, rightClipID: middleID), middleID)

        XCTAssertEqual(edit.clips.map(\.id), [initialID, middleID, finalID])
        XCTAssertEqual(
            edit.clips.map(\.span),
            [
                TimelineSpan(start: 0, end: 2),
                TimelineSpan(start: 2, end: 8),
                TimelineSpan(start: 8, end: 12),
            ]
        )
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 0, end: 12)])
        XCTAssertFalse(edit.hasMeaningfulChanges)
    }

    func testRejectsInvalidSplitsAndSplitsInsideDeletedClips() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let middleID = try XCTUnwrap(edit.splitClip(at: 4))
        XCTAssertNotNil(edit.splitClip(at: 6))
        XCTAssertTrue(edit.deleteClip(id: middleID))

        for tc in [Double.nan, -1, 0, 4, 4.01, 10, 11] {
            XCTAssertNil(edit.splitClip(at: tc), "time \(tc)")
        }
    }

    func testDeletingSplitClipsHandlesStartMiddleAndEndEdits() throws {
        let startID = UUID()
        let middleID = UUID()
        let endID = UUID()

        var startEdit = try makeThreeClipEdit(
            initialID: startID,
            middleID: middleID,
            endID: endID
        )
        XCTAssertTrue(startEdit.deleteClip(id: startID))
        XCTAssertEqual(startEdit.keptRanges, [TimelineSpan(start: 2, end: 10)])

        var middleEdit = try makeThreeClipEdit(
            initialID: startID,
            middleID: middleID,
            endID: endID
        )
        XCTAssertTrue(middleEdit.deleteClip(id: middleID))
        XCTAssertEqual(
            middleEdit.keptRanges,
            [TimelineSpan(start: 0, end: 2), TimelineSpan(start: 8, end: 10)]
        )

        var endEdit = try makeThreeClipEdit(
            initialID: startID,
            middleID: middleID,
            endID: endID
        )
        XCTAssertTrue(endEdit.deleteClip(id: endID))
        XCTAssertEqual(endEdit.keptRanges, [TimelineSpan(start: 0, end: 8)])
    }

    func testRestoresOnlySelectedDeletedClip() throws {
        let startID = UUID()
        let middleID = UUID()
        let endID = UUID()
        var edit = try makeThreeClipEdit(
            initialID: startID,
            middleID: middleID,
            endID: endID
        )
        XCTAssertTrue(edit.deleteClip(id: startID))
        XCTAssertTrue(edit.deleteClip(id: endID))

        edit.restoreClip(id: startID)

        XCTAssertEqual(edit.deletedClips.map(\.id), [endID])
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 0, end: 8)])
    }

    func testRejectsDeletingTheLastRetainedClip() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let rightID = try XCTUnwrap(edit.splitClip(at: 5))
        let leftID = try XCTUnwrap(edit.clips.first?.id)

        XCTAssertTrue(edit.deleteClip(id: leftID))
        XCTAssertFalse(edit.deleteClip(id: rightID))
        XCTAssertEqual(edit.editedDuration, 5)
    }

    func testTrimmingAnEndDeletesFootageBeyondItAndGivesItBackWhenMovedOut() throws {
        let initialID = UUID()
        let trimmedID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: initialID))

        edit.trim(.start, to: 2, trimmedClipID: trimmedID)
        XCTAssertEqual(edit.clips.map(\.id), [trimmedID, initialID])
        XCTAssertEqual(edit.deletedClips.map(\.span), [TimelineSpan(start: 0, end: 2)])
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 2, end: 10)])
        XCTAssertTrue(edit.hasMeaningfulChanges)

        edit.trim(.start, to: 1)
        XCTAssertEqual(edit.clips.map(\.id), [trimmedID, initialID])
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 1, end: 10)])

        edit.trim(.end, to: 7, trimmedClipID: trimmedID)
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 1, end: 7)])
        XCTAssertEqual(edit.clips.last?.span, TimelineSpan(start: 7, end: 10))

        edit.trim(.start, to: 0)
        edit.trim(.end, to: 10)
        XCTAssertEqual(edit.clips.map(\.id), [initialID])
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 0, end: 10)])
        XCTAssertFalse(edit.hasMeaningfulChanges)
    }

    func testTrimmingThroughSplitsKeepsLaterClipsAndTakesWholeDeletedClips() throws {
        let initialID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: initialID))
        let secondID = try XCTUnwrap(edit.splitClip(at: 2))
        let deletedID = try XCTUnwrap(edit.splitClip(at: 4))
        let lastID = try XCTUnwrap(edit.splitClip(at: 6))
        XCTAssertTrue(edit.deleteClip(id: deletedID))

        var throughSecond = edit
        throughSecond.trim(.start, to: 3)
        XCTAssertEqual(throughSecond.clips.dropFirst().map(\.id), [secondID, deletedID, lastID])
        XCTAssertEqual(
            throughSecond.keptRanges,
            [TimelineSpan(start: 3, end: 4), TimelineSpan(start: 6, end: 10)]
        )

        var intoDeleted = edit
        intoDeleted.trim(.start, to: 5)
        XCTAssertEqual(
            intoDeleted.clips.map(\.span),
            [TimelineSpan(start: 0, end: 6), TimelineSpan(start: 6, end: 10)]
        )
        XCTAssertEqual(intoDeleted.clips.last?.id, lastID)

        var fromTheEnd = edit
        fromTheEnd.trim(.end, to: 5)
        XCTAssertEqual(fromTheEnd.clips.map(\.id).prefix(2), [initialID, secondID])
        XCTAssertEqual(fromTheEnd.keptRanges, [TimelineSpan(start: 0, end: 4)])
        XCTAssertEqual(fromTheEnd.deletedClips.map(\.span), [TimelineSpan(start: 4, end: 10)])
    }

    func testTrimsKeepTheMinimumDurationAndIgnoreInvalidTimes() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))

        edit.trim(.start, to: 4)
        XCTAssertEqual(edit.trimLimit(for: .end), 4.5, accuracy: 0.0001)
        edit.trim(.end, to: 1)
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 4, end: 4.5)])
        XCTAssertEqual(edit.trimLimit(for: .start), 4, accuracy: 0.0001)

        var lateStart = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        lateStart.trim(.start, to: 20)
        XCTAssertEqual(lateStart.editedDuration, TimelineEdit.minimumDuration, accuracy: 0.0001)

        let unchanged = lateStart
        for tc in [Double.nan, .infinity, -.infinity] {
            lateStart.trim(.start, to: tc)
            lateStart.trim(.end, to: tc)
        }
        XCTAssertEqual(lateStart, unchanged)
    }

    func testTrimsSnapToClipEdgesInsteadOfLeavingSlivers() throws {
        let initialID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: initialID))
        let secondID = try XCTUnwrap(edit.splitClip(at: 2))

        for tc in [1.97, 2.02] {
            var trimmed = edit
            trimmed.trim(.start, to: tc)
            XCTAssertEqual(trimmed.keptRanges, [TimelineSpan(start: 2, end: 10)], "time \(tc)")
            XCTAssertEqual(trimmed.clips.last?.id, secondID, "time \(tc)")
        }

        var nearZero = edit
        nearZero.trim(.start, to: 0.03)
        XCTAssertEqual(nearZero, edit)

        var nearEnd = edit
        nearEnd.trim(.end, to: 9.98)
        XCTAssertEqual(nearEnd, edit)
    }

    func testTrimOnlyMergesDeletedClipsWhenTheKeptFootageChanges() throws {
        let initialID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: initialID))
        let secondID = try XCTUnwrap(edit.splitClip(at: 2))
        XCTAssertNotNil(edit.splitClip(at: 4))
        XCTAssertTrue(edit.deleteClip(id: initialID))
        XCTAssertTrue(edit.deleteClip(id: secondID))

        var untouched = edit
        untouched.trim(.start, to: 4)
        XCTAssertEqual(untouched, edit)

        edit.trim(.start, to: 3)
        XCTAssertEqual(edit.clips.first?.id, initialID)
        XCTAssertEqual(edit.clips.first?.span, TimelineSpan(start: 0, end: 3))
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 3, end: 10)])

        edit.restoreClip(id: initialID)
        XCTAssertEqual(edit.keptRanges, [TimelineSpan(start: 0, end: 10)])
    }

    func testHistoryUndoesAndRedoesEachEditInOrder() throws {
        let original = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        var split = original
        let clipID = try XCTUnwrap(split.splitClip(at: 4))
        var deleted = split
        XCTAssertTrue(deleted.deleteClip(id: clipID))

        var history = TimelineHistory()
        XCTAssertFalse(history.canUndo)
        history.record(from: original, to: split)
        history.record(from: split, to: deleted)
        history.record(from: deleted, to: deleted)

        XCTAssertEqual(history.undo(from: deleted), split)
        XCTAssertEqual(history.undo(from: split), original)
        XCTAssertNil(history.undo(from: original))
        XCTAssertEqual(history.redo(from: original), split)
        XCTAssertEqual(history.redo(from: split), deleted)
        XCTAssertNil(history.redo(from: deleted))

        XCTAssertEqual(history.undo(from: deleted), split)
        var trimmed = split
        trimmed.trim(.start, to: 1)
        history.record(from: split, to: trimmed)
        XCTAssertFalse(history.canRedo)
        XCTAssertEqual(history.undo(from: trimmed), split)
    }

    func testHistoryUndoesAQuickRunOfChangesToOneZoomSceneAsOneStep() throws {
        let original = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        var zoomed = original
        let sceneID = try zoomed.addZoomScene(span: TimelineSpan(start: 1, end: 3))
        let start = Date(timeIntervalSinceReferenceDate: 0)

        var history = TimelineHistory()
        history.record(from: original, to: zoomed, at: start)

        var dragged = zoomed
        for (index, x) in [0.2, 0.3, 0.4].enumerated() {
            let previous = dragged
            try dragged.setZoomFocalPoint(try XCTUnwrap(UnitPoint2D(x: x, y: 0.5)), for: sceneID)
            history.record(from: previous, to: dragged, at: start.addingTimeInterval(0.3 * Double(index + 1)))
        }

        let afterPause = dragged
        try dragged.setZoomFocalPoint(try XCTUnwrap(UnitPoint2D(x: 0.9, y: 0.5)), for: sceneID)
        history.record(from: afterPause, to: dragged, at: start.addingTimeInterval(3))

        var resized = dragged
        try resized.setZoomSettings(
            ZoomSceneSettings(level: ZoomSceneSettings.Level(scale: 2), transitionSpeed: .normal),
            for: sceneID
        )
        history.record(from: dragged, to: resized, at: start.addingTimeInterval(3.2))

        XCTAssertEqual(history.undo(from: resized), dragged)
        XCTAssertEqual(history.undo(from: dragged), afterPause)
        XCTAssertEqual(history.undo(from: afterPause), zoomed)
        XCTAssertEqual(history.undo(from: zoomed), original)
        XCTAssertFalse(history.canUndo)
    }

    func testHistoryPopsRedundantEntryWhenCoalescedAdjustmentReturnsToOrigin() throws {
        let original = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        var zoomed = original
        let sceneID = try zoomed.addZoomScene(span: TimelineSpan(start: 1, end: 3))
        let start = Date(timeIntervalSinceReferenceDate: 0)

        var history = TimelineHistory()
        history.record(from: original, to: zoomed, at: start)

        var moved = zoomed
        try moved.setZoomFocalPoint(try XCTUnwrap(UnitPoint2D(x: 0.8, y: 0.5)), for: sceneID)
        history.record(from: zoomed, to: moved, at: start.addingTimeInterval(0.2))

        var returned = moved
        try returned.setZoomFocalPoint(.center, for: sceneID)
        history.record(from: moved, to: returned, at: start.addingTimeInterval(0.4))

        XCTAssertEqual(returned, zoomed)
        XCTAssertEqual(history.undo(from: returned), original)
        XCTAssertFalse(history.canUndo)

        // A subsequent drag after returning to origin starts a fresh undo step.
        var freshHistory = TimelineHistory()
        freshHistory.record(from: zoomed, to: moved, at: start)
        freshHistory.record(from: moved, to: returned, at: start.addingTimeInterval(0.2))
        XCTAssertFalse(freshHistory.canUndo)
        freshHistory.record(from: returned, to: moved, at: start.addingTimeInterval(0.4))
        XCTAssertTrue(freshHistory.canUndo)
        XCTAssertEqual(freshHistory.undo(from: moved), zoomed)
    }

    func testMappingsCrossDeletedClipBoundaries() throws {
        let initialID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: initialID))
        let clipFromOne = try XCTUnwrap(edit.splitClip(at: 1))
        let clipFromThree = try XCTUnwrap(edit.splitClip(at: 3))
        let clipFromFive = try XCTUnwrap(edit.splitClip(at: 5))
        let clipFromNine = try XCTUnwrap(edit.splitClip(at: 9))
        XCTAssertTrue(edit.deleteClip(id: initialID))
        XCTAssertTrue(edit.deleteClip(id: clipFromThree))
        XCTAssertTrue(edit.deleteClip(id: clipFromNine))

        let editedToSource: [Double: Double] = [0: 1, 1.5: 2.5, 2: 5, 6: 9]
        for (tc, want) in editedToSource {
            XCTAssertEqual(try XCTUnwrap(edit.sourceTime(forEditedTime: tc)), want, accuracy: 0.0001)
        }

        let sourceToEdited: [Double: Double] = [1: 0, 2.5: 1.5, 5: 2, 9: 6]
        for (tc, want) in sourceToEdited {
            XCTAssertEqual(try XCTUnwrap(edit.editedTime(forSourceTime: tc)), want, accuracy: 0.0001)
        }
        XCTAssertNil(edit.editedTime(forSourceTime: 3))
        XCTAssertNil(edit.editedTime(forSourceTime: 4))
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: 0), 1)
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: 4), 5)
        XCTAssertNil(edit.playableSourceTime(atOrAfter: 9.1))
        // Kept: 1–3 and 5–9.
        let backward: [Double: Double] = [10: 9, 9: 9, 6: 6, 4: 3, 3: 3, 2: 2, 1: 1]
        for (tc, want) in backward {
            XCTAssertEqual(edit.playableSourceTime(atOrBefore: tc), want, "time \(tc)")
        }
        XCTAssertNil(edit.playableSourceTime(atOrBefore: 0.5))
        XCTAssertEqual(edit.clipID(at: 1), clipFromOne)
        XCTAssertEqual(edit.clipID(at: 5), clipFromFive)
    }

    func testTimelineScaleMapsSourceTimeAndDragDistance() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let unedited = TimelineScale(edit: edit, width: 400)
        XCTAssertEqual(unedited.position(2.5), 100)
        XCTAssertEqual(unedited.sourceTime(at: 500), 10)
        XCTAssertEqual(unedited.width(for: TimelineSpan(start: 2, end: 5)), 120, accuracy: 0.0001)

        _ = try XCTUnwrap(edit.splitClip(at: 2))
        _ = try XCTUnwrap(edit.splitClip(at: 6))
        let middle = try XCTUnwrap(edit.clipID(at: 4))
        XCTAssertTrue(edit.deleteClip(id: middle))

        // The deleted 4 seconds get a quarter of their 160 points; the kept
        // 6 seconds share the other 360.
        let scale = TimelineScale(edit: edit, width: 400)
        let positions: [Double: CGFloat] = [0: 0, 1: 60, 2: 120, 4: 140, 6: 160, 8: 280, 10: 400]
        for (tc, want) in positions {
            XCTAssertEqual(scale.position(tc), want, accuracy: 0.0001, "time \(tc)")
            XCTAssertEqual(scale.sourceTime(at: want), tc, accuracy: 0.0001, "position \(want)")
        }
        XCTAssertEqual(scale.width(for: TimelineSpan(start: 2, end: 6)), 40, accuracy: 0.0001)
        XCTAssertEqual(scale.translatedSourceTime(origin: 1, translation: 80), 4, accuracy: 0.0001)
        XCTAssertEqual(scale.sourceTime(at: -20), 0)
    }

    func testTimelineScaleKeepsShortDeletedClipsClickable() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 100))
        let deleted = try XCTUnwrap(edit.splitClip(at: 99))
        XCTAssertTrue(edit.deleteClip(id: deleted))

        let wide = TimelineScale(edit: edit, width: 1000)
        XCTAssertEqual(wide.width(for: TimelineSpan(start: 99, end: 100)), 10, accuracy: 0.0001)

        _ = try XCTUnwrap(edit.splitClip(at: 50))
        let half = try XCTUnwrap(edit.clipID(at: 75))
        XCTAssertTrue(edit.deleteClip(id: half))
        let scale = TimelineScale(edit: edit, width: 1000)
        XCTAssertEqual(scale.width(for: TimelineSpan(start: 50, end: 99)), 122.5, accuracy: 0.0001)
        XCTAssertEqual(scale.width(for: TimelineSpan(start: 99, end: 100)), 10, accuracy: 0.0001)
    }

    func testTimelineThumbnailCountAndSampleTimesFollowQuantizedWidth() {
        XCTAssertEqual(PostRecordingTimelineMath.thumbnailCount(forWidth: 200), 3)
        XCTAssertEqual(PostRecordingTimelineMath.thumbnailCount(forWidth: 288), 3)
        XCTAssertEqual(PostRecordingTimelineMath.thumbnailCount(forWidth: 289), 4)
        XCTAssertEqual(PostRecordingTimelineMath.thumbnailCount(forWidth: 10_000), 24)
        XCTAssertEqual(
            PostRecordingTimelineMath.thumbnailSampleTimes(duration: 12, count: 4),
            [1.5, 4.5, 7.5, 10.5]
        )
        XCTAssertEqual(PostRecordingTimelineMath.thumbnailSampleTimes(duration: 12, count: 0), [])
        XCTAssertEqual(PostRecordingTimelineMath.formattedTime(65.49), "1:05.4")
        XCTAssertEqual(PostRecordingTimelineMath.formattedTime(.nan), "0:00.0")
        XCTAssertEqual(PostRecordingTimelineMath.formattedTime(65.49, showHundredths: true), "1:05.49")
        XCTAssertEqual(PostRecordingTimelineMath.formattedTime(.nan, showHundredths: true), "0:00.00")
    }

    func testRulerTickIntervalAndSnappingChooseReadableSteps() throws {
        XCTAssertEqual(PostRecordingTimelineMath.rulerTickInterval(duration: 10, width: 800), 1)
        XCTAssertEqual(PostRecordingTimelineMath.rulerTickInterval(duration: 120, width: 400), 30)

        let edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let scale = TimelineScale(edit: edit, width: 500)
        // 50pt per second; 6pt threshold is 0.12s.
        XCTAssertEqual(
            PostRecordingTimelineMath.snappedTime(4.95, candidates: [0, 5, 10], scale: scale),
            5.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PostRecordingTimelineMath.snappedTime(4.5, candidates: [0, 5, 10], scale: scale),
            4.5,
            accuracy: 0.0001
        )
    }

    func testPreferredClipSelectionAfterSplitSelectsIsolatedMiddleClip() throws {
        var leftThenRight = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let firstRight = try XCTUnwrap(leftThenRight.splitClip(at: 2))
        XCTAssertEqual(leftThenRight.preferredClipSelectionAfterSplit(rightClipID: firstRight), firstRight)
        let secondRight = try XCTUnwrap(leftThenRight.splitClip(at: 6))
        // Middle clip is 2..6 (the left side of the second split, which kept firstRight's ID).
        XCTAssertEqual(leftThenRight.preferredClipSelectionAfterSplit(rightClipID: secondRight), firstRight)

        var rightThenLeft = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let tailID = try XCTUnwrap(rightThenLeft.splitClip(at: 6))
        XCTAssertEqual(rightThenLeft.preferredClipSelectionAfterSplit(rightClipID: tailID), tailID)
        let middleID = try XCTUnwrap(rightThenLeft.splitClip(at: 2))
        XCTAssertEqual(rightThenLeft.preferredClipSelectionAfterSplit(rightClipID: middleID), middleID)
    }

    func testHistoryDescribesActionsAndRevertToOriginalResetsEdits() throws {
        let original = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        var history = TimelineHistory()

        var split = original
        let cutID = try XCTUnwrap(split.splitClip(at: 3))
        history.record(from: original, to: split)
        XCTAssertEqual(history.undoActionName, "Split Clip")

        var deleted = split
        XCTAssertTrue(deleted.deleteClip(id: cutID))
        history.record(from: split, to: deleted)
        XCTAssertEqual(history.undoActionName, "Delete Clip")

        var zoomed = deleted
        let zoomID = try zoomed.addZoomScene(span: TimelineSpan(start: 1, end: 2))
        history.record(from: deleted, to: zoomed)
        XCTAssertEqual(history.undoActionName, "Add Zoom")

        var moved = zoomed
        try moved.resizeZoomScene(id: zoomID, to: TimelineSpan(start: 1.5, end: 2.5))
        history.record(from: zoomed, to: moved)
        XCTAssertEqual(history.undoActionName, "Move Zoom")

        let reverted = moved.revertedToOriginal()
        XCTAssertFalse(reverted.hasMeaningfulChanges)
        XCTAssertEqual(reverted.clips.count, 1)
        XCTAssertTrue(reverted.zoomScenes.isEmpty)
        history.record(from: moved, to: reverted, actionName: "Revert to Original")
        XCTAssertEqual(history.undoActionName, "Revert to Original")

        XCTAssertEqual(history.undo(from: reverted), moved)
        XCTAssertEqual(history.redoActionName, "Revert to Original")
        XCTAssertEqual(history.undoActionName, "Move Zoom")
    }

    func testEditedTimeSkipsDeletedClipsAndClampsToTheEdit() throws {
        let initialID = UUID()
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 20, initialClipID: initialID))
        XCTAssertNotNil(edit.splitClip(at: 1))
        let deletedMiddleID = try XCTUnwrap(edit.splitClip(at: 5))
        XCTAssertNotNil(edit.splitClip(at: 10))
        let deletedEndID = try XCTUnwrap(edit.splitClip(at: 19))
        XCTAssertTrue(edit.deleteClip(id: initialID))
        XCTAssertTrue(edit.deleteClip(id: deletedMiddleID))
        XCTAssertTrue(edit.deleteClip(id: deletedEndID))

        XCTAssertEqual(
            try XCTUnwrap(
                PostRecordingTimelineMath.sourceTimeBySkipping(
                    fromSourceTime: 4,
                    seconds: 3,
                    edit: edit
                )),
            12,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(
                PostRecordingTimelineMath.sourceTimeBySkipping(
                    fromSourceTime: 11,
                    seconds: -3,
                    edit: edit
                )),
            3,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(
                PostRecordingTimelineMath.sourceTimeBySkipping(
                    fromSourceTime: 1,
                    seconds: -5,
                    edit: edit
                )),
            1,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(
                PostRecordingTimelineMath.sourceTimeBySkipping(
                    fromSourceTime: 18,
                    seconds: 5,
                    edit: edit
                )),
            19,
            accuracy: 0.0001
        )
    }

    func testBackwardSteppingCrossesDeletedMiddleClipsWithoutSnappingBack() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let deletedID = try XCTUnwrap(edit.splitClip(at: 2))
        _ = try XCTUnwrap(edit.splitClip(at: 5))
        XCTAssertTrue(edit.deleteClip(id: deletedID))

        let frame = 1.0 / 30.0
        let fromRightEdge = try XCTUnwrap(
            PostRecordingTimelineMath.sourceTimeBySkipping(
                fromSourceTime: 5.0,
                seconds: -frame,
                edit: edit
            )
        )
        XCTAssertEqual(fromRightEdge, 2.0 - frame, accuracy: 1e-9)
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: fromRightEdge), fromRightEdge)

        let fromLeftEdge = try XCTUnwrap(
            PostRecordingTimelineMath.sourceTimeBySkipping(
                fromSourceTime: 2.0,
                seconds: -frame,
                edit: edit
            )
        )
        XCTAssertEqual(fromLeftEdge, 2.0 - frame, accuracy: 1e-9)
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: fromLeftEdge), fromLeftEdge)

        let voiceOverFromRightEdge = try XCTUnwrap(
            PostRecordingTimelineMath.sourceTimeBySkipping(
                fromSourceTime: 5.0,
                seconds: -1.0,
                edit: edit
            )
        )
        XCTAssertEqual(voiceOverFromRightEdge, 1.0, accuracy: 1e-9)
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: voiceOverFromRightEdge), voiceOverFromRightEdge)

        let voiceOverFromHalfSecondPast = try XCTUnwrap(
            PostRecordingTimelineMath.sourceTimeBySkipping(
                fromSourceTime: 5.5,
                seconds: -1.0,
                edit: edit
            )
        )
        XCTAssertEqual(voiceOverFromHalfSecondPast, 1.5, accuracy: 1e-9)
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: voiceOverFromHalfSecondPast), voiceOverFromHalfSecondPast)

        var cursor = 5.0 + frame
        cursor = try XCTUnwrap(
            PostRecordingTimelineMath.sourceTimeBySkipping(fromSourceTime: cursor, seconds: -frame, edit: edit)
        )
        XCTAssertEqual(cursor, 5.0, accuracy: 1e-9)
        cursor = try XCTUnwrap(
            PostRecordingTimelineMath.sourceTimeBySkipping(fromSourceTime: cursor, seconds: -frame, edit: edit)
        )
        XCTAssertEqual(cursor, 2.0 - frame, accuracy: 1e-9)
        XCTAssertEqual(edit.playableSourceTime(atOrAfter: cursor), cursor)
    }

    func testTimelineSelectionTracksExistingClips() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let clipID = try XCTUnwrap(edit.splitClip(at: 4))

        XCTAssertEqual(TimelineSelection.clip(clipID).validated(for: edit), .clip(clipID))
        XCTAssertTrue(edit.deleteClip(id: clipID))
        XCTAssertEqual(TimelineSelection.clip(clipID).validated(for: edit), .clip(clipID))
        XCTAssertEqual(TimelineSelection.clip(UUID()).validated(for: edit), .none)
    }

    func testMeaningfulChangeTracksDeletedClipsButNotSplits() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        let clipID = try XCTUnwrap(edit.splitClip(at: 4))

        XCTAssertFalse(edit.hasMeaningfulChanges)
        XCTAssertTrue(edit.deleteClip(id: clipID))
        XCTAssertTrue(edit.hasMeaningfulChanges)
        edit.restoreClip(id: clipID)
        XCTAssertFalse(edit.hasMeaningfulChanges)
    }

    func testTrimmingNearMinimumDurationNeverCreatesUndecodableSlivers() throws {
        var startTrim = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        _ = try XCTUnwrap(startTrim.splitClip(at: 0.52))
        let tailID = try XCTUnwrap(startTrim.splitClip(at: 0.99))
        XCTAssertTrue(startTrim.deleteClip(id: tailID))

        startTrim.trim(.start, to: 0.49)
        for clip in startTrim.clips {
            XCTAssertGreaterThanOrEqual(clip.span.duration, TimelineEdit.minimumClipDuration)
        }
        let encodedStart = try SavedTimelineEdit.encode(startTrim)
        let decodedStart = try XCTUnwrap(SavedTimelineEdit.decode(encodedStart, sourceDuration: 10))
        XCTAssertEqual(decodedStart.keptRanges, startTrim.keptRanges)

        let headID = UUID()
        var endTrim = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: headID))
        _ = try XCTUnwrap(endTrim.splitClip(at: 9.01))
        _ = try XCTUnwrap(endTrim.splitClip(at: 9.48))
        XCTAssertTrue(endTrim.deleteClip(id: headID))

        endTrim.trim(.end, to: 9.51)
        for clip in endTrim.clips {
            XCTAssertGreaterThanOrEqual(clip.span.duration, TimelineEdit.minimumClipDuration)
        }
        let encodedEnd = try SavedTimelineEdit.encode(endTrim)
        let decodedEnd = try XCTUnwrap(SavedTimelineEdit.decode(encodedEnd, sourceDuration: 10))
        XCTAssertEqual(decodedEnd.keptRanges, endTrim.keptRanges)
    }

    func testSavedTimelineEditRoundTripsMinimumDurationCutWithoutFloatDrift() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 5.0))
        let cutID = try XCTUnwrap(edit.splitClip(at: 0.1))
        _ = try XCTUnwrap(edit.splitClip(at: 0.4))
        XCTAssertTrue(edit.deleteClip(id: cutID))
        edit.trim(.end, to: 0)

        let data = try SavedTimelineEdit.encode(edit)
        let decoded = try XCTUnwrap(SavedTimelineEdit.decode(data, sourceDuration: 5.0))
        XCTAssertEqual(decoded.keptRanges.count, edit.keptRanges.count)
        XCTAssertEqual(decoded.editedDuration, TimelineEdit.minimumDuration, accuracy: 1e-6)
    }

    func testSavedTimelineEditClampsEdgeTouchingZoomAndRejectsMalformedClips() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10.0))
        try edit.addZoomScene(span: TimelineSpan(start: 8.0, end: 10.0))
        let data = try SavedTimelineEdit.encode(edit)

        let restored = try XCTUnwrap(SavedTimelineEdit.decode(data, sourceDuration: 9.98))
        XCTAssertEqual(restored.zoomScenes.count, 1)
        XCTAssertEqual(restored.zoomScenes[0].span.start, 8.0, accuracy: 1e-9)
        XCTAssertEqual(restored.zoomScenes[0].span.end, 9.98, accuracy: 1e-9)

        let malformedPayloads = [
            "empty clips": #"{"version":1,"sourceDuration":10,"clips":[],"zoomScenes":[]}"#,
            "non-zero start":
                #"{"version":1,"sourceDuration":10,"clips":[{"start":1,"end":10,"isDeleted":false}],"zoomScenes":[]}"#,
            "short end":
                #"{"version":1,"sourceDuration":10,"clips":[{"start":0,"end":9,"isDeleted":false}],"zoomScenes":[]}"#,
            "gap between clips":
                #"{"version":1,"sourceDuration":10,"#
                + #""clips":[{"start":0,"end":4,"isDeleted":false},{"start":5,"end":10,"isDeleted":false}],"#
                + #""zoomScenes":[]}"#,
        ]
        for (name, json) in malformedPayloads {
            XCTAssertNil(SavedTimelineEdit.decode(Data(json.utf8), sourceDuration: 10), name)
        }
    }

    @MainActor
    func testVideoExporterJoinsKeptRangesInOrderForBothPresets() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Reel-Troy-Middle-Cut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Could not remove video export fixture: \(error)")
            }
        }

        let sourceURL = directory.appendingPathComponent("Greendale-source.mp4")
        try await Self.writeColorFixture(to: sourceURL)

        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 3))
        let middleID = try XCTUnwrap(edit.splitClip(at: 0.75))
        XCTAssertNotNil(edit.splitClip(at: 2.25))
        XCTAssertTrue(edit.deleteClip(id: middleID))

        let cases = [
            "passthrough": VideoExportQuality.source,
            "1080p": VideoExportQuality.p1080,
            "720p": VideoExportQuality.p720,
        ]
        for (name, quality) in cases {
            let outputURL = directory.appendingPathComponent("Greendale-edited-\(name).mp4")
            try await VideoEditExporter.export(
                sourceURL: sourceURL,
                outputURL: outputURL,
                quality: quality,
                edit: edit
            )

            let asset = AVURLAsset(url: outputURL)
            let duration = CMTimeGetSeconds(try await asset.load(.duration))
            XCTAssertEqual(duration, 1.5, accuracy: 0.1, name)

            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let first = try await Self.sampledColor(from: generator, at: 0.25)
            let second = try await Self.sampledColor(from: generator, at: 1)
            XCTAssertGreaterThan(Int(first.red), Int(first.blue) + 40, name)
            XCTAssertGreaterThan(Int(second.blue), Int(second.red) + 40, name)
        }
    }

    @MainActor
    func testVideoExporterReportsProgressAndStopsWhenCancelled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Reel-Abed-Export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Could not remove video export fixture: \(error)")
            }
        }
        let sourceURL = directory.appendingPathComponent("Greendale-source.mp4")
        try await Self.writeColorFixture(to: sourceURL)
        let edit = try XCTUnwrap(TimelineEdit(sourceDuration: 3))

        var progress: [Double] = []
        try await VideoEditExporter.export(
            sourceURL: sourceURL,
            outputURL: directory.appendingPathComponent("Greendale-720p.mp4"),
            quality: .p720,
            edit: edit,
            onProgress: { progress.append($0) }
        )
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(progress, progress.sorted())
        XCTAssertTrue(progress.allSatisfy { (0...1).contains($0) })

        let cancelledURL = directory.appendingPathComponent("Greendale-cancelled.mp4")
        let export = Task { @MainActor in
            try await VideoEditExporter.export(
                sourceURL: sourceURL,
                outputURL: cancelledURL,
                quality: .p720,
                edit: edit
            )
        }
        export.cancel()
        do {
            try await export.value
            XCTFail("A cancelled export should not finish")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledURL.path()))
        }
    }

    private func makeThreeClipEdit(
        initialID: UUID,
        middleID: UUID,
        endID: UUID
    ) throws -> TimelineEdit {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10, initialClipID: initialID))
        XCTAssertEqual(edit.splitClip(at: 8, rightClipID: endID), endID)
        XCTAssertEqual(edit.splitClip(at: 2, rightClipID: middleID), middleID)
        return edit
    }

    private static func writeColorFixture(to outputURL: URL) async throws {
        let width = 96
        let height = 54
        let frameRate: Int32 = 30
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 30],
            ]
        )
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(input) else {
            throw VideoFixtureError.failed("Cannot add fixture video input")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw VideoFixtureError.failed(writer.error?.localizedDescription ?? "Cannot start fixture writer")
        }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<90 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(1))
            }
            let color: FixtureColor
            switch frame {
            case 0..<30:
                color = FixtureColor(red: 255, green: 0, blue: 0)
            case 30..<60:
                color = FixtureColor(red: 0, green: 255, blue: 0)
            default:
                color = FixtureColor(red: 0, green: 0, blue: 255)
            }
            let pixelBuffer = try makePixelBuffer(width: width, height: height, color: color)
            let time = CMTime(value: Int64(frame), timescale: frameRate)
            guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                throw VideoFixtureError.failed(writer.error?.localizedDescription ?? "Cannot append fixture frame")
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw VideoFixtureError.failed(writer.error?.localizedDescription ?? "Cannot finish fixture writer")
        }
    }

    private static func makePixelBuffer(width: Int, height: Int, color: FixtureColor) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw VideoFixtureError.failed("Cannot create fixture pixel buffer")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw VideoFixtureError.failed("Fixture pixel buffer has no base address")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            for column in 0..<width {
                let offset = row * bytesPerRow + column * 4
                bytes[offset] = color.blue
                bytes[offset + 1] = color.green
                bytes[offset + 2] = color.red
                bytes[offset + 3] = 255
            }
        }
        return pixelBuffer
    }

    private static func sampledColor(from generator: AVAssetImageGenerator, at seconds: Double) async throws
        -> FixtureColor
    {
        let frame = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        var bytes = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        try bytes.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: 1,
                    height: 1,
                    bitsPerComponent: 8,
                    bytesPerRow: 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else {
                throw VideoFixtureError.failed("Cannot create fixture color context")
            }
            context.draw(frame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return FixtureColor(red: bytes[0], green: bytes[1], blue: bytes[2])
    }
}

private struct FixtureColor: Sendable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8
}

private enum VideoFixtureError: LocalizedError, Sendable {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message):
            return message
        }
    }
}
