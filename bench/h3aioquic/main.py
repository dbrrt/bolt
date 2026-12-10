"""HTTP/3 comparison server and load client using aioquic.

A sample is one new connection and one GET. This is not a ranking claim.
"""

import argparse
import asyncio
import ssl
import time

from aioquic.asyncio import QuicConnectionProtocol, connect, serve
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration

BODY = b"Hello, World!"


def header(headers, name):
    for key, value in headers:
        if key == name:
            return value
    return b""


class Server(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.h3 = H3Connection(self._quic)

    def quic_event_received(self, event):
        for item in self.h3.handle_event(event):
            if not isinstance(item, HeadersReceived) or item.is_trailers:
                continue
            path = header(item.headers, b":path")
            body = BODY if path == b"/plaintext" else b""
            status = b"200" if body else b"404"
            self.h3.send_headers(
                item.stream_id,
                [
                    (b":status", status),
                    (b"content-type", b"text/plain; charset=utf-8"),
                    (b"content-length", str(len(body)).encode()),
                ],
            )
            self.h3.send_data(item.stream_id, body, end_stream=True)
        self.transmit()


class Client(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.h3 = H3Connection(self._quic)
        self.done = asyncio.Event()
        self.status = 0
        self.body = b""

    def request(self, path):
        stream_id = self._quic.get_next_available_stream_id()
        self.h3.send_headers(
            stream_id,
            [
                (b":method", b"GET"),
                (b":scheme", b"https"),
                (b":authority", b"localhost"),
                (b":path", path.encode()),
            ],
            end_stream=True,
        )
        self.transmit()

    def quic_event_received(self, event):
        for item in self.h3.handle_event(event):
            if isinstance(item, HeadersReceived) and not item.is_trailers:
                raw = header(item.headers, b":status")
                if raw:
                    self.status = int(raw)
            elif isinstance(item, DataReceived):
                self.body += item.data
                if item.stream_ended:
                    self.done.set()
        self.transmit()


def client_config():
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    return config


async def one_get(host, port, path):
    async with connect(host, port, configuration=client_config(), create_protocol=Client) as protocol:
        protocol.request(path)
        await asyncio.wait_for(protocol.done.wait(), timeout=2)
        if protocol.status != 200 or protocol.body != BODY:
            raise RuntimeError(f"status {protocol.status}")


async def serve_forever(host, port, cert, key):
    config = QuicConfiguration(is_client=False, alpn_protocols=H3_ALPN)
    config.load_cert_chain(cert, key)
    await serve(host, port, configuration=config, create_protocol=Server)
    await asyncio.Future()


async def worker(host, port, path, warm, end):
    requests = 0
    errors = 0
    samples = []
    while time.perf_counter() < end:
        started = time.perf_counter()
        try:
            await one_get(host, port, path)
        except Exception:
            if time.perf_counter() >= warm:
                errors += 1
            continue
        finished = time.perf_counter()
        if finished < warm:
            continue
        requests += 1
        samples.append(int((finished - started) * 1_000_000))
    return requests, errors, samples


def percentile(samples, pct):
    if not samples:
        return 0.0
    index = len(samples) * pct // 100
    if index >= len(samples):
        index = len(samples) - 1
    return samples[index] / 1000.0


async def load(name, url, connections, warmup, duration):
    host_port, _, path = url.removeprefix("https://").partition("/")
    host, _, port_text = host_port.partition(":")
    port = int(port_text)
    path = "/" + path
    start = time.perf_counter()
    warm = start + warmup
    end = warm + duration
    count = max(connections, 1)
    results = await asyncio.gather(*(worker(host, port, path, warm, end) for _ in range(count)))
    requests = sum(item[0] for item in results)
    errors = sum(item[1] for item in results)
    samples = [sample for item in results for sample in item[2]]
    samples.sort()
    seconds = max(duration, 1)
    print(
        f"{name:<16} {'h3-plaintext-handshake':<24} {requests / seconds:10.0f} req/s"
        f"   p50 {percentile(samples, 50):6.2f} ms   p99 {percentile(samples, 99):6.2f} ms"
        f"   errors {errors}"
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", default="server")
    parser.add_argument("--addr", default="127.0.0.1:18098")
    parser.add_argument("--url", default="https://127.0.0.1:18098/plaintext")
    parser.add_argument("--cert", default="")
    parser.add_argument("--key", default="")
    parser.add_argument("--name", default="aioquic")
    parser.add_argument("--connections", type=int, default=64)
    parser.add_argument("--warmup", type=int, default=1)
    parser.add_argument("--duration", type=int, default=3)
    args = parser.parse_args()
    if args.mode == "server":
        host, _, port_text = args.addr.partition(":")
        asyncio.run(serve_forever(host, int(port_text), args.cert, args.key))
        return
    asyncio.run(load(args.name, args.url, args.connections, args.warmup, args.duration))


if __name__ == "__main__":
    main()
