#!/usr/bin/env python3
"""provider-quality: active quality probes for the three upstream providers.

The gateway metrics in APISIX answer "what did our traffic look like"; this
exporter answers "are the providers themselves healthy right now", independent
of traffic. It probes each provider on an interval and exposes the results in
Prometheus text format on :9402.

Only the Python standard library is used, so the container needs no build
toolchain and no extra packages.

Metrics:

  provider_api_key_configured{provider}           1 when a key is set
  provider_probe_success{provider,probe}          1 = last probe OK
  provider_probe_duration_seconds{...}            last probe latency (gauge)
  provider_probe_latency_seconds_bucket/_sum/_count  latency histogram
  provider_probe_http_status{provider,probe}      last HTTP status (0 = no response)
  provider_probe_json_valid{provider,probe}       1 = response body parsed as JSON
  provider_probe_requests_total{provider,probe}   probes executed
  provider_probe_errors_total{provider,probe,reason}
  provider_probe_last_timestamp_seconds{...}
  provider_probe_last_success_timestamp_seconds{...}
  provider_quality_probe_interval_seconds{provider}

  bitcoin_price_usd{provider,currency}            latest BTC/USD from CoinGecko

  ethereum_block_height{network}
  ethereum_block_timestamp_seconds{network}
  ethereum_block_age_seconds{network}             time() - block timestamp
  ethereum_block_height_last_change_timestamp_seconds{network}

Probe endpoints are configurable through env vars, which makes it possible to
point the exporter at a local fake provider for testing.
"""

import base64
import json
import os
import socket
import ssl
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0"

BUCKETS = (0.05, 0.1, 0.25, 0.5, 1.0, 2.0, 5.0, 10.0)
MAX_BODY_BYTES = 64 * 1024


def _env(name, default=""):
    return os.getenv(name, default).strip()


PROBE_INTERVAL = float(_env("PROBE_INTERVAL_SECONDS", "30"))
# CoinGecko's free Demo plan is 10k calls/month; probing every 30s would burn
# that in days, so it gets its own (longer) interval.
COINGECKO_INTERVAL = float(_env("COINGECKO_PROBE_INTERVAL_SECONDS", "300"))
PROBE_TIMEOUT = float(_env("PROBE_TIMEOUT_SECONDS", "8"))
LISTEN_ADDR = _env("PROVIDER_QUALITY_LISTEN_ADDR", "0.0.0.0:9402")

ZERION_BASE = _env("ZERION_BASE_URL", "https://api.zerion.io").rstrip("/")
ZERION_PATH = _env("ZERION_PROBE_PATH", "/v1/chains")
ZERION_KEY = _env("ZERION_API_KEY")

COINGECKO_BASE = _env("COINGECKO_BASE_URL", "https://api.coingecko.com").rstrip("/")
COINGECKO_PATH = _env("COINGECKO_PROBE_PATH",
                      "/api/v3/simple/price?ids=bitcoin&vs_currencies=usd")
COINGECKO_KEY = _env("COINGECKO_API_KEY")

ALCHEMY_BASE = _env("ALCHEMY_BASE_URL", "https://eth-mainnet.g.alchemy.com").rstrip("/")
ALCHEMY_KEY = _env("ALCHEMY_API_KEY")
ALCHEMY_NETWORK = _env("ALCHEMY_NETWORK", "mainnet")

USER_AGENT = "onekey-provider-quality/%s" % VERSION


class MissingKey(Exception):
    """Config problem: the provider needs a key and none was supplied."""


class ProbeError(Exception):
    """A probe completed but the payload was unusable."""

    def __init__(self, reason, status=200):
        super().__init__(reason)
        self.reason = reason
        self.status = status


def _http(url, headers=None, data=None):
    """Perform one request. Returns (status, body). HTTP errors are not raised."""
    req = urllib.request.Request(url, data=data, headers=headers or {}, method="POST" if data else "GET")
    try:
        with urllib.request.urlopen(req, timeout=PROBE_TIMEOUT) as resp:
            return resp.status, resp.read(MAX_BODY_BYTES)
    except urllib.error.HTTPError as exc:
        # 4xx/5xx still give us a status code and often a JSON error body.
        return exc.code, exc.read(MAX_BODY_BYTES)


def _status_reason(code):
    if code in (401, 403):
        return "auth_error"
    if code == 429:
        return "rate_limited"
    if code >= 500:
        return "http_5xx"
    if code >= 400:
        return "http_4xx"
    return None


