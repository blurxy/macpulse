import AppKit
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
                let view = CleanView(session: session, goLive: {}, expand: {}, renderingFixture: true)
                    .environment(\.colorScheme, scheme)
                    .frame(width: 380, height: 590)
                let bounds = NSRect(x: 0, y: 0, width: 380, height: 590)
                let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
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
                window.close()
                let file = destination.appendingPathComponent("\(scheme == .dark ? "dark" : "light")-\(phase.rawValue).png")
                try png.write(to: file, options: .atomic)
            }
        }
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
