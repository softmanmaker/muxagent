# MuxAgent Relay

Relay service for `muxagent`.

## Module Path

```text
github.com/LaLanMo/muxagent/relay
```

## Common Commands

```bash
go test ./...
go run .
```

## Notes

- Example config lives in `config/example.json`.
- Local runtime config files under `config/` stay ignored except for the example file.

## Deployment

For Ubuntu with host Nginx, see the [Docker Compose guide](deploy/README.md).
Use the `muxagent-offline-<arch>` artifact to import both images without
registry access. The smaller `muxagent-docker-<arch>` artifact requires
access to Docker Hub. Both include the key generator. PostgreSQL
runs without network access and shares a Unix socket with the relay. The
existing HTTPS/WSS endpoint handles fallback traffic on TCP 443.

The example is for local development. A loopback `relay.public_base_url` requires
a loopback listener. Change an existing `:8080` listener to `127.0.0.1:8080`
when running locally.

For a public relay, configure HTTPS at the reverse proxy **before upgrading**.
For a proxy running on the same host, merge these settings into the config.

```json
{
  "relay": {
    "public_base_url": "https://relay.example.com",
    "listen_addr": "127.0.0.1:8080"
  },
  "rate_limit": {
    "trusted_proxies": ["127.0.0.1"]
  }
}
```

- Allow only the proxy to reach the backend. For an external load balancer,
  use a private listener and list the balancer's actual source IPs or narrow,
  canonical CIDRs. The relay rejects catch-all prefixes.
- Terminate TLS, support WebSocket upgrade, and **overwrite** incoming
  `X-Forwarded-Proto`, `X-Forwarded-For` and `X-Real-IP`. Supply a single
  `X-Forwarded-Proto: https` for both HTTPS and WSS and use the verified client
  IP for the address headers. Public `/v1` and `/ws` requests from an untrusted
  peer or without the HTTPS marker receive HTTP 403.
- Keep `/health` internal. It allows direct health checks and uses the read
  rate limit. Configure edge connection limits and DDoS protection upstream.
- Replace development credentials. Use PostgreSQL certificate verification
  (`verify-full`) for remote databases. Restrict access to audit logs, set
  retention and rotation at the log sink, and omit pairing URLs, tokens and
  request bodies from proxy logs. Audit events still include IPs and device IDs.

## Session lifetime and limits

Revoking a key closes its local client sockets after the database commit.
The relay checks active key and machine records every minute, including changes
committed elsewhere. A failed check closes the connection. The hub and quotas
are process-local. Both peers must reach the same relay instance.

## Direct transport

Use matching CLI and mobile builds. Pairing, authentication, ICE signaling,
revocation and session exit use the shared relay socket. An established direct
channel survives relay outages. Revocations cannot be delivered while offline.
Explicit session ends and replacement still tear down the old channel.
Already started agent work may continue after disconnection.

The first attempt uses host candidates without STUN. If that fails, peers
retry with STUN, then use the relay if direct transport is unavailable.
WebRTC uses ephemeral ICE sockets without an additional fixed listening port.
The selected on-link host pair is displayed as LAN. Other direct pairs display
WebRTC. Run `muxagent daemon status` on the computer, or check the machine
list and chat header on the phone. The CLI currently hosts one phone session
per machine.

Direct envelopes use ordered fragments for large messages. If both paths
are lost, a fresh session is required. The app does not replay ambiguous RPCs.

### Reconnection and ownership

One phone owns each machine session. An authorized new connection can replace
the old one immediately after the relay verifies both tokens, the machine and
the session signature. Automatic retries include the prior ephemeral public
key in `replaces`. A different current owner causes a busy response. The relay sends
`session-end` with reason `superseded` and the old client ephemeral key. The
daemon also sends `muxagent-superseded` on an open DataChannel before closing.
The phone cancels pending calls and retries, shows a takeover notice and
persists the pause until an explicit reconnect in Settings. If both paths
were down, the next retry against a newer owner returns busy and pauses too. The ephemeral value is for
correlation only. Keep the public endpoint behind HTTPS/WSS, protect pairing
links and revoke lost devices.

Foreground clients check the encrypted path on resume and every 12 seconds,
with a 4-second probe timeout and a 90-second general RPC timeout. Reconnects
start immediately. Failed attempts back off up to 30 seconds. The mobile app
retries direct negotiation after falling back to Relay. The daemon reports
the phone state alongside the transport in `muxagent daemon status`.

### Notification delivery

Approval requests, completions and failures receive a UUID before entering the
event buffer. The encrypted event contains the UUID and its opaque encrypted
reference. Replay preserves both. The separate `notify` frame carries
the reference (nonce and encrypted UUID) and a plaintext category for Firebase.
The relay can see timing, machine identity and category, but the session ID,
message anchor and content stay inside the encrypted business event. A Relay-only session still needs the encrypted business event
for delivery.

A foreground phone acknowledges processed direct events over the DataChannel.
After 1.5 seconds without that receipt the CLI attempts a categorized push via the
relay. Offline or overloaded queues drop notices without blocking direct traffic.
The phone matches the opaque reference even across session key changes, waits
two seconds for late content, then requests ordinary replay if still missing.
Resume also reconciles missed events. Replay is bounded by the daemon buffer.
On tap, the app waits for the matching machine and reference. If replay has
already advanced, the encrypted `events.notification` RPC can retrieve that
event from the same buffer without changing the cursor. Push requires a
configured Firebase project on both ends.

| Setting under `rate_limit` | Default | Scope |
| --- | ---: | --- |
| `max_ws_conns_per_master` | 64 | Registered clients and machines combined |
| `max_ws_conns_per_key` | 8 | Clients using one signing key |
| `ws_messages_per_conn_per_min` | 12000 | Per socket, burst up to 400 messages |
| `ws_inbound_bytes_per_conn_per_min` | 52428800 | Per socket, burst up to 5 MiB |

The CLI shares a budget across WSS and WebRTC. Ordinary RPCs have 16 slots
and a rate of 20/s with a burst of 40. Cancellation and approval replies have
two separate slots and a rate of 5/s with a burst of 10. Overload returns an
encrypted RPC error. Relay settings do not change the CLI's local limits.
