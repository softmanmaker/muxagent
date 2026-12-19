"""Check this installation's public HTTPS and WebSocket endpoints."""
import base64
import http.client
import os
import sys
import re


def check(domain, path, expected, headers=None, content=None):
    conn = http.client.HTTPSConnection(domain, timeout=10)
    try:
        conn.request("GET", path, headers=headers or {})
        response = conn.getresponse()
        print(f"{path}   HTTP {response.status} {response.reason}")
        if response.status != expected:
            sys.exit(f"{path} 预期 HTTP {expected}，请检查域名、证书和 Nginx 配置。")
        if content and content not in response.read(4096):
            sys.exit("响应内容不匹配，请检查代理目标。")
        if expected == 101 and response.getheader('Upgrade', '').lower() != 'websocket':
            sys.exit("缺少 WebSocket Upgrade 响应头。")
    finally:
        conn.close()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit('Usage: python3 verify.py relay.your-domain.tld')
    host = sys.argv[1]
    if not re.fullmatch(r'[a-z0-9.-]+', host):
        sys.exit('Expected a DNS hostname')
    check(host, '/v1/auth/check', 400, content=b'invalid auth request id')
    check(host, '/ws', 101, {
        'Connection': 'Upgrade', 'Upgrade': 'websocket',
        'Sec-WebSocket-Version': '13',
        'Sec-WebSocket-Key': base64.b64encode(os.urandom(16)).decode('ascii')
    })
    print("HTTPS 接口和 WebSocket 升级正常。请继续在电脑端配对。")
