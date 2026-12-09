import AppKit
import ImageIO
import MacPulseCore
import SwiftUI

@MainActor
enum CleanProof {
    static func render(in destination: URL) throws {
        let disk = DiskSpace(freeBytes: 15_600_000_000, totalBytes: 494_000_000_000)
        let sample = ScanSnapshot(coverage: .init(), volume: .init(disk: disk, mappedBytes: 182_100_000_000),
                                  map: [
                                    row("Local model weights", .aiModels, bytes: 38_400_000_000),
                                    row("Build and package caches", .developer, bytes: 21_700_000_000),
                                    row("Applications and app data", .appLeftovers, bytes: 14_800_000_000),
                                    row("User caches and logs", .systemData, bytes: 4_200_000_000)
                                  ], candidates: [
                                    kept("Local model weights", .aiModels, bytes: 4_600_000_000,
                                         reason: "The download source or current model activity could not be verified."),
                                    kept("Simulator runtime", .developer, bytes: 9_700_000_000,
                                         reason: "Review runtime removal in Xcode."),
                                    kept("Shared app settings", .appLeftovers, bytes: 2_100_000,
                                         reason: "A helper also uses these settings.")
                                  ])
        for scheme: ColorScheme in [.dark, .light] {
            for phase in CleanSession.Phase.allCases {
                let session = CleanSession(directory: destination, isolated: true)
                session.disk = disk
                session.phase = phase
                session.snapshot = [.results, .review, .done, .error].contains(phase) ? sample : nil
                session.progress = .init(category: .developer, entries: 12_841)
                session.operationProgress = .init(processed: 1, count: 3, bytes: 740_000_000, current: "Rotated update log")
                session.operation = .init(id: UUID(), moved: 3, skipped: 0, failed: 0, bytesTrashed: 1_420_000_000,
                                          freeBefore: disk.freeBytes, freeAtCompletion: disk.freeBytes,
                                          freeAfterSettling: disk.freeBytes, affectedCandidates: [], messages: [])
                if phase == .error { session.message = "The scan could not read one cache location. Try again to refresh the map." }
                try capture(session, scheme: scheme, named: phase.rawValue, in: destination, fixture: true)
            }
        }
    }

    static func renderLive(in destination: URL, data: URL) async throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let session = CleanSession(directory: data, isolated: true)
        session.open()
        session.scan()
        while session.phase == .scanning { try await Task.sleep(for: .milliseconds(100)) }
        guard let snapshot = session.snapshot, session.phase == .results else { throw CleanFailure.unavailable }

        let support = MacPulseData.directory
        let dashboard = Dashboard(configuration: (try? Configuration.load(
            from: support.appendingPathComponent("config.json"), createIfMissing: false)) ?? Configuration())
        if let data = try? Data(contentsOf: AgentState.url(in: support)),
           let state = try? JSONDecoder().decode(AgentState.self, from: data), state.isFresh(at: .now) {
            dashboard.live.sample = state.sample
            dashboard.live.history = [state.sample]
        }
        dashboard.live.agentHolds = try? SlotStore(directory: support).status()
        let live = LivePanel(dashboard: dashboard, openHistory: { _ in }, openSettings: {}, openClean: {},
                             quit: {}, resized: { _ in })
        for scheme: ColorScheme in [.dark, .light] {
            let appearance = scheme == .dark ? "dark" : "light"
            try captureView(live, scheme: scheme, named: "live", in: destination)
            session.homePage()
            try capture(session, scheme: scheme, named: "results", in: destination)
            session.showReview(.aiModels)
            try capture(session, scheme: scheme, named: "review", in: destination)
            session.homePage()
            session.browse(.advanced)
            try capture(session, scheme: scheme, named: "advanced", in: destination)
            try compare(appearance, in: destination)
        }
        session.advanced.refresh(.memory)
        while session.advanced.pageInProgress != nil { try await Task.sleep(for: .milliseconds(100)) }