def _classify(exc):
    if isinstance(exc, urllib.error.URLError) and not isinstance(exc, urllib.error.HTTPError):
        exc = exc.reason
    if isinstance(exc, TimeoutError):
        return "timeout"
    if isinstance(exc, socket.gaierror):
        return "dns_error"
    if isinstance(exc, ssl.SSLError):
        return "tls_error"
    if isinstance(exc, ConnectionRefusedError):
        return "connect_refused"
    if isinstance(exc, ConnectionError):
        return "connect_error"
    return "network_error"


def probe_zerion():
    if not ZERION_KEY:
        raise MissingKey()
    auth = base64.b64encode(("%s:" % ZERION_KEY).encode()).decode()
    headers = {"Accept": "application/json", "User-Agent": USER_AGENT,
               "Authorization": "Basic %s" % auth}
    return _http(ZERION_BASE + ZERION_PATH, headers=headers) + (None,)


def probe_coingecko():
    # Probe the BTC price instead of /ping: it exercises the authenticated data
    # path and produces a value worth plotting. The key is sent when present.
    headers = {"Accept": "application/json", "User-Agent": USER_AGENT}
    if COINGECKO_KEY:
        headers["x-cg-demo-api-key"] = COINGECKO_KEY
    status, body = _http(COINGECKO_BASE + COINGECKO_PATH, headers=headers)
    if status >= 400:
        return status, body, None
    try:
        obj = json.loads(body)
    except ValueError:
        raise ProbeError("invalid_json", status)
    bitcoin = obj.get("bitcoin") if isinstance(obj, dict) else None
    if not isinstance(bitcoin, dict) or "usd" not in bitcoin:
        raise ProbeError("missing_field", status)
    try:
        price = float(bitcoin["usd"])
    except (TypeError, ValueError):
        raise ProbeError("invalid_field", status)
    return status, body, {"bitcoin_price_usd": price}


def probe_alchemy():
    if not ALCHEMY_KEY:
        raise MissingKey()
    url = "%s/v2/%s" % (ALCHEMY_BASE, ALCHEMY_KEY)
    payload = json.dumps({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "eth_getBlockByNumber",
        "params": ["latest", False],
    }).encode()
    headers = {"Content-Type": "application/json", "Accept": "application/json",
               "User-Agent": USER_AGENT}
    status, body = _http(url, headers=headers, data=payload)
    if status >= 400:
        return status, body, None
    try:
        obj = json.loads(body)
    except ValueError:
        raise ProbeError("invalid_json", status)
    if not isinstance(obj, dict):
        raise ProbeError("invalid_json", status)
    if obj.get("error"):
        raise ProbeError("json_rpc_error", status)
    result = obj.get("result")
    if not isinstance(result, dict) or "number" not in result or "timestamp" not in result:
        raise ProbeError("missing_field", status)
    try:
        height = int(result["number"], 16)
        block_time = int(result["timestamp"], 16)
    except (TypeError, ValueError):
        raise ProbeError("invalid_field", status)
    return status, body, {"height": height, "timestamp": block_time}


class ProbeState:
    def __init__(self, provider, probe):
        self.provider = provider
        self.probe = probe
        self.success = 0.0
        self.duration = 0.0
        self.status = 0.0
        self.json_valid = 0.0
        self.requests = 0
        self.errors = {}
        self.buckets = [0] * len(BUCKETS)
        self.count = 0
        self.total = 0.0
        self.last_ts = 0.0
        self.last_success_ts = 0.0

    def _observe(self, duration, measured):
        if not measured:
            return
        self.duration = duration
        self.count += 1
        self.total += duration
        for i, bound in enumerate(BUCKETS):
            if duration <= bound:
                self.buckets[i] += 1

    def success_update(self, duration, status, extra):
        self.requests += 1
        self.success = 1.0
        self.status = float(status)
        self.json_valid = 1.0
        now = time.time()
        self.last_ts = now
        self.last_success_ts = now
        self._observe(duration, True)
        return extra

    def failure(self, reason, duration, status, measured=True):
        self.requests += 1
        self.errors[reason] = self.errors.get(reason, 0) + 1
        self.success = 0.0
        self.status = float(status)
        self.json_valid = 0.0
        self.last_ts = time.time()
        self._observe(duration, measured)


