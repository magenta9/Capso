import CoreGraphics
import Foundation
import Testing
@testable import CaptureKit

@Suite("Selection snapping to visible windows")
struct SelectionSnapWindowsTests {
    @Test("An empty snapshot still offers all four display edges in local points")
    func displayEdges() {
        let display = CGRect(x: -1440, y: -180, width: 1440, height: 900)
        let edges = SelectionSnapWindows(selectable: []).edges(in: display, excluding: [])

        #expect(edges.count == 4)
        #expect(edges.contains(.init(source: .display, side: .minXEdge, position: 0, span: 0...900)))
        #expect(edges.contains(.init(source: .display, side: .maxXEdge, position: 1440, span: 0...900)))
        #expect(edges.contains(.init(source: .display, side: .minYEdge, position: 0, span: 0...1440)))
        #expect(edges.contains(.init(source: .display, side: .maxYEdge, position: 900, span: 0...1440)))
    }

    @Test("A window across offset displays contributes only original sides with clipped spans")
    func crossDisplayEdges() {
        let snapshot = SelectionSnapWindows(selectable: [
            window(1, CGRect(x: -180.5, y: -90.5, width: 400, height: 300)),
        ])
        let left = CGRect(x: -1440, y: -180, width: 1440, height: 900)
        let right = CGRect(x: 0, y: 0, width: 1600, height: 960)

        let leftEdges = snapshot.edges(in: left, excluding: []).filter { $0.source == .window(1) }
        #expect(leftEdges.count == 3)
        #expect(leftEdges.contains(.init(source: .window(1), side: .minXEdge, position: 1259.5, span: 510.5...810.5)))
        #expect(leftEdges.contains(.init(source: .window(1), side: .minYEdge, position: 510.5, span: 1259.5...1440)))
        #expect(leftEdges.contains(.init(source: .window(1), side: .maxYEdge, position: 810.5, span: 1259.5...1440)))

        let rightEdges = snapshot.edges(in: right, excluding: []).filter { $0.source == .window(1) }
        #expect(rightEdges.count == 2)
        #expect(rightEdges.contains(.init(source: .window(1), side: .maxXEdge, position: 219.5, span: 750.5...960)))
        #expect(rightEdges.contains(.init(source: .window(1), side: .minYEdge, position: 750.5, span: 0...219.5)))
    }

    @Test("Nearer windows split the back window's edges and only spans of at least 24 pt survive")
    func orderedOcclusion() {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let snapshot = SelectionSnapWindows(selectable: [
            window(1, CGRect(x: 40, y: 150, width: 160, height: 100)),
            window(2, CGRect(x: 124, y: 0, width: 140, height: 120)),
            window(3, CGRect(x: 244, y: 0, width: 232.5, height: 120)),
            window(4, CGRect(x: 100, y: 50, width: 400, height: 400)),
            window(5, CGRect(x: 200, y: 200, width: 160, height: 160)),
        ])
        let edges = snapshot.edges(in: display, excluding: [])

        #expect(edges.contains(.init(source: .window(1), side: .maxXEdge, position: 200, span: 250...350)))
        let left = edges.filter { $0.source == .window(4) && $0.side == .minXEdge }
        #expect(left.map(\.span) == [50...250, 350...450])
        let top = edges.filter { $0.source == .window(4) && $0.side == .maxYEdge }
        #expect(top.map(\.span) == [100...124])
        #expect(!edges.contains { $0.source == .window(5) })
        #expect(edges.contains(.init(source: .display, side: .maxYEdge, position: 500, span: 0...600)))
    }

    @Test("Flush menu bars, docks and adjacent windows leave shared boundaries visible")
    func touchingWindows() {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let document = window(4, CGRect(x: 100, y: 25, width: 400, height: 405))
        let menu = Int(CGWindowLevelForKey(.mainMenuWindow))
        let dock = Int(CGWindowLevelForKey(.dockWindow))
        for overlap: CGFloat in [0, 0.5] {
            let snapshot = SelectionSnapWindows(selectable: [
                window(1, CGRect(x: 0, y: 0, width: 600, height: 25 + overlap), layer: menu),
                window(2, CGRect(x: 0, y: 430 - overlap, width: 600, height: 70), layer: dock),
                window(3, CGRect(x: 0, y: 150, width: 100 + overlap, height: 100)),
                document,
            ])
            let edges = snapshot.edges(in: display, excluding: []).filter { $0.source == .window(4) }
            #expect(edges.contains { $0.side == .maxYEdge } == (overlap == 0))
            #expect(edges.contains { $0.side == .minYEdge } == (overlap == 0))
            let left = edges.filter { $0.side == .minXEdge }.map(\.span)
            #expect(left == (overlap == 0 ? [70...475] : [70.5...250, 350...474.5]))
        }
    }

