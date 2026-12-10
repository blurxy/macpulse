# MacPulse Fleet v1 build report

Implemented the Fleet summary contract at OmarchyPulse revision `855ff68`. MacPulse reads `fleet.json` at app startup. With an absent file or a null bind it adds no listener, process, or timer. An enabled listener binds the configured local tailnet address. It admits up to eight requests at a time and gives each one two seconds for the request, Tailscale WhoIs lookup, and response.

## Files changed

| File | Change |
| --- | --- |
| `Sources/MacPulseCore/FleetConfiguration.swift` | Validates the config file and schema, numeric tailnet endpoints, peer IDs, and credentials. Parses the WhoIs identity. |
| `Sources/MacPulseCore/FleetProtocol.swift` | Enforces HTTP framing and routes, checks the bearer token with Darwin's `timingsafe_bcmp`, verifies the peer identity, and encodes the v1 response. |
| `Sources/MacPulseCore/FleetServer.swift` | Binds to the validated address, serves one request per connection, runs the bounded WhoIs command, and reads current slot categories. |
| `Sources/MacPulse/Monitor.swift` | Starts and stops the app-owned listener and passes it the existing sensor and disk readings. |
| `Sources/MacPulseCore/SystemReading.swift` | Decodes the optional CPU active ratio from the existing macmon stream. |
| `Tests/MacPulseCoreTests/FleetTests.swift` | Covers file and schema validation, request parsing, token and identity checks, JSON mapping, and the response path. |
| `README.md`, `docs/fleet-macos.md` | Document opt-in configuration, the macOS bind behavior, and pairing. |

## Verification

- `swift build -c release` succeeded with Swift 6.4.2 in 42.70 seconds. The build emitted the existing Sendable warning in `CleanAdvancedViews.swift`.
- `swift test` reported 107 passed, one skipped, and zero failures out of 108. The skipped test qualifies the native Trash adapter and is opt-in. All 14 Fleet tests passed.
- The unit-level responder smoke test exercised HTTP 200, 401, 404, 405, and 503, along with the exact response framing and the transport-peer identity check. It used synthetic requests and WhoIs output and opened no tailnet port.
- The MacPulse MCP heavy-build slot was claimed with the verification process PID and released after both commands.
- The response encoder contains only the nine v1 keys and the two category counts. Raw sensor payloads, slot records, file paths, process data, and WhoIs output stay local.

## Metric choices and scope

MacPulse uses macmon's aggregate active ratio for whole-machine `cpu_busy_pct` and scales it to 0–100. Sensor versions without that reading produce null. Free RAM uses sampled total minus used RAM in GiB. Disk percentage uses the existing home-volume check, and slot counts use the shared store's active holds. The app has no one-minute load sample, and Apple silicon uses unified memory, so `load_1m` and `free_vram_gb` are null. This reads the existing stream without changing its cadence. [macmon CPU metric definitions](https://github.com/vladkens/macmon/blob/main/readme.md#active-and-scaled-ratios)

Live pairing, real interface binding, and runtime CPU measurements were outside this verification pass. The listener is inactive without an explicit bind configuration.

## Pairing handoff

Put the Mac file at `~/Library/Application Support/MacPulse/fleet.json` or inside the app's `--data-directory`. Use a regular file owned by the app user, mode `0600`, up to 16 KiB. Set `bind` to the Mac's local numeric tailnet address and chosen port. Under `peers`, add the Omarchy node's `name`, `node_id` from `Node.StableID`, and a fresh 64-character hex `inbound_token`.

In the Omarchy Fleet config, set the Mac peer's stable `node_id` and tailnet `address` with that port. Copy the Mac entry's inbound token to this peer's `outbound_token` on Omarchy. Apply the scoped firewall rule and tailnet grant for the port, restart the configured services, and check the Mac card in the OmarchyPulse Fleet panel. [macOS pairing details](fleet-macos.md)