class Registry:
    def __init__(self):
        self.lock = threading.Lock()
        self.states = {}
        self.block = {"height": 0, "timestamp": 0, "last_change_ts": 0.0, "network": ALCHEMY_NETWORK}
        self.price = {"bitcoin_usd": None}

    def state(self, provider, probe):
        with self.lock:
            key = (provider, probe)
            if key not in self.states:
                self.states[key] = ProbeState(provider, probe)
            return self.states[key]

    def update(self, provider, probe, kind, **kwargs):
        with self.lock:
            state = self.states[(provider, probe)]
            if kind == "success":
                extra = state.success_update(kwargs["duration"], kwargs["status"], kwargs.get("extra"))
                if extra and "height" in extra:
                    height = extra["height"]
                    if height > self.block["height"]:
                        self.block["last_change_ts"] = time.time()
                        self.block["height"] = height
                    self.block["timestamp"] = extra["timestamp"]
                    self.block["network"] = kwargs.get("network") or ALCHEMY_NETWORK
                if extra and "bitcoin_price_usd" in extra:
                    self.price["bitcoin_usd"] = extra["bitcoin_price_usd"]
            else:
                state.failure(kwargs["reason"], kwargs["duration"], kwargs["status"],
                              kwargs.get("measured", True))

    def render(self):
        # Snapshot under the lock; formatting happens outside it.
        with self.lock:
            states = []
            for key, state in self.states.items():
                states.append({
                    "provider": state.provider, "probe": state.probe,
                    "success": state.success, "duration": state.duration,
                    "status": state.status, "json_valid": state.json_valid,
                    "requests": state.requests, "errors": dict(state.errors),
                    "buckets": list(state.buckets), "count": state.count,
                    "total": state.total, "last_ts": state.last_ts,
                    "last_success_ts": state.last_success_ts,
                })
            block = dict(self.block)
            price = dict(self.price)

        lines = []

        def family(name, kind, help_text, series):
            lines.append("# HELP %s %s" % (name, help_text))
            lines.append("# TYPE %s %s" % (name, kind))
            for labels, value in series:
                lines.append("%s%s %s" % (name, labels, fmt(value)))

        configured = [
            ('{provider="zerion"}', 1.0 if ZERION_KEY else 0.0),
            ('{provider="coingecko"}', 1.0 if COINGECKO_KEY else 0.0),
            ('{provider="alchemy"}', 1.0 if ALCHEMY_KEY else 0.0),
        ]
        family("provider_api_key_configured", "gauge",
               "Whether an API key is configured for the provider (1 = yes).", configured)

        family("provider_probe_success", "gauge",
               "1 if the last active probe succeeded, 0 otherwise.",
               [(_labels(s), s["success"]) for s in states])

        family("provider_probe_duration_seconds", "gauge",
               "Latency of the last active probe in seconds.",
               [(_labels(s), s["duration"]) for s in states])
        family("provider_probe_http_status", "gauge",
               "HTTP status of the last active probe (0 when no response was received).",
               [(_labels(s), s["status"]) for s in states])
        family("provider_probe_json_valid", "gauge",
               "1 if the last probe response body parsed as JSON.",
               [(_labels(s), s["json_valid"]) for s in states])
        family("provider_probe_requests_total", "counter",
               "Number of active probes executed.",
               [(_labels(s), s["requests"]) for s in states])
        family("provider_probe_last_timestamp_seconds", "gauge",
               "Unix timestamp of the last probe attempt.",
               [(_labels(s), s["last_ts"]) for s in states])
        family("provider_probe_last_success_timestamp_seconds", "gauge",
               "Unix timestamp of the last successful probe.",
               [(_labels(s), s["last_success_ts"]) for s in states])

        # Histogram family must be emitted as bucket/sum/count series. It uses a
        # distinct family name from the "last probe" gauge above: a metric
        # family cannot be declared once as a gauge and once as a histogram.
        lines.append("# HELP provider_probe_latency_seconds Latency histogram of active probes.")
        lines.append("# TYPE provider_probe_latency_seconds histogram")
        for s in states:
            base = _labels(s)
            for i, bound in enumerate(BUCKETS):
                labels = _merge(base, 'le="%s"' % fmt(bound))
                lines.append("provider_probe_latency_seconds_bucket%s %d" % (labels, s["buckets"][i]))
            labels = _merge(base, 'le="+Inf"')
            lines.append("provider_probe_latency_seconds_bucket%s %d" % (labels, s["count"]))
            lines.append("provider_probe_latency_seconds_sum%s %s" % (base, fmt(s["total"])))
            lines.append("provider_probe_latency_seconds_count%s %d" % (base, s["count"]))

        lines.append("# HELP provider_probe_errors_total Active probe failures by reason.")
        lines.append("# TYPE provider_probe_errors_total counter")
        for s in states:
            for reason, count in sorted(s["errors"].items()):
                labels = _merge(_labels(s), 'reason="%s"' % _escape(reason))
                lines.append("provider_probe_errors_total%s %d" % (labels, count))

        if price["bitcoin_usd"] is not None:
            family("bitcoin_price_usd", "gauge",
                   "Latest BTC price in USD reported by the CoinGecko probe.",
                   [('{provider="coingecko",currency="usd"}', price["bitcoin_usd"])])

        network = block["network"]
        if block["height"] > 0:
            family("ethereum_block_height", "gauge",
                   "Latest Ethereum block height reported by the probe.",
                   [('{network="%s"}' % _escape(network), block["height"])])
            family("ethereum_block_timestamp_seconds", "gauge",
                   "Timestamp of the latest Ethereum block.",
                   [('{network="%s"}' % _escape(network), block["timestamp"])])
            family("ethereum_block_age_seconds", "gauge",
                   "Age of the latest Ethereum block at scrape time.",
                   [('{network="%s"}' % _escape(network), max(0, time.time() - block["timestamp"]) if block["timestamp"] else 0)])
            family("ethereum_block_height_last_change_timestamp_seconds", "gauge",
                   "Unix timestamp when the observed block height last increased.",
                   [('{network="%s"}' % _escape(network), block["last_change_ts"])])

        family("provider_quality_probe_interval_seconds", "gauge",
               "Configured interval between active probes, per provider.",
               [('{provider="zerion"}', PROBE_INTERVAL),
                ('{provider="coingecko"}', COINGECKO_INTERVAL),
                ('{provider="alchemy"}', PROBE_INTERVAL)])
        family("provider_quality_exporter_info", "gauge",
               "Exporter build information.", [('{version="%s"}' % VERSION, 1.0)])
        return "\n".join(lines) + "\n"


