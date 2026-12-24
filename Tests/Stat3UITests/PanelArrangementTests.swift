import AppKit
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model

/// In-place arrangement of the second level: whole rows move as one unit, a minus badge hides one
/// row, the last row cannot be removed, and every change is handed back for persistence.
@MainActor
final class PanelArrangementTests: XCTestCase {
    private typealias U = UITestSupport
    private let defaultCPUOrder = ["cpu.cores", "cpu.processes", "cpu.load", "cpu.uptime"]

    private func editingPanel(_ module: PopupModule = .cpu, snapshot: AppSnapshot = .empty, order: [String] = [], hidden: Set<String> = []) -> (view: ModulePanelView, commits: () -> [(order: [String], hidden: [String])]) {
        let view = U.modulePanel(module, snapshot: snapshot, hosted: true)
        var log: [(order: [String], hidden: [String])] = []
        view.onPanelRowsChange = { log.append(($0, $1)) }
        view.beginEditing(order: order, hidden: hidden)
        return (view, { log })
    }
    private func clickBadge(_ view: ModulePanelView, row: Int) { U.click(view, at: NSPoint(x: view.bounds.width - 15, y: view.rowFrame(row).minY + DS.Metrics.sectionTopPadding + 12), up: false) }
    private func drag(_ view: ModulePanelView, fromRow row: Int, toY y: CGFloat) { U.drag(view, from: NSPoint(x: 40, y: view.rowFrame(row).minY + DS.Metrics.sectionTopPadding + 10), to: NSPoint(x: 40, y: y)) }

    func testDragReorderMinusBadgeAndLastRowGuard() {
        let (view, commits) = editingPanel()
        XCTAssertEqual(view.rows.map(\.id), defaultCPUOrder)
        drag(view, fromRow: 0, toY: view.rowFrame(2).minY + DS.Metrics.sectionTopPadding + 2)
        XCTAssertTrue(view.rows.map(\.id) == ["cpu.processes", "cpu.cores", "cpu.load", "cpu.uptime"] && commits().count == 1 && commits().last?.order == ["cpu.processes", "cpu.cores", "cpu.load", "cpu.uptime"] && commits().last?.hidden == [])

        let (hideView, hideCommits) = editingPanel()
        clickBadge(hideView, row: 0)
        hideView.display()
        XCTAssertTrue(!hideView.rows.contains { $0.id == "cpu.cores" } && hideCommits().last?.hidden == ["cpu.cores"])
        for id in ["cpu.processes", "cpu.load"] {
            hideView.frame.size = hideView.preferredSize
            hideView.display()
            guard let index = hideView.rows.firstIndex(where: { $0.id == id }) else { return XCTFail("\(id) should still be visible") }
            clickBadge(hideView, row: index)
        }
        hideView.frame.size = hideView.preferredSize
        hideView.display()
        let before = hideCommits().count
        clickBadge(hideView, row: 0)
        XCTAssertTrue(hideView.rows.map(\.id) == ["cpu.uptime"] && hideCommits().count == before, "the last group must not be removable")
    }

    func testADynamicVolumeGroupMovesAsOneUnit() {
        let (view, commits) = editingPanel(.disk, snapshot: U.diskSnapshot())
        XCTAssertEqual(view.rows.map(\.id), ["disk.volume./", "disk.volume./Volumes/docking", "disk.activity", "disk.processes"])
        drag(view, fromRow: 0, toY: view.bounds.height - 1)
        XCTAssertEqual(view.rows.map(\.id), ["disk.activity", "disk.processes", "disk.volume./", "disk.volume./Volumes/docking"])
        // Unpopulated volume classes keep their slots while the three drawn groups take the new order.
        XCTAssertEqual(commits().last?.order, ["disk.activity", "disk.networkVolumes", "disk.removableVolumes", "disk.processes", "disk.volumes"])
    }

    func testLibraryRowDropsRestoreAtTargetIndexAndRefuseUnsupportedPayloads() {
        let payload = ControlLibraryDragPayload(kind: .row, id: "cpu.cores")
        let (view, commits) = editingPanel(order: defaultCPUOrder, hidden: ["cpu.cores"])
        XCTAssertEqual(view.rows.map(\.id), ["cpu.processes", "cpu.load", "cpu.uptime"])
        for (targetY, expectedOrder): (CGFloat, [String]) in [
            (view.rowFrame(0).minY + DS.Metrics.sectionTopPadding + 4, ["cpu.cores", "cpu.processes", "cpu.load", "cpu.uptime"]),
            (view.rowFrame(2).minY + 1, ["cpu.processes", "cpu.load", "cpu.cores", "cpu.uptime"]),
            (view.rowFrame(2).maxY + 10, ["cpu.processes", "cpu.load", "cpu.uptime", "cpu.cores"]),
        ] {
            view.beginEditing(order: defaultCPUOrder, hidden: ["cpu.cores"])
            XCTAssertTrue(view.acceptLibraryRowDrop(payload, at: NSPoint(x: 40, y: targetY)))
            XCTAssertTrue(view.rows.map(\.id) == expectedOrder && commits().last?.order == expectedOrder && commits().last?.hidden == [])
        }
        let noProcesses = U.modulePanel(.cpu, snapshot: .empty, settings: ModulePanelSettings(processCount: 0), hosted: true)
        noProcesses.beginEditing(order: [], hidden: [])
        XCTAssertFalse(noProcesses.acceptLibraryRowDrop(ControlLibraryDragPayload(kind: .row, id: "cpu.processes"), at: NSPoint(x: 40, y: 10)))
        XCTAssertFalse(U.popupContent(rows: [], isEditing: true).acceptLibraryDrop(payload, at: NSPoint(x: 20, y: 20)))
    }

