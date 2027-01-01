"""A TLS front for the Temporal dev server, which has no TLS of its own.

Terminates TLS (HTTP/2 via ALPN), requires a client certificate signed by
`--client-ca` (mutual TLS) and, with `--api-key`, a request header
`authorization: Bearer <key>` on every request; it forwards the decrypted
HTTP/2 stream unchanged to the dev server's plain-text port. A connection
without the right key is closed; the proxy logs that it was refused, never
the key it got.

    python tls_proxy.py --listen 7240 --upstream 7233 --cert server.pem \
        --key server-key.pem --client-ca ca.pem --api-key test-key

Used by scripts/integration-test.sh.
"""

import argparse
import asyncio
import ssl
import sys

from hpack import Decoder

PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
HEADERS, CONTINUATION = 0x1, 0x9
END_HEADERS, PADDED, PRIORITY = 0x4, 0x8, 0x20


class KeyCheck:
    """Reads the client's HTTP/2 frames and checks each request's key."""

    def __init__(self, key):
        self.key = key
        self.buf = b""
        self.preface = False
        self.decoder = Decoder()
        self.block = None  # header block being collected (HEADERS + CONTINUATION)

    def feed(self, data):
        """Returns the bytes that may be forwarded; raises PermissionError on a
        request without the right key."""
        self.buf += data
        out = b""
        if not self.preface:
            if len(self.buf) < len(PREFACE):
                return out
            out, self.buf, self.preface = self.buf[: len(PREFACE)], self.buf[len(PREFACE):], True
        while len(self.buf) >= 9:
            length = int.from_bytes(self.buf[:3], "big")
            if len(self.buf) < 9 + length:
                break
            ftype, flags = self.buf[3], self.buf[4]
            payload = self.buf[9 : 9 + length]
            frame, self.buf = self.buf[: 9 + length], self.buf[9 + length :]
            if ftype == HEADERS:
                if flags & PADDED:
                    pad = payload[0]
                    payload = payload[1 : len(payload) - pad]
                if flags & PRIORITY:
                    payload = payload[5:]
                self.block = payload
            elif ftype == CONTINUATION and self.block is not None:
                self.block += payload
            if ftype in (HEADERS, CONTINUATION) and flags & END_HEADERS and self.block is not None:
                headers = dict(self.decoder.decode(self.block))
                self.block = None
                if headers.get("authorization") != f"Bearer {self.key}":
                    raise PermissionError
            out += frame
        return out


async def pipe(reader, writer, check=None):
    try:
        while data := await reader.read(65536):
            if check is not None:
                data = check.feed(data)
            writer.write(data)
            await writer.drain()
    except PermissionError:
        print("tls_proxy: request without the right API key refused", file=sys.stderr, flush=True)
    except (ConnectionError, asyncio.IncompleteReadError):
        pass
    except Exception as e:  # a bug in the proxy, not the client's fault
        print(f"tls_proxy: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
    finally:
        writer.close()


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--listen", type=int, required=True)
    p.add_argument("--upstream", type=int, default=7233)
    p.add_argument("--cert", required=True)
    p.add_argument("--key", required=True)
    p.add_argument("--client-ca", required=True)
    p.add_argument("--api-key")
    a = p.parse_args()

    ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    ctx.load_cert_chain(a.cert, a.key)
    ctx.load_verify_locations(a.client_ca)
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.set_alpn_protocols(["h2"])

    async def handle(reader, writer):
        try:
            up_reader, up_writer = await asyncio.open_connection("127.0.0.1", a.upstream)
        except OSError:
            writer.close()
            return
        check = KeyCheck(a.api_key) if a.api_key else None
        await asyncio.gather(pipe(reader, up_writer, check), pipe(up_reader, writer))

    server = await asyncio.start_server(handle, "127.0.0.1", a.listen, ssl=ctx)
    print(f"tls_proxy: listening on {a.listen}", file=sys.stderr, flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
