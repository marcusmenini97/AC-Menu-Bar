#!/usr/bin/env python3
"""
Aparelho Tuya falso para testar o cliente Swift sem o ar-condicionado de verdade.

Usa as funções de empacotamento/criptografia do tinytuya (implementação de referência),
então se o Swift conversa com este mock, conversa com o aparelho real.

Uso: python3 mock_tuya_device.py --version 3.4 --port 16668
"""
import argparse
import hmac
import json
import os
import socket
import struct
import threading
from hashlib import sha256

import tinytuya
from tinytuya.core import header as H
from tinytuya.core.crypto_helper import AESCipher
from tinytuya.core.message_helper import TuyaMessage, pack_message, parse_header, unpack_message

DEV_ID = "eb0123456789abcdefgh"
LOCAL_KEY = b"0123456789abcdef"

STATE = {"1": False, "2": 23, "3": 26, "4": "cold", "5": "auto", "103": False}


class Session:
    def __init__(self, sock, version):
        self.sock = sock
        self.version = version
        self.vbytes = ("%.1f" % version).encode()
        self.key = LOCAL_KEY  # chave em uso
        self.seq = 100

    # ---- envio -------------------------------------------------------------
    def send(self, cmd, payload, retcode=0):
        """Monta um frame do aparelho para o cliente (sempre com retcode, como o firmware)."""
        self.seq += 1
        if self.version >= 3.5:
            raw = payload
            msg = TuyaMessage(self.seq, cmd, retcode, raw, 0, True, H.PREFIX_6699_VALUE, True)
            data = pack_message(msg, hmac_key=self.key)
        else:
            body = struct.pack(">I", retcode) + payload
            msg = TuyaMessage(self.seq, cmd, 0, body, 0, True, H.PREFIX_55AA_VALUE, False)
            data = pack_message(msg, hmac_key=self.key if self.version >= 3.4 else None)
        self.sock.sendall(data)

    def send_json(self, cmd, obj, with_header):
        js = json.dumps(obj, separators=(",", ":")).encode()
        c = AESCipher(self.key)
        if self.version >= 3.5:
            payload = (self.vbytes + b"\0" * 12 + js) if with_header else js
        elif self.version >= 3.4:
            plain = (self.vbytes + b"\0" * 12 + js) if with_header else js
            payload = c.encrypt(plain, False)
        else:
            enc = c.encrypt(js, False)
            payload = (self.vbytes + b"\0" * 12 + enc) if with_header else enc
        self.send(cmd, payload)

    # ---- recepção ----------------------------------------------------------
    def recv_frame(self):
        data = self._recv(4)
        while data not in (H.PREFIX_55AA_BIN, H.PREFIX_6699_BIN):
            data = data[1:] + self._recv(1)
        if data == H.PREFIX_6699_BIN:
            data += self._recv(14)
        else:
            data += self._recv(12)
        header = parse_header(data)
        data += self._recv(header.total_length - len(data))
        hk = self.key if self.version >= 3.4 else None
        msg = unpack_message(data, hmac_key=hk, header=header, no_retcode=True)
        if not msg.crc_good:
            raise RuntimeError("CRC/HMAC/GCM inválido vindo do cliente (cmd %d)" % msg.cmd)
        return msg

    def _recv(self, n):
        out = b""
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise ConnectionError("cliente fechou")
            out += chunk
        return out

    def decode_payload(self, msg):
        p = msg.payload
        if self.version >= 3.5:
            pass
        elif self.version >= 3.4:
            p = AESCipher(self.key).decrypt(p, False, decode_text=False)
        else:
            if p.startswith(self.vbytes):
                p = p[15:]
            p = AESCipher(self.key).decrypt(p, False, decode_text=False)
        if p.startswith(self.vbytes):
            p = p[15:]
        return p

    # ---- loop principal ----------------------------------------------------
    def run(self):
        while True:
            msg = self.recv_frame()
            cmd = msg.cmd
            if cmd == 3:  # SESS_KEY_NEG_START
                p = msg.payload
                if self.version == 3.4:
                    p = AESCipher(LOCAL_KEY).decrypt(p, False, decode_text=False)
                self.local_nonce = p[:16]
                self.remote_nonce = os.urandom(16)
                resp = self.remote_nonce + hmac.new(LOCAL_KEY, self.local_nonce, sha256).digest()
                if self.version == 3.4:
                    resp = AESCipher(LOCAL_KEY).encrypt(resp, False)
                self.send(4, resp)
                print("mock: negociação passo 1 ok")
            elif cmd == 5:  # SESS_KEY_NEG_FINISH
                p = msg.payload
                if self.version == 3.4:
                    p = AESCipher(LOCAL_KEY).decrypt(p, False, decode_text=False)
                expected = hmac.new(LOCAL_KEY, self.remote_nonce, sha256).digest()
                assert p[:32] == expected, "HMAC do passo 3 inválido"
                x = bytes(a ^ b for a, b in zip(self.local_nonce, self.remote_nonce))
                c = AESCipher(LOCAL_KEY)
                if self.version == 3.4:
                    self.key = c.encrypt(x, False, pad=False)
                else:
                    self.key = c.encrypt(x, use_base64=False, pad=False, iv=self.local_nonce[:12])[12:28]
                print("mock: chave de sessão =", self.key.hex())
            elif cmd in (10, 16):  # DP_QUERY / DP_QUERY_NEW
                req = self.decode_payload(msg)
                print("mock: query", req)
                self.send_json(cmd, {"devId": DEV_ID, "dps": STATE}, with_header=False)
            elif cmd in (7, 13):  # CONTROL / CONTROL_NEW
                req = json.loads(self.decode_payload(msg))
                print("mock: control", req)
                dps = req.get("dps") or req.get("data", {}).get("dps", {})
                STATE.update(dps)
                self.send(cmd, b"")  # ACK vazio
                self.send_json(8, {"dps": dps, "t": 1700000000}, with_header=True)  # push de status
            elif cmd == 9:
                self.send_json(9, {}, with_header=False) if self.version >= 3.4 else self.send(9, b"")
            else:
                print("mock: comando desconhecido", cmd)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", type=float, default=3.3)
    ap.add_argument("--port", type=int, default=16668)
    args = ap.parse_args()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(4)
    print("mock: ouvindo v%.1f na porta %d" % (args.version, args.port), flush=True)
    while True:
        s, _ = srv.accept()

        def serve(sock):
            try:
                Session(sock, args.version).run()
            except Exception as e:
                print("mock: sessão encerrada:", e, flush=True)
            finally:
                sock.close()

        threading.Thread(target=serve, args=(s,), daemon=True).start()


if __name__ == "__main__":
    main()
