#!/usr/bin/env python3
"""
Nuvem AUX falsa (a do Elgin Air / AC Freedom) para testar o Casa sem a conta de verdade.

Implementa o lado servidor das chamadas que as integrações abertas (ha-aux-cloud, ac_freedom)
fazem: decifra e confere o login, exige sessão nas demais rotas, confere a licença e o cookie
do aparelho no sdkcontrol, e guarda o estado de um ar simulado.

Uso: python3 mock_aux_cloud.py --port 18080 [--expire-after 3]
Conta: casa@example.com / segredo
"""
import argparse
import base64
import hashlib
import json
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

TIMESTAMP_KEY = "kdixkdqp54545^#*"
PASSWORD_SALT = "4969fj#k23#"
BODY_KEY = "xgx3d*fe3478$ukx"
IV = bytes((b + 256) % 256 for b in [-22, -86, -86, 58, -69, 88, 98, -94, 25, 24, -75, 119, 29, 22, 21, -86])
LICENSE = "PAFbJJ3WbvDxH5vvWezXN5BujETtH/iuTtIIW5CE/SeHN7oNKqnEajgljTcL0fBQQWM0XAAAAAAnBhJyhMi7zIQMsUcwR/PEwGA3uB5HLOnr+xRrci+FwHMkUtK7v4yo0ZHa+jPvb6djelPP893k7SagmffZmOkLSOsbNs8CAqsu8HuIDs2mDQAAAAA="
LICENSE_ID = "3c015b249dd66ef0f11f9bef59ecd737"
COMPANY_ID = "48eb1b36cf0202ab2ef07b880ecda60d"

USER = "casa@example.com"
PASSWORD = "segredo"
COOKIE = base64.b64encode(json.dumps({"terminalid": 7, "aeskey": "a1b2c3d4"}).encode()).decode().rstrip("=")
DEVICE = {
    "endpointId": "00000000000000000000a043b0aabbcc",
    "friendlyName": "Ar da sala",
    "productId": "000000000000000000000000c0620000",
    "mac": "a0:43:b0:aa:bb:cc",
    "devSession": "dev-session-1",
    "devicetypeFlag": 1,
    "cookie": COOKIE,
    "gatewayId": "",
}
STATE = {"pwr": 0, "temp": 240, "envtemp": 268, "ac_mode": 0, "ac_mark": 0, "ac_vdir": 0, "ac_hdir": 0,
         "ac_slp": 0, "ecomode": 0, "scrdisp": 1, "ac_health": 0, "ac_clean": 0, "mldprf": 0, "err_flag": 0}
SESSIONS = {}
COUNTERS = {"logins": 0, "requests_since_login": 0}
# Mudanças que a nuvem ainda não "viu" (simula o atraso real entre comando e leitura).
PENDING = []


def decrypt_login(ts, body):
    key = hashlib.md5(f"{ts}{TIMESTAMP_KEY}".encode()).digest()
    dec = Cipher(algorithms.AES(key), modes.CBC(IV)).decryptor()
    return (dec.update(body) + dec.finalize()).rstrip(b"\0").decode()


def apply_pending():
    now = time.time()
    while PENDING and PENDING[0][0] <= now:
        _, k, v = PENDING.pop(0)
        STATE[k] = v


