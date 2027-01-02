#!/usr/bin/env python3
# SPDX-License-Identifier: EUPL-1.2
"""Opent een document bij coolwsd zoals de browser: websocket naar
/cool/<WOPISrc>/ws, dan `coolclient 0.1` en `load url=<WOPISrc>`. Drukt elk
tekstbericht van de server af en de close-code. Alleen de standaardbibliotheek.

Usage: ws-load.py <host> <poort> <WOPISrc> [seconden]
"""
import base64
import os
import socket
import struct
import sys
import urllib.parse


def send_text(sock, text):
    data = text.encode()
    mask = os.urandom(4)
    head = bytearray([0x81])
    n = len(data)
    if n < 126:
        head.append(0x80 | n)
    elif n < 65536:
        head.append(0x80 | 126)
        head += struct.pack('!H', n)
    else:
        head.append(0x80 | 127)
        head += struct.pack('!Q', n)
    sock.sendall(bytes(head) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))


def recv_exact(sock, n):
    buf = b''
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def main():
    host, port, wopisrc = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 15
    src = urllib.parse.quote(wopisrc + '?access_token=meting', safe='')
    sock = socket.create_connection((host, port), timeout=timeout)
    key = base64.b64encode(os.urandom(16)).decode()
    sock.sendall((
        f'GET /cool/{src}/ws?WOPISrc={urllib.parse.quote(wopisrc, safe="")} HTTP/1.1\r\n'
        f'Host: {host}:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        f'Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n').encode())
    resp = b''
    while b'\r\n\r\n' not in resp:
        resp += sock.recv(1)
    print('HANDSHAKE', resp.split(b'\r\n')[0].decode())
    send_text(sock, 'coolclient 0.1')
    send_text(sock, f'load url={src}')
    try:
        while True:
            b1, b2 = recv_exact(sock, 2)
            n = b2 & 0x7F
            if n == 126:
                n = struct.unpack('!H', recv_exact(sock, 2))[0]
            elif n == 127:
                n = struct.unpack('!Q', recv_exact(sock, 8))[0]
            payload = recv_exact(sock, n)
            op = b1 & 0x0F
            if op == 0x8:
                code = struct.unpack('!H', payload[:2])[0] if len(payload) >= 2 else None
                print('CLOSE', code, payload[2:].decode(errors='replace'))
                return
            if op == 0x1:
                print('MSG', payload.decode(errors='replace')[:300])
    except (socket.timeout, EOFError):
        print('END (timeout of verbinding dicht)')


if __name__ == '__main__':
    main()