    @Test("Menus and floating panels only occlude, and excluded windows have no effect")
    func layersAndExclusions() {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let snapshot = SelectionSnapWindows(selectable: [
            window(1, display),
            window(2, CGRect(x: 0, y: 0, width: 600, height: 30), layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
            window(3, CGRect(x: 250, y: 100, width: 150, height: 170), layer: 27),
            window(4, CGRect(x: 100, y: 0, width: 220, height: 400)),
        ])

        let edges = snapshot.edges(in: display, excluding: [1]).filter { $0.source != .display }
        #expect(edges.allSatisfy { $0.source == .window(4) })
        #expect(!edges.contains { $0.side == .maxYEdge })
        #expect(edges.filter { $0.side == .maxXEdge }.map(\.span) == [100...230, 400...470])

        let withoutPanel = snapshot.edges(in: display, excluding: [1, 3])
        #expect(withoutPanel.contains(.init(source: .window(4), side: .maxXEdge, position: 320, span: 100...470)))
        #expect(snapshot.selectable.map(\.id) == [1, 2, 3, 4])
    }

    @Test("Invalid display bounds provide no geometry")
    func invalidDisplays() {
        let snapshot = SelectionSnapWindows(selectable: [
            window(1, CGRect(x: 10, y: 20, width: 200, height: 300)),
        ])
        let invalid: [CGRect] = [
            .zero, .null, .infinite,
            CGRect(x: 0, y: 0, width: 0, height: 400),
            CGRect(x: 0, y: 0, width: -600, height: 400),
            CGRect(x: CGFloat.nan, y: 0, width: 600, height: 400),
            CGRect(x: 0, y: 0, width: 600, height: CGFloat.infinity),
        ]
        for display in invalid {
            #expect(snapshot.edges(in: display, excluding: []).isEmpty)
        }
    }

    @Test("Invalid, off-screen and transparent system windows neither contribute nor hide edges")
    func ignoredWindows() {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let document = window(10, CGRect(x: 100, y: 50, width: 400, height: 300))
        let ignored = [
            window(kCGNullWindowID, display),
            window(1, .infinite),
            window(2, CGRect(x: 0, y: 0, width: CGFloat.nan, height: 400)),
            window(3, CGRect(x: 300, y: 0, width: -150, height: 400)),
            window(4, CGRect(x: 600, y: 0, width: 200, height: 400)),
            window(5, display, layer: -1),
            WindowInfo(id: 6, title: "", appName: "Preview", frame: display, isOnScreen: false),
            WindowInfo(
                id: 7, title: "", appName: "Dock", appBundleIdentifier: "com.apple.dock",
                frame: display, windowLayer: 20
            ),
            WindowInfo(id: 8, title: "", appName: "Dock", frame: display, windowLayer: 20),
        ]
        for other in ignored {
            let edges = SelectionSnapWindows(selectable: [other, document]).edges(in: display, excluding: [])
            #expect(edges.count == 8)
            #expect(edges.filter { $0.source == .window(10) }.count == 4)
        }
    }

    @Test("A single window list supplies the original hover order and omits invisible or system overlays")
    func snapshotCandidates() {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let entries = [
            entry(1, display, owner: "Dock", layer: 20),
            entry(6, display, owner: "Dock", layer: 20, sharing: .none),
            entry(7, display, owner: "WindowManager", layer: 20, sharing: .none),
            entry(2, display, alpha: 0),
            entry(3, display, onScreen: false),
            entry(
                4, CGRect(x: 0, y: 0, width: 600, height: 30),
                owner: "Window Server", layer: Int(CGWindowLevelForKey(.mainMenuWindow))
            ),
            entry(8, CGRect(x: 50, y: 100, width: 140, height: 60), owner: "Window Server", layer: 101),
            entry(5, CGRect(x: 100, y: 0, width: 300, height: 350)),
        ]
        var lookups = 0
        func lookup(_ pid: pid_t) -> (String?, String?)? {
            lookups += 1
            switch pid {
            case 1: return ("com.apple.dock", "Dock")
            case 4, 8: return nil
            default: return ("com.apple.Preview", "Preview")
            }
        }
        let snapshot = ContentEnumerator.selectionWindowsSnapshot(from: entries, lookup: lookup)
        #expect(snapshot.selectable.map(\.id) == [4, 5])
        #expect(snapshot.selectable.map(\.title) == ["Window Server", "Preview"])
        #expect(lookups == 4)
        let edges = snapshot.edges(in: display, excluding: []).filter { $0.source != .display }
        #expect(edges.count == 4)
        #expect(edges.allSatisfy { $0.source == .window(5) })
        #expect(edges.filter { $0.side == .minXEdge }.map(\.span) == [150...340, 400...470])
    }

    @Test(
        "A notification obscures only the portion of a document edge under its banner",
        arguments: [CGWindowSharingType.readOnly, .none]
    )
    func notificationBanner(sharing: CGWindowSharingType) {
        let display = CGRect(x: -1440, y: -180, width: 1440, height: 900)
        let entries = [
            entry(
                2, CGRect(x: -360, y: -80, width: 344, height: 80),
                owner: "NotificationCenter", layer: 101, sharing: sharing
            ),
            entry(1, display, owner: "", layer: 20),
            entry(3, CGRect(x: -980, y: -140, width: 900, height: 700)),
        ]
        var lookups = 0
        func lookup(_ pid: pid_t) -> (String?, String?)? {
            lookups += 1
            switch pid {
            case 1: return ("com.apple.dock", "Dock")
            case 2:
                return ("com.apple.notificationcenterui", "Notification Center")
            default: return ("com.apple.Preview", "Preview")
            }
        }
        let snapshot = ContentEnumerator.selectionWindowsSnapshot(from: entries, lookup: lookup)
        #expect(snapshot.selectable.map(\.id) == [3])
        #expect(lookups == (sharing == .none ? 2 : 3))
        let edges = snapshot.edges(in: display, excluding: []).filter { $0.source != .display }
        #expect(edges.allSatisfy { $0.source == .window(3) })
        #expect(edges.filter { $0.side == .maxXEdge }.map(\.span) == [160...720, 800...860])
        #expect(edges.filter { $0.side == .minXEdge }.map(\.span) == [160...860])
    }

    @Test("Excluded capture UI is neither selectable nor an occluder")
    func excludedCaptureUI() {
        let display = CGRect(x: 0, y: 0, width: 800, height: 600)
        let document = CGRect(x: 120, y: 100, width: 500, height: 400)
        let snapshot = ContentEnumerator.selectionWindowsSnapshot(from: [
            entry(1, display, layer: 10),
            entry(2, display, sharing: .none),
            entry(3, document),
        ], excluding: [1, 2]) { pid in
            #expect(pid == 3)
            return ("app.preview", "Preview")
        }
        #expect(snapshot.selectable.map(\.id) == [3])
        #expect(snapshot.edges(in: display, excluding: []).filter { $0.source == .window(3) }.count == 4)
    }

    @Test("Injected Dock and unidentified panels occlude the document even when Capso's overlay is excluded")
    func injectedPanels() {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let snapshot = SelectionSnapWindows(selectable: [
            WindowInfo(id: 1, title: "", appName: "Capso", frame: display, windowLayer: 1000),
            WindowInfo(
                id: 2, title: "", appName: "",
                frame: CGRect(x: 180, y: 660, width: 120, height: 100), windowLayer: 27
            ),
            WindowInfo(
                id: 3, title: "", appName: "Dock",
                frame: CGRect(x: 420, y: 720, width: 420, height: 80), windowLayer: 20
            ),
            window(4, CGRect(x: 100, y: 80, width: 800, height: 670)),
        ])
        #expect(snapshot.edges(in: display, excluding: []).allSatisfy { $0.source == .display })
        let edges = snapshot.edges(in: display, excluding: [1]).filter { $0.source != .display }
        #expect(edges.allSatisfy { $0.source == .window(4) })
        #expect(edges.filter { $0.side == .minYEdge }.map(\.span) == [100...180, 300...420, 840...900])
        #expect(snapshot.selectable.map(\.id) == [1, 2, 3, 4])
    }

    @Test(
        "High third-party windows occlude without joining hover results or querying protected PIDs",
        arguments: [CGWindowSharingType.readOnly, .none]
    )
    func highLayerOcclusion(sharing: CGWindowSharingType) {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let layer = Int(CGWindowLevelForKey(.screenSaverWindow))
        let document = entry(4, CGRect(x: 100, y: 50, width: 400, height: 400))
        var lookups = 0
        func lookup(_ pid: pid_t) -> (String?, String?)? {
            lookups += 1
            return (pid == 1 ? "com.apple.dock" : "test.document", "App")
        }
        let snapshot = ContentEnumerator.selectionWindowsSnapshot(from: [
            entry(1, display, owner: sharing == .none ? "Dock" : "", layer: layer, sharing: sharing),
            entry(2, CGRect(x: 0, y: 150, width: 200, height: 100), layer: layer, sharing: sharing),
            entry(3, display, layer: layer + 1, sharing: sharing),
            entry(5, display, layer: layer + 1, alpha: 0),
            document,
        ], lookup: lookup)

        #expect(snapshot.selectable.map(\.id) == [4])
        if sharing == .none { #expect(lookups == 1) }
        #expect(snapshot.edges(in: display, excluding: []).allSatisfy { $0.source == .display })
        let edges = snapshot.edges(in: display, excluding: [3]).filter { $0.source == .window(4) }
        #expect(edges.filter { $0.side == .minXEdge }.map(\.span) == [50...250, 350...450])
        #expect(edges.filter { $0.side == .maxXEdge }.map(\.span) == [50...450])
    }

    @Test("Small and protected windows obscure only lower windows without becoming selectable or querying PIDs")
    func occlusionOnlyWindows() {
        let display = CGRect(x: 0, y: 0, width: 600, height: 500)
        let entries = [
            entry(1, CGRect(x: 80, y: 0, width: 150, height: 80)),
            entry(2, CGRect(x: 60, y: 150, width: 80, height: 50)),
            entry(3, CGRect(x: 380, y: 180, width: 140, height: 100), sharing: .none),
            entry(4, CGRect(x: 280, y: 320, width: 180, height: 15)),
            entry(5, CGRect(x: 100, y: 50, width: 300, height: 400)),
            entry(6, display, sharing: .none),
        ]
        var lookups = 0
        func lookup(_ pid: pid_t) -> (String?, String?)? {
            lookups += 1
            return ("com.apple.Preview", "Preview")
        }
        let snapshot = ContentEnumerator.selectionWindowsSnapshot(from: entries, lookup: lookup)
        #expect(snapshot.selectable.map(\.id) == [1, 5])
        #expect(lookups == 2)
        let edges = snapshot.edges(in: display, excluding: []).filter { $0.source != .display }
        #expect(edges.allSatisfy { $0.source == .window(1) || $0.source == .window(5) })
        #expect(edges.filter { $0.source == .window(1) }.count == 4)
        let back = edges.filter { $0.source == .window(5) }
        #expect(back.filter { $0.side == .minXEdge }.map(\.span) == [50...300, 350...420])
        #expect(back.filter { $0.side == .maxXEdge }.map(\.span) == [50...165, 180...220, 320...450])

        let unblocked = snapshot.edges(in: display, excluding: [2, 3, 4])
        #expect(unblocked.contains(.init(source: .window(5), side: .maxXEdge, position: 400, span: 50...450)))
    }

    private func window(_ id: CGWindowID, _ frame: CGRect, layer: Int = 0) -> WindowInfo {
        WindowInfo(id: id, title: "Document", appName: "Preview", frame: frame, windowLayer: layer)
    }

    private func entry(
        _ id: CGWindowID, _ frame: CGRect, owner: String = "Preview", layer: Int = 0,
        alpha: Double = 1, onScreen: Bool = true, sharing: CGWindowSharingType = .readOnly
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerName as String: owner,
            kCGWindowOwnerPID as String: id,
            kCGWindowBounds as String: frame.dictionaryRepresentation,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowIsOnscreen as String: onScreen,
            kCGWindowSharingState as String: sharing.rawValue,
        ]
    }
}