        let categories = CleanCategory.allCases.map { category -> [String: Any] in
            let rows = snapshot.candidates.filter { $0.category == category }
            let kept = Dictionary(grouping: rows.filter { !$0.selectable }, by: \.evidence)
            return ["category": category.rawValue, "eligible_bytes": snapshot.candidateBytes(in: category),
                    "held_reasons": kept.mapValues { $0.count },
                    "visible_bytes": snapshot.map.filter { $0.category == category }.reduce(0) { $0 + $1.size.allocated }]
        }
        let homeTrashAccess = CleanRelease.canInspectHomeTrash()
        let liveRows = snapshot.candidates.filter(\.qualifiesForLiveMove)
        var moveButtonEnabled = false
        if homeTrashAccess, let first = liveRows.first {
            // Render the production selection gate in an offscreen window. The
            // scan and its journal stay in the separate proof data directory.
            let review = CleanSession(directory: data, isolated: false)
            review.snapshot = snapshot
            review.showReview(first.category)
            review.toggle(first)
            moveButtonEnabled = review.canMoveSelection
            try capture(review, scheme: .dark, named: "live-selected", in: destination)
            try compare("dark", pages: ["results", "live-selected"], named: "live-enabled-dark", in: destination)
        }

        let memory = CleanPhase2Summary.read(.memory, in: data)
        let report: [String: Any] = [
            "categories": categories, "partial": snapshot.coverage.partial,
            "home_trash_access": homeTrashAccess, "live_eligible_count": liveRows.count,
            "move_button_enabled": moveButtonEnabled, "headline_bytes": snapshot.candidateBytes,
            "visited_entries": snapshot.coverage.entriesVisited,
            "memory_review": ["status": memory.status.rawValue, "process_count": memory.observation?.reviewedCount ?? 0]
        ]
        let encoded = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try encoded.write(to: data.appendingPathComponent("live-proof.json"), options: .atomic)
    }

    static func renderV2(in destination: URL, data: URL, fixtureHome: URL? = nil) async throws {
        let files = FileManager.default
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        try files.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let session = CleanSession(directory: data, isolated: true)
        if let fixtureHome {
            let snapshot = try await CleanScanner(home: fixtureHome, directory: data).scan()
            try CleanSummary(snapshot: snapshot).publish(in: data)
            session.snapshot = snapshot
            for category in [CleanCategory.aiModels, .developer] {
                session.showReview(category)
                try capture(session, scheme: .dark, named: category.rawValue, in: destination,
                            fixture: true, fixtureReviewHome: fixtureHome)
            }
            try compare("dark", pages: ["ai_models", "developer"], named: "dark-storage-review", in: destination)
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        session.scan()
        while session.phase == .scanning { try await Task.sleep(for: .milliseconds(100)) }
        guard let snapshot = session.snapshot else { throw CleanFailure.unavailable }
        let scanSeconds = ProcessInfo.processInfo.systemUptime - started
        let fixture = data.appendingPathComponent("Example")
        let example: ScanSnapshot?
        if files.fileExists(atPath: fixture.path) {
            example = try await CleanScanner(home: fixture, directory: data).scan()
        } else {
            example = nil
        }
        for scheme: ColorScheme in [.dark, .light] {
            session.phase = .idle
            session.showsDiskAccess = true
            try capture(session, scheme: scheme, named: "disk-access", in: destination, fixture: true)
            session.showsDiskAccess = false
            session.phase = .results
            session.snapshot = snapshot
            try capture(session, scheme: scheme, named: "results", in: destination, fixture: true)
            if let example {
                session.snapshot = example
                session.browse(.largeFiles)
                try capture(session, scheme: scheme, named: "large-files", in: destination, fixture: true)
                session.homePage()
            }
        }
        let dataReport: [String: Any] = [
            "mapped": snapshot.volume.mappedBytes,
            "headline": snapshot.candidateBytes,
            "rules": snapshot.reclaimableByRule,
            "largeReviewed": snapshot.largeFiles.count,
            "hubSharedStorage": snapshot.map.first { $0.title == "Hugging Face shared blobs" }?.size.allocated ?? 0,
            "hubRowsWithSharedStorage": snapshot.candidates.filter { $0.sharedBytes > 0 }.count,
            "categories": CleanCategory.allCases.reduce(into: [String: Int64]()) { result, category in
                result[category.rawValue] = snapshot.candidateBytes(in: category)
            },
            "coverage": snapshot.coverage.reasons.map(\.rawValue).sorted(),
            "walkStatus": snapshot.canContinue ? "paused" : "complete",
            "entriesVisited": snapshot.coverage.entriesVisited,
            "scanSeconds": scanSeconds,
            "trash": snapshot.trashBytes.map { $0 as Any } ?? NSNull(),
            "fullDiskAccess": snapshot.fullDiskAccess
        ]
        let encoded = try JSONSerialization.data(withJSONObject: dataReport, options: [.prettyPrinted, .sortedKeys])
        try encoded.write(to: data.appendingPathComponent("clean-v2-readonly.json"), options: .atomic)
    }

    private static func capture(_ session: CleanSession, scheme: ColorScheme, named name: String, in destination: URL,
                                fixture: Bool = false, fixtureReviewHome: URL? = nil) throws {
        try captureView(CleanView(session: session, goLive: {}, expand: {}, renderingFixture: fixture,
                                  fixtureReviewHome: fixtureReviewHome),
                        scheme: scheme, named: name, in: destination)
    }

    private static func captureView(_ content: some View, scheme: ColorScheme, named name: String,
                                    in destination: URL) throws {
        let view = content.environment(\.colorScheme, scheme).frame(width: PanelTheme.width, height: PanelTheme.height)
        let bounds = NSRect(x: 0, y: 0, width: PanelTheme.width, height: PanelTheme.height)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        defer { window.close() }
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 760, pixelsHigh: 1180,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                        bitsPerPixel: 0) else { throw CleanFailure.unavailable }
        rep.size = bounds.size
        host.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CleanFailure.unavailable }
        let file = destination.appendingPathComponent("\(scheme == .dark ? "dark" : "light")-\(name).png")
        try png.write(to: file, options: .atomic)
    }

    private static func compare(_ appearance: String, pages: [String] = ["live", "results", "review", "advanced"],
                                named: String? = nil, in directory: URL) throws {
        let width = Int(PanelTheme.width) * 2
        let height = Int(PanelTheme.height) * 2
        guard let context = CGContext(data: nil, width: width * pages.count, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CleanFailure.unavailable
        }
        for (index, page) in pages.enumerated() {
            let file = directory.appendingPathComponent("\(appearance)-\(page).png")
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CleanFailure.unavailable }
            context.draw(image, in: CGRect(x: width * index, y: 0, width: width, height: height))
        }
        guard let capture = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: capture).representation(using: .png, properties: [:])
        else { throw CleanFailure.unavailable }
        let file = (named ?? "\(appearance)-comparison") + ".png"
        try png.write(to: directory.appendingPathComponent(file), options: .atomic)
    }

    private static func row(_ name: String, _ category: CleanCategory, bytes: Int64) -> CleanMapRow {
        .init(url: URL(fileURLWithPath: "/fixture/" + category.rawValue),
              title: name, category: category, size: .init(allocated: bytes, logical: bytes, exclusive: 0),
              entries: 100, partial: false)
    }

    private static func kept(_ name: String, _ category: CleanCategory, bytes: Int64, reason: String) -> CleanCandidate {
        .kept(category: category, title: name, owner: category.title, url: URL(fileURLWithPath: "/fixture/" + name),
              size: .init(allocated: bytes, logical: bytes, exclusive: 0), evidence: reason)
    }
}