    func testDynamicRemovalDragAbortLifecycleCleanupRestoreAndProcessCombine() throws {
        let (disk, diskCommits) = editingPanel(.disk, snapshot: U.diskSnapshot(includeSecondaryVolume: true))
        XCTAssertEqual(disk.rows.count, 4)
        U.sendMouse(.leftMouseDown, to: disk, flippedPoint: NSPoint(x: 40, y: disk.rowFrame(3).minY + DS.Metrics.sectionTopPadding + 10))
        XCTAssertEqual(disk.pressRow, 3)
        disk.update(U.diskSnapshot(includeSecondaryVolume: false))
        let target = NSPoint(x: 40, y: disk.rowFrame(1).minY + DS.Metrics.sectionTopPadding + 10)
        U.sendMouse(.leftMouseDragged, to: disk, flippedPoint: target)
        U.sendMouse(.leftMouseUp, to: disk, flippedPoint: target)
        XCTAssertTrue(disk.rows.map(\.id) == ["disk.volume./", "disk.activity", "disk.processes"] && disk.pressRow == nil && disk.draggingGroup == nil && diskCommits().isEmpty)

        let (view, _) = editingPanel()
        for rejected in [ControlLibraryDragPayload(kind: .card, id: "cpu.card"), ControlLibraryDragPayload(kind: .row, id: "memory.swap")] {
            view.libraryDropInsertion = 1
            XCTAssertTrue(!view.acceptLibraryRowDrop(rejected, at: NSPoint(x: 40, y: 20)) && view.libraryDropInsertion == nil)
        }
        view.libraryDropInsertion = 1
        view.concludeDragOperation(nil)
        XCTAssertNil(view.libraryDropInsertion)
        for cleanup: () -> Void in [{ view.endEditing() }, { view.beginEditing(order: [], hidden: []) }, { view.removeFromSuperview() }] {
            (view.pressRow, view.draggingGroup, view.libraryDropInsertion) = (0, "cpu.cores", 1)
            cleanup()
            XCTAssertTrue(view.pressRow == nil && view.draggingGroup == nil && view.libraryDropInsertion == nil)
        }

        var settings = ModulePanelSettings.default(for: .cpu)
        settings.hiddenRows = ["cpu.load"]
        let controller = PopupController()
        controller.dataSource.moduleSettings = { $0 == .cpu ? settings : .default(for: $0) }
        controller.onAction = { if case .updatePanelRows(.cpu, let order, let hidden) = $0 { (settings.rowOrder, settings.hiddenRows) = (order, Set(hidden)) } }
        controller.beginEditing(layout: U.popupLayout(modules: [.cpu]), snapshot: .empty, button: nil)
        defer { controller.close() }
        controller.content?.onSelectCard?(0)
        let secondary = try XCTUnwrap(controller.panels.secondaryView)
        XCTAssertTrue(secondary.isEditing && !secondary.rows.map(\.id).contains("cpu.load"))
        controller.addFromLibrary(ControlLibraryItem(kind: .row(id: "cpu.load", title: .localized("panel.load")), isApplied: false))
        XCTAssertTrue(secondary.rows.map(\.id).contains("cpu.load") && settings.hiddenRows.isEmpty)

        let pair = [ProcessSample(pid: 1, name: "worker", cpuFraction: 0.2, memoryBytes: 1_000), ProcessSample(pid: 2, name: "worker", cpuFraction: 0.3, memoryBytes: 2_000)]
        let procView = ModulePanelView(model: PanelCatalog.model(for: .cpu), snapshot: .empty, processes: pair, combineProcesses: true)
        procView.update(.empty)
        XCTAssertEqual(procView.processes?.count, 2, "snapshot-only tick must not re-combine existing processes")
        procView.update(.empty, processes: pair)
        XCTAssertEqual(procView.processes?.count, 1, "fresh process input must still be combined")
    }
}
