# MacPulse Fleet reader build report

The menu bar pill opens **Live**, which now has **Fleet** in its header alongside **Clean**. A dedicated page gives the cards and resource bars the full popover width and keeps them in reach without scrolling through local sensors. The page reuses the Live panel’s header, footer, cards, colors, typography, and the existing status pill entry point.

The Mac appears first, followed by peers in `fleet.json` order. MCP sorts the peers separately using the Fleet rank. A failed probe replaces its summary with an unreachable entry. The local card can show **Waiting for a fresh sample**. Its temperature line says **GPU** because Apple Silicon uses integrated graphics. Remote cards use the reference view’s **dGPU** label for a supplied GPU temperature. CPU dots use the shared MacPulse palette with 70 °C for warm and the configured temperature trigger for hot.

## Changed files

- `Sources/MacPulseCore/FleetReader.swift` polls peers, parses bounded HTTP replies, and publishes peer snapshots. `FleetSummary.swift` reuses the server’s wire model for both directions and validates and ranks incoming readings.
- `Sources/MacPulseCore/FleetConfiguration.swift`, `FleetProtocol.swift`, `FleetServer.swift`, and `FleetSocket.swift` retain the configured peers and share the listener’s WhoIs, nonblocking socket, and deadline helpers with the reader.
- `Sources/MacPulse/Monitor.swift` schedules app-side polls and updates the dashboard and `Sources/MacPulseCore/AgentState.swift`. `Sources/macpulse-mcp/Server.swift` serves the ranked published data for both tools.
- `Sources/MacPulse/FleetView.swift`, `LivePanel.swift`, `Presentation.swift`, and `Theme.swift` add the Fleet page, local readings, and temperature colors.
- `Sources/MacPulse/PanelProof.swift`, `CleanProof.swift`, and `main.swift` share the existing offscreen capture path and add the synthetic Fleet fixture command. `scripts/bundle.sh` updates the existing Local Network usage description for two-way Fleet.
- `Tests/MacPulseCoreTests/FleetReaderTests.swift`, `README.md`, `docs/fleet-macos.md`, and `proof/fleet/` contain coverage, setup, and visual evidence.

## Verification

`swift build` succeeded. The full `swift test` run executed 116 XCTest cases, with 115 passes, zero failures, and one existing opt-in native Trash test skipped. All eight new Fleet reader tests passed.

| Test | Verified behavior |
| --- | --- |
| `testHTTPResponseParsingAndExactSizeCap` | HTTP/1.0 and HTTP/1.1 success with Windows null load, exact 4 KiB acceptance, and rejection of non-success, malformed, truncated, extra, or unsupported responses |
| `testMetricRangesAndSlotCounts` | Inclusive metric bounds, nulls, type errors, slot totals, oversized counts, and unexpected fields |
| `testRankUsesBusyThenLoadAndNeutralDefaults` | CPU busy precedence, load fallback, null load and temperature handling, stable config order for the view, and expired results suppressed |
| `testStableIDMismatchAndMissingAddressNeverConnect` | Numeric-IP identity lookup, no transport on a mismatch, and unreachable entries for placeholders |
| `testOversizeSocketReadIsRejectedIncludingAfterAValidSummary` | Production socket reader accepts the exact cap and rejects a trailing byte |
| `testSlowPeersTimeOutConcurrentlyWhileTheThirdPeerStaysLive` | Two stalled streams share a polling round of about two seconds while a third returns live |
| `testPollReplacesAFormerlyLivePeerWhenRepliesFail` | A 401, invalid JSON, or an invalid metric clears the prior reading |
| `testAgentStateAndBothMCPToolsOnlyPublishSanitizedFleetResults` | Older state decodes, a completed poll publishes immediately, both tools return ranked peers, and an echoed synthetic token stays out of state, tool output, and Fleet logs |

The production SwiftUI panel was rendered with a fixed local sample, a live Windows-like peer with null load, and an unreachable peer. Both images were inspected at the 380 × 590 pt display size. The stored PNGs are 760 × 1180 px.

- [Light Fleet](../proof/fleet/light-fleet.png)
- [Dark Fleet](../proof/fleet/dark-fleet.png)

To reproduce from the checkout, run `swift build` followed by `.build/debug/MacPulse --render-fleet-fixtures "$PWD/proof/fleet"`.

## Signed-app verification

The app uses the existing Local Network permission and Tailscale WhoIs CLI. The existing summary wire format and required Content-Length framing apply. Peer response tests use fixture transports and local socket pairs.

On the signed app, open **Fleet** and confirm that the paired Windows host comes back live with **CPU busy**, the peer without an address stays **Not reachable**, and both MCP tools report the same peer states. Confirm an inbound reader can still read the Mac if its listener is enabled. The worktree pass left the installed app and live Fleet configuration untouched.