class Handler(BaseHTTPRequestHandler):
    expire_after = 0
    lag = 0.0

    def log_message(self, *a):
        pass

    def reply(self, obj, status=200):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        url = urllib.parse.urlsplit(self.path)
        path = url.path.lstrip("/")
        query = urllib.parse.parse_qs(url.query)
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        h = self.headers
        if h.get("licenseId") != LICENSE_ID or h.get("lid") != LICENSE_ID or h.get("system") != "android":
            return self.reply({"status": -1099, "msg": "cabeçalhos do app ausentes"})

        if path == "account/login":
            ts = h.get("timestamp", "")
            try:
                plain = decrypt_login(ts, body)
            except Exception as e:
                return self.reply({"status": -1099, "msg": "não decifrou: %s" % e})
            if hashlib.md5(f"{plain}{BODY_KEY}".encode()).hexdigest() != h.get("token"):
                return self.reply({"status": -1099, "msg": "token não confere"})
            req = json.loads(plain)
            if list(req.keys()) != ["email", "password", "companyid", "lid"]:
                return self.reply({"status": -1099, "msg": "campos fora de ordem: %s" % list(req.keys())})
            if req["companyid"] != COMPANY_ID or req["lid"] != LICENSE_ID:
                return self.reply({"status": -1099, "msg": "tenant errado"})
            expected = hashlib.sha1(f"{PASSWORD}{PASSWORD_SALT}".encode()).hexdigest()
            if req["email"] != USER or req["password"] != expected:
                return self.reply({"status": -1006, "msg": "account or password error"})
            COUNTERS["logins"] += 1
            COUNTERS["requests_since_login"] = 0
            session = "sess-%d" % COUNTERS["logins"]
            SESSIONS[session] = "user-1"
            print("mock-aux: login ok (%d)" % COUNTERS["logins"], flush=True)
            return self.reply({"status": 0, "msg": "ok", "loginsession": session, "userid": "user-1"})

        if SESSIONS.get(h.get("loginsession")) != h.get("userid"):
            return self.reply({"status": -30129, "msg": "login session expired"})
        COUNTERS["requests_since_login"] += 1
        if self.expire_after and COUNTERS["requests_since_login"] > self.expire_after:
            SESSIONS.pop(h.get("loginsession"), None)
            return self.reply({"status": -30129, "msg": "login session expired"})

        if path == "appsync/group/member/getfamilylist":
            return self.reply({"status": 0, "data": {"familyList": [{"familyid": "fam-1", "name": "Minha casa"}]}})
        if path == "appsync/group/dev/query":
            if h.get("familyid") != "fam-1" or query.get("action") != ["select"]:
                return self.reply({"status": -1099})
            return self.reply({"status": 0, "data": {"endpoints": [DEVICE]}})
        if path == "appsync/group/sharedev/querylist":
            return self.reply({"status": 0, "data": {"shareFromOther": []}})
        if path == "device/control/v2/querystate":
            d = json.loads(body)["directive"]
            dids = [x["did"] for x in d["payload"]["studata"]]
            return self.reply({"event": {"header": {"name": "queryStateResponse"},
                                         "payload": {"status": 0, "data": [{"did": x, "state": 1} for x in dids]}}})
        if path == "device/control/v2/sdkcontrol":
            if query.get("license") != [LICENSE]:
                return self.reply({"status": -1099, "msg": "licença errada/mal codificada"})
            d = json.loads(body)["directive"]
            paired = d["endpoint"]["devicePairedInfo"]
            cookie = json.loads(base64.b64decode(paired["cookie"]))["device"]
            if cookie != {"id": 7, "key": "a1b2c3d4", "devSession": DEVICE["devSession"], "aeskey": "a1b2c3d4",
                          "did": DEVICE["endpointId"], "pid": DEVICE["productId"], "mac": DEVICE["mac"]}:
                return self.reply({"event": {"header": {"name": "ErrorResponse"}, "payload": {"status": -3}}})
            p = d["payload"]
            apply_pending()
            if p["act"] == "set":
                for k, v in zip(p["params"], p["vals"]):
                    if self.lag > 0:
                        PENDING.append((time.time() + self.lag, k, v[0]["val"]))
                    else:
                        STATE[k] = v[0]["val"]
                    if k == "ac_mode":
                        STATE["pwr"] = 1
                print("mock-aux: set", dict(zip(p["params"], [v[0]["val"] for v in p["vals"]])), flush=True)
                params = p["params"]
            elif p["params"] == ["mode"]:
                # Como nos ares reais: a temperatura ambiente só vem na consulta "especial" de `mode`.
                data = {"params": ["mode", "envtemp"], "vals": [[{"val": 0, "idx": 1}], [{"val": STATE["envtemp"], "idx": 1}]]}
                return self.reply({"event": {"header": {"name": "Response"}, "payload": {"status": 0, "data": json.dumps(data)}}})
            else:
                params = p["params"] or [k for k in STATE.keys() if k != "envtemp"]
            data = {"params": params, "vals": [[{"val": STATE.get(k, 0), "idx": 1}] for k in params]}
            return self.reply({"event": {"header": {"name": "Response"}, "payload": {"status": 0, "data": json.dumps(data)}}})
        return self.reply({"status": -1099, "msg": "rota desconhecida " + path}, 404)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--expire-after", type=int, default=0, help="derruba a sessão depois de N requisições")
    ap.add_argument("--lag", type=float, default=0, help="segundos até uma mudança aparecer nas leituras")
    args = ap.parse_args()
    Handler.expire_after = args.expire_after
    Handler.lag = args.lag
    print("mock-aux: ouvindo em http://127.0.0.1:%d" % args.port, flush=True)
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
