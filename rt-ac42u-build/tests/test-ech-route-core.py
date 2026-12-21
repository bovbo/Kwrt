#!/usr/bin/env python3
"""HP_ECH_GUARD_V1 core check (QEMU user mode, no router/network access).

Runs the built hiddify-core with the two rules the generator adds:
  * DNS  { query_type: [64, 65], action: predefined, rcode: NOERROR }   (must be accepted at startup)
  * route { domain: cloudflare-ech.com } -> main proxy, right after sniff
and opens a TLS connection whose ClientHello carries the ECH outer name
cloudflare-ech.com to an address that an IP rule would send direct (stand-in for
the geoip-cloudflare direct rule). The Clash API must show the connection on the
proxy outbound: sniff sees the outer name, so without the domain rule an ECH
connection to a Cloudflare site falls through to the Cloudflare direct rule.
"""
import json, os, pathlib, socket, ssl, struct, subprocess, tempfile, threading, time, urllib.request

root = pathlib.Path(os.environ.get('HP_SMOKE_ROOT', '/tmp/hp-build-auth/smoke/rootfs'))
core = pathlib.Path(os.environ.get('HP_SMOKE_BINARY', str(root / 'usr/bin/hiddify-core')))
assert core.is_file(), core
QEMU = os.environ.get('HP_QEMU', 'qemu-arm-static')


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


# Sink that accepts the TCP connection and just holds it (the ClientHello is never answered).
sink = socket.socket()
sink.bind(('127.0.0.1', 0))
sink.listen(8)
held = []
threading.Thread(target=lambda: [held.append(sink.accept()) for _ in range(8)], daemon=True).start()
sink_port = sink.getsockname()[1]

api, mixed, secret = free_port(), free_port(), 'local-test-only'
conf = {
    'log': {'level': 'error'},
    'dns': {
        'servers': [{'type': 'local', 'tag': 'local-dns'}],
        'rules': [{'query_type': [64, 65], 'action': 'predefined', 'rcode': 'NOERROR'}],
    },
    'inbounds': [{'type': 'mixed', 'tag': 'mixed-in', 'listen': '127.0.0.1', 'listen_port': mixed}],
    'outbounds': [
        {'type': 'direct', 'tag': 'main-proxy'},
        {'type': 'direct', 'tag': 'cf-direct'},
        {'type': 'direct', 'tag': 'final-out'},
    ],
    'route': {
        'rules': [
            {'action': 'sniff'},
            {'domain': ['cloudflare-ech.com'], 'action': 'route', 'outbound': 'main-proxy'},
            {'ip_cidr': ['127.0.0.0/8'], 'action': 'route', 'outbound': 'cf-direct'},
        ],
        'final': 'final-out',
    },
    'experimental': {'clash_api': {'external_controller': f'127.0.0.1:{api}', 'secret': secret}},
}


def socks_connect(port):
    s = socket.create_connection(('127.0.0.1', mixed), timeout=5)
    s.sendall(b'\x05\x01\x00')
    assert s.recv(2) == b'\x05\x00'
    s.sendall(b'\x05\x01\x00\x01' + socket.inet_aton('127.0.0.1') + struct.pack('>H', port))
    rep = s.recv(10)
    assert rep[:2] == b'\x05\x00', rep
    return s


def send_client_hello(sni):
    s = socks_connect(sink_port)
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    t = ctx.wrap_socket(s, server_hostname=sni, do_handshake_on_connect=False)
    t.settimeout(1.5)
    try:
        t.do_handshake()          # sends the ClientHello, then waits for a reply that never comes
    except (socket.timeout, ssl.SSLError, OSError):
        pass
    return t


def connections():
    req = urllib.request.Request(f'http://127.0.0.1:{api}/connections',
                                 headers={'Authorization': 'Bearer ' + secret})
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.load(r).get('connections') or []


with tempfile.TemporaryDirectory(prefix='hp-ech-core-') as d:
    p = pathlib.Path(d)
    (p / 'config.json').write_text(json.dumps(conf))
    log = open(p / 'core.log', 'w+')
    proc = subprocess.Popen([QEMU, '-cpu', 'cortex-a7', '-L', str(root), str(core), 'srun', '-c', str(p / 'config.json')],
                            stdout=log, stderr=log)
    try:
        for _ in range(150):
            if proc.poll() is not None:
                log.flush()
                raise SystemExit('core failed to start (DNS HTTPS/SVCB reject rule or ECH route rule rejected?):\n'
                                 + (p / 'core.log').read_text()[-1500:])
            try:
                with socket.create_connection(('127.0.0.1', api), timeout=.2):
                    break
            except OSError:
                time.sleep(.2)
        else:
            raise SystemExit('Clash API not ready')

        want = {'cloudflare-ech.com': 'main-proxy', 'plain.example.test': 'cf-direct'}
        open_socks = [send_client_hello(sni) for sni in want]
        got = {}
        for _ in range(40):
            for c in connections():
                host = (c.get('metadata') or {}).get('host') or (c.get('metadata') or {}).get('sniffHost') or ''
                if host in want:
                    got[host] = (c.get('chains') or [''])[0]
            if len(got) == len(want):
                break
            time.sleep(.25)
        for s in open_socks:
            s.close()
        assert got == want, f'routing mismatch: got {got}, want {want}'
        print('PASS hiddify-core accepts DNS HTTPS/SVCB reject; ECH outer name cloudflare-ech.com -> main proxy, other SNI on the same IP -> IP rule')
    finally:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
