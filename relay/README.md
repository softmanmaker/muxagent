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

Keep the relay connection open during direct WebRTC use. The updated CLI
closes the direct channel on relay loss, session replacement or session end.
Losing only the direct channel leaves the relay path available. Already started
agent work may continue after disconnection.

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
