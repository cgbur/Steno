"""Short-lived identity provider for the loopback workspace test only."""

import base64
import hashlib
import json
import re
import secrets
import time
from urllib.parse import parse_qs, urlencode

import jwt
from cryptography.hazmat.primitives.asymmetric import rsa


class TestIdentity:
    CLIENT = "simulation-client"
    ACTORS = ("Author", "Reader", "Visitor")

    def __init__(self, path):
        self.path = path
        self.codes = {}
        self.tokens = {}
        self.denials = self.lookups = self.exchanges = 0
        self.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        public = jwt.algorithms.RSAAlgorithm.to_jwk(self.key.public_key(), as_dict=True)
        self.keys = {"keys": [dict(public, kid="loopback", use="sig", alg="RS256")]}

    def authorize(self, actor, query):
        fields = parse_qs(query, keep_blank_values=True, strict_parsing=True)
        assert all(len(items) == 1 for items in fields.values())
        assert fields["client_id"] == [self.CLIENT] and fields["access_type"] == ["online"]
        assert fields["scope"] == ["openid profile"] and fields["response_type"] == ["code"]
        assert fields["code_challenge_method"] == ["S256"]
        redirect = fields["redirect_uri"][0]
        address = re.fullmatch(r"http://127\.0\.0\.1:([1-9][0-9]{0,4})/", redirect)
        assert address and int(address[1]) <= 65535
        params = {"state": fields["state"][0]}
        assert params["state"]
        if actor == "Cancel":
            self.denials += 1
            params["error"] = "access_denied"
        else:
            assert actor in self.ACTORS or actor == "Expiring"
            code = secrets.token_urlsafe(32)
            self.codes[code] = (actor, fields["code_challenge"][0], redirect)
            params["code"] = code
        return redirect + "?" + urlencode(params)

    def exchange(self, body):
        fields = parse_qs(body.decode(), keep_blank_values=True, strict_parsing=True)
        assert all(len(items) == 1 for items in fields.values())
        assert fields["grant_type"] == ["authorization_code"]
        assert fields["client_id"] == [self.CLIENT] and fields["client_secret"] == ["fixture"]
        actor, challenge, redirect = self.codes.pop(fields["code"][0])
        assert fields["redirect_uri"] == [redirect]
        digest = hashlib.sha256(fields["code_verifier"][0].encode()).digest()
        assert challenge == base64.urlsafe_b64encode(digest).rstrip(b"=").decode()
        # Same recorder, short-lived login. Exercise the real relay and client clocks.
        lifetime = 600
        if actor == "Expiring":
            actor, lifetime = "Author", 6
        claims = dict(aud=self.CLIENT, iss="https://accounts.google.com", name=actor,
                      exp=int(time.time()) + lifetime, sub=f"fixture-{self.ACTORS.index(actor)}")
        token = jwt.encode(claims, self.key, algorithm="RS256", headers={"kid": "loopback"})
        self.tokens[token] = actor
        self.exchanges += 1
        return {"id_token": token}

    def handle(self, method, path, query, body, respond):
        headers = [("Cache-Control", "no-store")]
        if method == "GET" and path.startswith(self.path + "/authorize/"):
            target = self.authorize(path.split("/")[-1], query)
            respond("302 Found", headers + [("Location", target), ("Content-Length", "0")])
            return [b""]
        if method == "GET" and path == "/oauth2/v3/certs":
            self.lookups += 1
            result = self.keys
        elif method == "POST" and path == self.path + "/token":
            result = self.exchange(body)
        else:
            return None
        data = json.dumps(result).encode()
        respond("200 OK", headers + [("Content-Type", "application/json"),
                                     ("Content-Length", str(len(data)))])
        return [data]
