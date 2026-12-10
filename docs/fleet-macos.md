# Pulse Fleet on macOS

MacPulse binds the one IPv4 or IPv6 tailnet address configured in `fleet.json`. The address must be assigned to a local interface at startup and fall within `100.64.0.0/10` or `fd7a:115c:a1e0::/48`. Bracket IPv6 addresses before the port. Linux uses `tailscale0` for interface pinning. On macOS, Tailscale's `utun` interface number can change. Use tailnet grants for the chosen port and scope the Mac's inbound firewall rule to its Tailscale adapter.

MacPulse uses `/usr/local/bin/tailscale whois --json` with the actual TCP peer address and port. It verifies `Node.StableID` against the matching inbound credential. This endpoint serves Tailscale HTTP and uses a separate token for each peer. MacPulse only serves summaries in v1.

## Pair an OmarchyPulse client

1. In the Mac's `~/Library/Application Support/MacPulse/fleet.json`, set `bind` to the Mac's tailnet IP and a nonzero port. Under `peers`, add an entry with `name`, `node_id` set to the Omarchy node's stable ID, and `inbound_token` set to a fresh 64-character hex token.
2. In the Omarchy node's Fleet configuration, set the Mac peer's `name`, its own stable ID in `node_id`, the Mac's bind address and port in `address`, and that same token in `outbound_token`. You can read the other node's stable ID with `tailscale whois --json <peer-tailnet-ip>` and use the `Node.StableID` field.
3. Keep the configuration files user-owned with mode `0600`. Restart the services after saving their files and check the Mac peer in the OmarchyPulse Fleet panel.

A name-only entry is valid. Each configured outbound address must have an outbound token. Every token in one file must be distinct, including across directions and differences in letter case. A Mac peer entry only needs the inbound fields for OmarchyPulse to poll it.

## Local Network permission

macOS withholds incoming tailnet connections from an app until it has Local Network permission. The bundle declares `NSLocalNetworkUsageDescription`, so macOS asks once the first time a peer connects. Allow it, or turn on MacPulse in System Settings > Privacy & Security > Local Network. Without it, peers connect but get no reply.
