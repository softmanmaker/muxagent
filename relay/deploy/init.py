"""Generate a new single-host installation without writing secrets to stdout."""
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys


def initialize(domain, public_ip):
    labels = domain.split(".")
    if (len(domain) > 253 or len(labels) < 2 or labels[-1].isdigit() or
            not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", s) for s in labels)):
        raise SystemExit("Expected a DNS hostname without protocol or port")
    addr = ipaddress.IPv4Address(public_ip)
    if not addr.is_global or addr.is_multicast:
        raise SystemExit("Expected the public unicast IPv4 address of the TURN host")
    root = Path(__file__).resolve().parent
    state = root / "state"
    if state.exists():
        raise SystemExit("state already exists. Keep it when upgrading.")
    os.umask(0o077)
    keys = subprocess.check_output([root / "keygen"], text=True).splitlines()
    private, public = keys
    db_password = secrets.token_hex(32)
    token, secret = secrets.token_hex(32), secrets.token_hex(32)
    relay_url = "wss://" + domain + "/ws"
    config = {
        "database": {"host": "/var/run/postgresql", "port": 5432, "user": "muxrelay",
                     "password": db_password, "dbname": "muxrelay", "sslmode": "disable"},
        "relay": {"public_base_url": "https://" + domain, "listen_addr": "127.0.0.1:18080"},
        "rate_limit": {"trusted_proxies": ["127.0.0.1"]},
        "firebase": {"credentials_file": ""}
    }
    state.mkdir(mode=0o700)

    def write(name, data, mounted=False):
        path = state / name
        if isinstance(data, dict):
            data = json.dumps(data, indent=2)
        with path.open("x") as stream:
            stream.write(data.rstrip() + "\n")
        # Only these individual files are mounted in unprivileged containers.
        # The host directory remains private (0700).
        if mounted:
            path.chmod(0o444)

    write("client.json", {"relay_url": relay_url, "relay_signing_public_key": public.split("=", 1)[1]})
    write("turn.json", {"relay_url": relay_url, "turn_token": token})
    write("relay.json", config, mounted=True)
    write("db.env", f"POSTGRES_PASSWORD={secrets.token_hex(32)}\nRELAY_DB_PASSWORD={db_password}")
    write("relay.env", f"{private}\nMUXAGENT_TURN_TOKEN={token}\nMUXAGENT_TURN_SECRET={secret}")
    template = (root / "turnserver.conf.in").read_text()
    write("turnserver.conf", template.replace("DOMAIN_NAME", domain).replace(
        "PUBLIC_IP", str(addr)).replace("TURN_SECRET", secret), mounted=True)
    write("nginx-site.conf", (root / "nginx-site.conf.in").read_text().replace("DOMAIN_NAME", domain))
    print("Created state/. Back up this private directory and the pgdata volume.")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: python3 init.py relay.yourdomain.tld PUBLIC_IPV4")
    initialize(*sys.argv[1:])
