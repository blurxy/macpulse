import AppKit
import MacPulseCore
import SwiftUI

@MainActor
enum PanelProof {
    static func renderFleet(in destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let dashboard = Dashboard(configuration: Configuration())
        let reading = try MacmonReading.decode(Data("""
            {"temp":{"cpu_temp_avg":58,"gpu_temp_avg":47},"fans":[],"cpu_active_ratio":0.24,
             "gpu_usage":[0,0.1],"memory":{"ram_total":17179869184,"ram_usage":9663676416,
             "swap_total":0,"swap_usage":0}}
            """.utf8))
        dashboard.live.sample = SystemSample(reading: reading, thermal: .nominal)
        dashboard.live.loadAverage1m = 1.87
        dashboard.fleetDisk = DiskSpace(freeBytes: 26_000_000_000, totalBytes: 100_000_000_000)
        dashboard.fleet = try JSONDecoder().decode(FleetSnapshot.self, from: Data("""
            {"checkedAt":\(Date.now.timeIntervalSinceReferenceDate),"peers":[
                {"name":"Windows desktop","reachable":true,"summary":{
                    "cpu_temp_c":73,"gpu_temp_c":59,"load_1m":null,"cpu_busy_pct":12,
                    "free_ram_gb":18.6,"free_vram_gb":10.4,"disk_pct":41,
                    "slot_count":2,"slot_categories":{"gpu_model":1,"heavy_build":1}}},
                {"name":"Linux laptop","reachable":false,"summary":null}]}
            """.utf8))
        let live = LivePanel(dashboard: dashboard, openHistory: { _ in }, openSettings: {}, openClean: {},
                             quit: {}, resized: { _ in }, showingFleet: true)
        for scheme: ColorScheme in [.light, .dark] {
            try capture(live, scheme: scheme, named: "fleet", in: destination)
        }
    }

    static func capture(_ content: some View, scheme: ColorScheme, named name: String,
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
                                        bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
        rep.size = bounds.size
        host.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        let file = destination.appendingPathComponent("\(scheme == .dark ? "dark" : "light")-\(name).png")
        try png.write(to: file, options: .atomic)
    }
}