def fmt(value):
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return "0"
        return ("%.6f" % value).rstrip("0").rstrip(".") or "0"
    return str(value)


def _escape(value):
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def _labels(state):
    return '{provider="%s",probe="%s"}' % (_escape(state["provider"]), _escape(state["probe"]))


def _merge(base, extra):
    return base[:-1] + "," + extra + "}"


def probe_loop(registry, provider, probe, fn, network=None, interval=PROBE_INTERVAL):
    while True:
        started = time.monotonic()
        status = 0
        try:
            status, body, extra = fn()
        except MissingKey:
            duration = time.monotonic() - started
            registry.update(provider, probe, "failure", reason="missing_api_key",
                            duration=duration, status=0, measured=False)
        except ProbeError as exc:
            duration = time.monotonic() - started
            registry.update(provider, probe, "failure", reason=exc.reason,
                            duration=duration, status=exc.status)
        except Exception as exc:  # noqa: BLE001 - report, never crash the loop
            duration = time.monotonic() - started
            registry.update(provider, probe, "failure", reason=_classify(exc),
                            duration=duration, status=0)
        else:
            duration = time.monotonic() - started
            reason = _status_reason(status)
            if reason:
                registry.update(provider, probe, "failure", reason=reason,
                                duration=duration, status=status)
            else:
                try:
                    json.loads(body)
                except ValueError:
                    registry.update(provider, probe, "failure", reason="invalid_json",
                                    duration=duration, status=status)
                else:
                    registry.update(provider, probe, "success", duration=duration,
                                    status=status, extra=extra, network=network)
        elapsed = time.monotonic() - started
        time.sleep(max(1.0, interval - elapsed))


class _Handler(BaseHTTPRequestHandler):
    registry = None

    def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler API
        path = self.path.split("?", 1)[0]
        if path in ("/metrics", "/"):
            body = self.registry.render().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/healthz":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(b"ok\n")
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):  # keep the container log quiet
        pass


def main():
    host, port = LISTEN_ADDR.rsplit(":", 1)
    registry = Registry()

    targets = [
        ("zerion", "http", probe_zerion, None, PROBE_INTERVAL),
        ("coingecko", "http", probe_coingecko, None, COINGECKO_INTERVAL),
        ("alchemy", "json_rpc", probe_alchemy, ALCHEMY_NETWORK, PROBE_INTERVAL),
    ]
    for provider, probe, fn, network, interval in targets:
        registry.state(provider, probe)
        threading.Thread(target=probe_loop, name="probe-%s" % provider,
                         args=(registry, provider, probe, fn, network, interval),
                         daemon=True).start()

    _Handler.registry = registry
    server = ThreadingHTTPServer((host, int(port)), _Handler)
    print("provider-quality exporter listening on %s:%s (default=%ss, coingecko=%ss)" %
          (host, port, PROBE_INTERVAL, COINGECKO_INTERVAL), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
