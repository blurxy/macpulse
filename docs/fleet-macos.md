# Pulse Fleet on macOS

Open **Fleet** from the **Live** panel in the MacPulse menu bar. The Mac appears first, followed by peers in configuration order. Each card shows the CPU temperature, slots, disk use, and one-minute load where available. Windows peers can report **CPU busy** instead of load. The bars under **Room for the next job** compare free VRAM or, when VRAM is unavailable, free RAM.

## Read another machine

1. In the peer's Fleet configuration, enable its summary listener and authorize the Mac's Tailscale stable node ID with a fresh 64-character hex inbound token.
2. In the Mac's `~/Library/Application Support/MacPulse/fleet.json`, add an entry like the one below. Replace the node ID, address, and placeholder token with the peer's details. The Mac's outbound token is the inbound token you created on the peer.
3. Keep both files user-owned with mode `0600`. Restart each app after saving its configuration. Open **Fleet** on the Mac and look for the peer's current metrics.

```json
{
  "bind": null,
  "peers": [
    {
      "name": "Build desktop",
      "node_id": "nExampleDesktop",
      "address": "100.64.0.2:47735",
      "outbound_token": "<64-character hex token>"
    },
    { "name": "Spare laptop" }
  ]
}
```

An omitted or null `bind` leaves the listener disabled and allows outbound polling. An absent file leaves polling and serving disabled. A name-only entry is valid and appears as **Not reachable**. Every outbound address needs an outbound token and a stable node ID. Keep every token in a file distinct across directions and peers, including differences in letter case.

Use `tailscale whois --json <peer-tailnet-ip>` to look up `Node.StableID`. The Mac runs `/usr/local/bin/tailscale whois --json` on the destination IP before connecting. It sends the token only when the stable ID matches the configuration. Eligible peers are polled concurrently at startup and every 30 seconds. Each peer gets two seconds for the identity lookup and the HTTP request combined. MacPulse accepts up to 4 KiB including response headers. A failed poll replaces the previous summary with **Not reachable**.

## Serve the Mac's summary

Set `bind` to the Mac's own numeric tailnet address and chosen nonzero port. The address must already be assigned to a local interface and fall within the Tailscale IPv4 or IPv6 range. Bracket IPv6 addresses before the port. On macOS, Tailscale's `utun` interface number can change. Use tailnet grants for the chosen port and scope the Mac's inbound firewall rule to its Tailscale adapter.

Give each authorized peer its stable `node_id` and a separate `inbound_token`. On the peer, configure the Mac's stable node ID, bind address, and the matching outbound token. The Mac verifies the actual TCP peer address and port with Tailscale and compares `Node.StableID` with the configured inbound credential. Fleet uses HTTP over the tailnet and exposes a single read-only summary endpoint.

## Read Fleet from MCP

`mac_status` and `check_offload` return a `fleet` array from the running app's published state. Each peer includes `name`, `reachable`, and a numeric `summary` or `null`. Reachable peers are ranked highest first by free RAM plus free VRAM, minus two per held slot, minus CPU busy (scaled from 0 to 8, with one-minute load as the fallback), minus each CPU degree above 70 °C. Missing CPU busy and load count as 4. Missing temperature incurs zero heat penalty. Unreachable peers sort last.

After 32 seconds without a fresh poll, the tools and panel show the peer names with no readings. The MCP process reads Fleet data locally. Its separately configured SSH offload probe is independent of Fleet.

## Local Network permission

Allow MacPulse in **System Settings → Privacy & Security → Local Network**. macOS can withhold tailnet requests until the signed app has this permission. If the Mac is serving, other nodes may connect without receiving a reply. If the Mac is reading, affected peers appear **Not reachable**.
