#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
通用跨平台 HLS 优化代理（纯 Python 标准库，零第三方依赖，支持 Windows / macOS）

可由 scripts/mpv_iptv_proxy/main.lua 自动托管拉起（随机空闲端口 + 随 mpv 自动退出），
也可单独运行监听 127.0.0.1:8899 供外部播放器通过 --http-proxy 使用。

核心能力：
1. 纯标准库 http.client 连接池复用上游 Keep-Alive TCP 连接（无需 pip 安装 httpx）。
2. 拦截并重写 m3u8 为本机地址 http://127.0.0.1:<port>/__l/<sid>/<name>，
   支持 .ts / .m4s / .m4v / .m4a / .mp4 / .aac / .m4i。
3. init.m4i / .key 常驻内存不淘汰，避免 mpv 每 2~3.5 秒重复回源拉取。
4. 并行向后预取 + 完整校验响应体长度（拦截 5xx、超时与半截包并自动重试）。
5. 仅在 401/403 或重试失败时按需刷新 master token，绝不定时轮询踢号。
6. 非 m3u8 的普通 HTTP 大文件走流式直通转发，不占用大内存。
7. 支持环境变量 HLS_PROXY、系统代理（macOS/Windows）与 127.0.0.1:7890 自动探测。
"""
import argparse
import base64
import ctypes
import hashlib
import http.client
import ipaddress
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.parse
import urllib.request
from collections import OrderedDict, deque
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

DEFAULT_PORT = int(os.environ.get("HLS_PORT", "8899"))
PREFETCH = int(os.environ.get("HLS_PREFETCH", "3"))
AHEAD = int(os.environ.get("HLS_AHEAD", "4"))
RETRIES = int(os.environ.get("HLS_RETRIES", "4"))
SEG_BUDGET = float(os.environ.get("HLS_SEG_BUDGET", "12"))
CACHE_MAX = int(os.environ.get("HLS_CACHE_MAX", "48"))
MAP_MAX = int(os.environ.get("HLS_MAP_MAX", "300"))
SESSION_TTL = int(os.environ.get("HLS_SESSION_TTL", "180"))
VERBOSE = os.environ.get("HLS_QUIET") != "1"

UA = ("Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 "
      "Chrome/124.0.0.0 Mobile Safari/537.36")

SEG_EXTS = (".ts", ".m4s", ".m4v", ".m4a", ".mp4", ".aac")
INIT_EXTS = (".m4i", ".key")

URI_RE = re.compile(r'URI="([^"]+)"')
LOCAL_RE = re.compile(r"^/__l/([0-9a-f]{8,16})/(.+)$")
POOL = ThreadPoolExecutor(max_workers=6, thread_name_prefix="prefetch")


def log(*a):
    if VERBOSE:
        print(time.strftime("[%H:%M:%S]"), *a, flush=True)


# ---------------------------------------------------------------------------
# 实时请求包事件流（供 /__events、/__ui 与 mpv OSD 查看）
# ---------------------------------------------------------------------------
_events_lock = threading.Lock()
_events = deque(maxlen=250)
_event_seq = 0
_stats = {
    "mem_hits": 0,
    "upstream_ok": 0,
    "prefetch_ok": 0,
    "keepalive_reused": 0,
    "new_tcp": 0,
    "retries": 0,
    "refreshes": 0,
    "errors": 0,
}


def record_event(stage, name, code=200, host="", conn="", size=0, ms=0.0, note=""):
    global _event_seq
    t = time.time()
    lt = time.localtime(t)
    ts = "%02d:%02d:%02d.%03d" % (lt.tm_hour, lt.tm_min, lt.tm_sec, int((t % 1) * 1000))
    with _events_lock:
        _event_seq += 1
        _events.append({
            "seq": _event_seq,
            "ts": ts,
            "stage": stage,
            "code": code,
            "name": name,
            "host": host,
            "conn": conn,
            "bytes": size,
            "ms": round(ms, 1),
            "note": note,
        })
        if stage == "CACHE":
            _stats["mem_hits"] += 1
        elif stage in ("UPSTREAM", "PREFETCH", "M3U8", "MASTER", "STREAM"):
            _stats["upstream_ok"] += 1
            if stage == "PREFETCH":
                _stats["prefetch_ok"] += 1
            if conn == "keepalive":
                _stats["keepalive_reused"] += 1
            elif conn == "new":
                _stats["new_tcp"] += 1
        elif stage == "RETRY":
            _stats["retries"] += 1
        elif stage == "REFRESH":
            _stats["refreshes"] += 1
        elif stage == "ERR":
            _stats["errors"] += 1


def _detect_upstream_proxy():
    env_val = os.environ.get("HLS_PROXY")
    if env_val is not None:
        return env_val.strip()

    # 读取系统代理（macOS SystemConfiguration / Windows 注册表）
    try:
        sys_proxies = urllib.request.getproxies()
        for key in ("http", "https"):
            val = (sys_proxies.get(key) or "").strip()
            if val:
                if "://" not in val:
                    val = "http://" + val
                p = urllib.parse.urlsplit(val)
                # 避免把自身回环成上游代理
                if p.hostname not in ("127.0.0.1", "localhost") or p.port != DEFAULT_PORT:
                    return val
    except Exception:
        pass

    # 兜底探测常见本地代理端口 7890
    try:
        with socket.create_connection(("127.0.0.1", 7890), timeout=0.15):
            return "http://127.0.0.1:7890"
    except OSError:
        return ""


UPSTREAM_PROXY = _detect_upstream_proxy()
_PROXY_PARSED = urllib.parse.urlsplit(UPSTREAM_PROXY) if UPSTREAM_PROXY else None
_PROXY_AUTH = None


def _build_proxy_auth(parsed):
    if parsed and (parsed.username is not None or parsed.password is not None):
        user = urllib.parse.unquote(parsed.username or "")
        pw = urllib.parse.unquote(parsed.password or "")
        tok = base64.b64encode(("%s:%s" % (user, pw)).encode("utf-8")).decode("ascii")
        return "Basic " + tok
    return None


def _apply_upstream_proxy(raw_val):
    global UPSTREAM_PROXY, _PROXY_PARSED, _PROXY_AUTH
    val = (raw_val or "").strip()
    if val.lower() in ("direct", "none", "off"):
        UPSTREAM_PROXY = ""
        _PROXY_PARSED = None
        _PROXY_AUTH = None
        return
    if val:
        if "://" not in val:
            val = "http://" + val
        UPSTREAM_PROXY = val
        _PROXY_PARSED = urllib.parse.urlsplit(val)
        _PROXY_AUTH = _build_proxy_auth(_PROXY_PARSED)
    else:
        UPSTREAM_PROXY = _detect_upstream_proxy()
        _PROXY_PARSED = urllib.parse.urlsplit(UPSTREAM_PROXY) if UPSTREAM_PROXY else None
        _PROXY_AUTH = _build_proxy_auth(_PROXY_PARSED)


_PROXY_AUTH = _build_proxy_auth(_PROXY_PARSED)


class UpstreamHTTPError(Exception):
    def __init__(self, code, url):
        super().__init__("HTTP %d for %s" % (code, url))
        self.code = code
        self.url = url


# ---------------------------------------------------------------------------
# 纯标准库线程安全 Keep-Alive 连接池
# ---------------------------------------------------------------------------
class KeepAlivePool:
    def __init__(self, max_per_host=8, idle_ttl=45.0):
        self._lock = threading.Lock()
        self._idle = {}
        self._max_per_host = max_per_host
        self._idle_ttl = idle_ttl

    def _acquire(self, key, timeout):
        now = time.time()
        with self._lock:
            dq = self._idle.get(key)
            while dq:
                conn, ts = dq.pop()
                if now - ts <= self._idle_ttl and conn.sock is not None:
                    conn.timeout = timeout
                    if conn.sock is not None:
                        try:
                            conn.sock.settimeout(timeout)
                        except OSError:
                            pass
                    return conn, True
                try:
                    conn.close()
                except Exception:
                    pass
        return self._new_conn(key, timeout), False

    @classmethod
    def _should_use_proxy(cls, host):
        return bool(_PROXY_PARSED and _PROXY_PARSED.hostname and not cls._is_local_host(host))

    def _new_conn(self, key, timeout):
        scheme, host, port = key
        if self._should_use_proxy(host):
            ph, pp = _PROXY_PARSED.hostname, _PROXY_PARSED.port or 8080
            if scheme == "https":
                conn = http.client.HTTPSConnection(ph, pp, timeout=timeout)
                thdrs = {"Proxy-Authorization": _PROXY_AUTH} if _PROXY_AUTH else None
                conn.set_tunnel(host, port, headers=thdrs)
                return conn
            return http.client.HTTPConnection(ph, pp, timeout=timeout)
        if scheme == "https":
            return http.client.HTTPSConnection(host, port, timeout=timeout)
        return http.client.HTTPConnection(host, port, timeout=timeout)

    def _release(self, key, conn, reusable):
        if not reusable or conn.sock is None:
            try:
                conn.close()
            except Exception:
                pass
            return
        with self._lock:
            dq = self._idle.setdefault(key, deque())
            while len(dq) >= self._max_per_host:
                old, _ = dq.popleft()
                try:
                    old.close()
                except Exception:
                    pass
            dq.append((conn, time.time()))

    @staticmethod
    def _is_local_host(host):
        if not host:
            return False
        low = host.strip("[]").lower()
        if low == "localhost" or low.endswith(".local"):
            return True
        try:
            ip = ipaddress.ip_address(low)
            return ip.is_private or ip.is_loopback or ip.is_link_local
        except ValueError:
            return False

    def open_once(self, url, headers, timeout):
        """发起单次 HTTP GET，返回 (status, resp_headers, resp, key, conn, is_proxy_http)。"""
        p = urllib.parse.urlsplit(url)
        scheme = (p.scheme or "http").lower()
        host = p.hostname
        port = p.port or (443 if scheme == "https" else 80)
        key = (scheme, host, port)
        via_http_proxy = (scheme == "http") and self._should_use_proxy(host)

        if via_http_proxy:
            target = urllib.parse.urlunsplit((scheme, p.netloc, p.path or "/", p.query, ""))
        else:
            target = (p.path or "/") + (("?" + p.query) if p.query else "")

        req_headers = {
            "Host": p.netloc,
            "User-Agent": UA,
            "Accept": "*/*",
            "Accept-Encoding": "identity",
            "Connection": "keep-alive",
        }
        if via_http_proxy:
            req_headers["Proxy-Connection"] = "keep-alive"
            if _PROXY_AUTH:
                req_headers["Proxy-Authorization"] = _PROXY_AUTH
        if headers:
            req_headers.update(headers)

        # 若复用的 keep-alive socket 刚好被服务端关闭，透明重建连接重发 1 次
        for stale_try in range(2):
            conn, reused = self._acquire(key, timeout)
            try:
                conn.request("GET", target, headers=req_headers)
                resp = conn.getresponse()
                return resp, key, conn, reused
            except (http.client.HTTPException, ConnectionError, TimeoutError, EOFError, OSError):
                try:
                    conn.close()
                except Exception:
                    pass
                if stale_try == 1 or not reused:
                    raise
            except Exception:
                try:
                    conn.close()
                except Exception:
                    pass
                raise

    def get_bytes(self, url, headers=None, timeout=10, max_redirects=5):
        """完整 GET 并跟踪重定向，校验非空与 Content-Length，返回 (bytes, final_url, content_type, reused)。"""
        cur = url
        for _ in range(max_redirects + 1):
            resp, key, conn, reused = self.open_once(cur, headers, timeout)
            reusable = False
            try:
                status = resp.status
                ctype = resp.getheader("Content-Type", "")
                if status in (301, 302, 303, 307, 308):
                    loc = resp.getheader("Location")
                    resp.read()
                    reusable = not resp.will_close
                    if not loc:
                        raise UpstreamHTTPError(status, cur)
                    cur = urllib.parse.urljoin(cur, loc)
                    continue
                if status >= 400:
                    resp.read()
                    reusable = not resp.will_close
                    raise UpstreamHTTPError(status, cur)
                cl = resp.getheader("Content-Length")
                data = resp.read()
                reusable = not resp.will_close
                if not data:
                    raise RuntimeError("empty response body")
                if cl and cl.isdigit() and len(data) != int(cl):
                    raise RuntimeError("truncated body %d/%s" % (len(data), cl))
                return data, cur, ctype, reused
            finally:
                self._release(key, conn, reusable)
        raise RuntimeError("too many redirects")

    def open_stream(self, url, headers=None, timeout=10, max_redirects=5):
        """流式 GET（用于非 m3u8 大文件直通转发），返回 (resp, final_url, release_fn, reused)。"""
        cur = url
        for _ in range(max_redirects + 1):
            resp, key, conn, reused = self.open_once(cur, headers, timeout)
            status = resp.status
            if status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                reusable = False
                try:
                    resp.read()
                    reusable = not resp.will_close
                finally:
                    self._release(key, conn, reusable)
                if not loc:
                    raise UpstreamHTTPError(status, cur)
                cur = urllib.parse.urljoin(cur, loc)
                continue
            if status >= 400:
                reusable = False
                try:
                    resp.read()
                    reusable = not resp.will_close
                finally:
                    self._release(key, conn, reusable)
                raise UpstreamHTTPError(status, cur)

            def release(ok=False):
                self._release(key, conn, ok and (not resp.will_close))

            return resp, cur, release, reused
        raise RuntimeError("too many redirects")


_pool = KeepAlivePool()


def fetch_ex(url, timeout=10, retries=2, referer=None, no_cache=False, retry_403=False):
    headers = {}
    if referer:
        headers["Referer"] = referer
    if no_cache:
        headers["Cache-Control"] = "no-cache"
        headers["Pragma"] = "no-cache"
    headers = headers or None
    last = None
    for i in range(retries):
        try:
            return _pool.get_bytes(url, headers=headers, timeout=timeout)
        except UpstreamHTTPError as e:
            last = e
            if 400 <= e.code < 500 and not (retry_403 and e.code == 403):
                raise
        except Exception as e:
            last = e
        if i + 1 < retries:
            delay = (0.5 * (i + 1)) if (isinstance(last, UpstreamHTTPError) and last.code == 403) else (0.15 * (2 ** i))
            time.sleep(delay)
    if isinstance(last, UpstreamHTTPError):
        raise last
    raise RuntimeError(str(last))


def fetch(url, timeout=10, retries=2, referer=None):
    data, final_url, ctype, _ = fetch_ex(url, timeout=timeout, retries=retries, referer=referer)
    return data, final_url, ctype


def absolute(ref, base_url):
    if ref.startswith("//"):
        scheme = urllib.parse.urlsplit(base_url).scheme or "http"
        return scheme + ":" + ref
    if ref.startswith(("http://", "https://")):
        return ref
    return urllib.parse.urljoin(base_url, ref)


# ---------------------------------------------------------------------------
# 每个播放源一个 Session
# ---------------------------------------------------------------------------
class Session:
    def __init__(self, sid, origin):
        self.sid = sid
        self.origin = origin
        self.base = ""
        self.base_host = ""
        self.seg_host = ""
        self.token_gen = 0
        self.ts = 0.0
        self.last_access = time.time()
        self.lock = threading.Lock()
        self.map = OrderedDict()          # 文件名 -> (上游绝对 URL, token_gen, from_seg_host)
        self.cache = OrderedDict()        # 分片文件名 -> bytes
        self.init_cache = OrderedDict()   # init.m4i / key 常驻缓存
        self.cache_lock = threading.Lock()
        self.seg_locks = OrderedDict()
        self.seg_guard = threading.Lock()
        self.last_refresh = 0.0
        self.ready_host = ""
        self.main = ""
        self.playlist_state = {}          # 子列表名 -> (sig, changed_ts, last_recover_ts)
        self.max_seq = 0
        self.prefetched_pls = set()
        self.main_ready = threading.Event()
        self._warm_started = False
        self.recent_master = None  # (ts, data, final_url, reused)
        self.pinned_url = ""       # 302 跳转后锁定的实际列表地址，避免每次轮询重撞限流入口
        self.seen_segs = OrderedDict()

    def touch(self):
        self.last_access = time.time()

    def set_token_state(self, final_url, playlist_text=""):
        fresh_base = final_url.rsplit("/", 1)[0]
        changed = fresh_base != self.base
        if changed:
            self.base = fresh_base
            self.base_host = urllib.parse.urlsplit(final_url).netloc
            self.seg_host = ""
            self.token_gen += 1
            self.max_seq = 0
            with self.cache_lock:
                self.prefetched_pls.clear()
            self._warm_started = False
            self.main_ready.clear()
        self.pinned_url = final_url
        self.ts = time.time()
        if playlist_text:
            self._detect_main(playlist_text, final_url)
            self._scan_seg_host(playlist_text, final_url)
        return changed

    @staticmethod
    def _base_dir(url):
        if not url:
            return ""
        # self.base 已经是去掉末尾文件名的目录 URL，不要再做 rsplit("/", 1)
        return (urllib.parse.urlsplit(url).path or "").rstrip("/")

    def _rel_or_base(self, absu):
        ap = urllib.parse.urlsplit(absu)
        bdir = self._base_dir(self.base)
        if bdir and ap.path.startswith(bdir + "/"):
            return ap.path[len(bdir) + 1:].lstrip("/") or (os.path.basename(ap.path) or "x")
        return os.path.basename(ap.path) or "x"

    def _map_key(self, absu):
        ap = urllib.parse.urlsplit(absu)
        key = self._rel_or_base(absu)
        if ap.query:
            tag = hashlib.md5(absu.encode("utf-8", "replace")).hexdigest()[:6]
            key = "%s__%s" % (tag, key)
        return key

    def _detect_main(self, text, base_url=None):
        if "#EXT-X-STREAM-INF" not in text:
            return
        lines = text.splitlines()
        for i, l in enumerate(lines):
            if l.strip().startswith("#EXT-X-STREAM-INF"):
                for j in range(i + 1, len(lines)):
                    s = lines[j].strip()
                    if s and not s.startswith("#"):
                        absu = absolute(s, base_url or self.base or self.origin)
                        self.main = self._map_key(absu)
                        return

    def _scan_seg_host(self, text, base, is_main=True):
        if self.seg_host and not is_main:
            return
        for line in text.splitlines():
            t = line.strip()
            if not t or t.startswith("#"):
                continue
            path = urllib.parse.urlsplit(t).path.lower()
            if path.endswith(SEG_EXTS):
                self.seg_host = urllib.parse.urlsplit(absolute(t, base)).netloc
                return

    def refresh(self, force=False, reason="", min_gen=None):
        with self.lock:
            now = time.time()
            if min_gen is not None and self.token_gen > min_gen:
                return True
            cooldown = 1.5 if force else 8.0
            if now - self.last_refresh < cooldown:
                return False
            self.last_refresh = now
            log("刷新 token [%s]%s" % (self.sid, (" (%s)" % reason) if reason else ""))
            t_ref = time.time()
            try:
                data, final, _, reused = fetch_ex(self.origin, 8, 2, no_cache=True, retry_403=True)
                self.recent_master = (time.time(), data, final, reused)
                record_event(
                    "REFRESH", "index.m3u8", code=200,
                    host=urllib.parse.urlsplit(final).netloc,
                    conn="keepalive" if reused else "new",
                    size=len(data), ms=(time.time() - t_ref) * 1000,
                    note=reason or "refresh",
                )
            except Exception as e:
                code = e.code if isinstance(e, UpstreamHTTPError) else 0
                ehost = (urllib.parse.urlsplit(e.url).netloc if isinstance(e, UpstreamHTTPError) else "") or urllib.parse.urlsplit(self.origin).netloc
                log("刷新失败 %s: %s" % (self.sid, e))
                record_event("ERR", "index.m3u8", code=code,
                             host=ehost,
                             ms=(time.time() - t_ref) * 1000, note=str(e)[:40])
                return False
            text = data.decode("utf-8", "replace")
            self.set_token_state(final, text)
            if "#EXT-X-STREAM-INF" in text:
                self.rewrite(text, final)

            sub = ""
            if "#EXT-X-STREAM-INF" in text:
                for line in text.splitlines():
                    s = line.strip()
                    if s and not s.startswith("#") and ".m3u8" in s:
                        absu = absolute(s, final)
                        if not self.main or self._map_key(absu) == self.main:
                            sub = absu
                            break
            if not sub and self.main:
                entry = self.upstream_for(self.main)
                sub = (
                    self._rebuild(entry[0], self.main, from_seg_host=False)
                    if entry else absolute(re.sub(r"^[0-9a-f]{6}__", "", self.main), final)
                )
            if sub:
                try:
                    sdata, sfinal, _ = fetch(sub, 8, 2)
                    self._scan_seg_host(sdata.decode("utf-8", "replace"), sfinal, is_main=True)
                except Exception as e:
                    log("子列表读取失败 %s: %s" % (self.sid, e))

            host = urllib.parse.urlsplit(self.origin).netloc
            if host != self.ready_host:
                log("source ready [%s] %s" % (self.sid, host))
                self.ready_host = host
            return True

    @staticmethod
    def _parse_seq(raw):
        if "#EXT-X-ENDLIST" in raw:
            return None
        for line in raw.splitlines():
            s = line.strip()
            if s.startswith("#EXT-X-MEDIA-SEQUENCE:"):
                try:
                    return int(s.split(":", 1)[1].strip())
                except ValueError:
                    return None
        return None

    def update_max_seq(self, raw):
        seq = self._parse_seq(raw)
        if seq is not None:
            with self.cache_lock:
                if seq > self.max_seq:
                    self.max_seq = seq
        return seq

    def warm_main(self):
        """在 master 返回后立即后台预热主画质子列表与起播分片，加速高码率/4K起播并校准分片序号基准。"""
        try:
            if not self.main or not self.base:
                return
            entry = self.upstream_for(self.main)
            sub = entry[0] if entry else (self.base.rstrip("/") + "/" + self.main)
            t0 = time.time()
            try:
                data, final, _, reused = fetch_ex(sub, 6.0, 2, no_cache=True)
            except Exception:
                return
            raw = data.decode("utf-8", "replace")
            self.update_max_seq(raw)
            self._scan_seg_host(raw, final, is_main=True)
            _, segs = self.rewrite(raw, final)
            record_event(
                "M3U8", self.main, code=200,
                host=urllib.parse.urlsplit(final).netloc,
                conn="keepalive" if reused else "new",
                size=len(data), ms=(time.time() - t0) * 1000, note="warmup",
            )
            with self.cache_lock:
                inits = [k for k in self.map if k.lower().endswith(INIT_EXTS)]
            for ini in inits:
                if self._cache_get(ini) is None:
                    POOL.submit(self.get_segment, ini, False)
            _prefetch(self, self.main, segs, raw=raw)
        finally:
            self.main_ready.set()

    @staticmethod
    def _playlist_sig(raw):
        if "#EXT-X-ENDLIST" in raw:
            return None, 0
        seq = ""
        td = 4.0
        last_seg = ""
        for line in raw.splitlines():
            s = line.strip()
            if s.startswith("#EXT-X-MEDIA-SEQUENCE:"):
                seq = s.split(":", 1)[1].strip()
            elif s.startswith("#EXT-X-TARGETDURATION:"):
                try:
                    td = float(s.split(":", 1)[1].strip())
                except ValueError:
                    pass
            elif s and not s.startswith("#"):
                last_seg = os.path.basename(urllib.parse.urlsplit(s).path)
        return (seq + "|" + last_seg), td

    def check_stale_and_recover(self, name, raw, upstream):
        """检测子列表序号长时间停滞（200 OK 但内容冻住），触发按需刷新恢复。"""
        sig, td = self._playlist_sig(raw)
        if sig is None:
            return None
        now = time.time()
        with self.cache_lock:
            prev_sig, changed_ts, last_rec = self.playlist_state.get(name, (None, now, 0.0))
            if prev_sig != sig:
                self.playlist_state[name] = (sig, now, last_rec)
                return None
            stale_limit = max(3.0 * td, 18.0)
            if (now - changed_ts) < stale_limit or (now - last_rec) < 30.0:
                return None
            self.playlist_state[name] = (sig, changed_ts, now)

        log("子列表停滞 %.0fs 未更新 (%s)，刷新 token 尝试恢复" % (now - changed_ts, name))
        if not self.refresh(force=True, reason="stale %s" % name):
            return None
        try:
            entry2 = self.upstream_for(name)
            tgt = (
                entry2[0] if (entry2 and entry2[1] >= self.token_gen)
                else (self.pinned_url or self._rebuild(upstream or name, name, from_seg_host=False))
            )
            ndata, nfinal, _, nreused = fetch_ex(tgt, 8, 2, no_cache=True)
        except Exception:
            return None
        nraw = ndata.decode("utf-8", "replace")
        nsig, _ = self._playlist_sig(nraw)
        if nsig and nsig != sig:
            with self.cache_lock:
                self.playlist_state[name] = (nsig, time.time(), now)
            log("子列表已从停滞恢复 (%s): %s -> %s" % (name, sig, nsig))
        return ndata, nfinal, nreused

    def localize_pair(self, ref, base_url):
        absu = absolute(ref, base_url)
        ap = urllib.parse.urlsplit(absu)
        bp = urllib.parse.urlsplit(base_url)
        key = self._map_key(absu)
        from_seg_host = bool(ap.netloc and bp.netloc and ap.netloc != bp.netloc)
        with self.cache_lock:
            existing = self.map.get(key)
            if existing and existing[0] != absu and not ap.query:
                same_rotated = (
                    existing[1] < self.token_gen
                    and (
                        not self.main
                        or re.sub(r"[0-9a-fA-F]{16,}", "<t>", urllib.parse.urlsplit(existing[0]).path)
                        == re.sub(r"[0-9a-fA-F]{16,}", "<t>", ap.path)
                    )
                )
                if not same_rotated:
                    tag = hashlib.md5(absu.encode("utf-8", "replace")).hexdigest()[:6]
                    key = "%s__%s" % (tag, key)
            self.map[key] = (absu, self.token_gen, from_seg_host)
            self.map.move_to_end(key)
            if len(self.map) > MAP_MAX:
                for k in list(self.map.keys()):
                    if len(self.map) <= MAP_MAX:
                        break
                    if not k.endswith((".m3u8",) + INIT_EXTS):
                        del self.map[k]
        return key, "http://127.0.0.1:%d/__l/%s/%s" % (
            ACTIVE_PORT, self.sid, urllib.parse.quote(key, safe="/"))

    def localize(self, ref, base_url):
        return self.localize_pair(ref, base_url)[1]

    def upstream_for(self, name):
        with self.cache_lock:
            return self.map.get(name)

    def _get_lock(self, name):
        with self.seg_guard:
            lk = self.seg_locks.get(name)
            if lk is None:
                lk = threading.Lock()
                self.seg_locks[name] = lk
            else:
                self.seg_locks.move_to_end(name)
            while len(self.seg_locks) > MAP_MAX:
                self.seg_locks.popitem(last=False)
            return lk

    def _cache_get(self, name):
        with self.cache_lock:
            if name in self.init_cache:
                self.init_cache.move_to_end(name)
                return self.init_cache[name]
            if name in self.cache:
                self.cache.move_to_end(name)
                return self.cache[name]
        return None

    def _cache_put(self, name, data):
        with self.cache_lock:
            if name.endswith(INIT_EXTS):
                self.init_cache[name] = data
                self.init_cache.move_to_end(name)
                while len(self.init_cache) > 24:
                    self.init_cache.popitem(last=False)
            else:
                self.cache[name] = data
                self.cache.move_to_end(name)
                while len(self.cache) > CACHE_MAX:
                    self.cache.popitem(last=False)

    def get_segment(self, name, patient=True):
        self.touch()
        t_start = time.time()
        cached = self._cache_get(name)
        if cached is not None:
            if patient:
                record_event("CACHE", name, code=200, host="local-mem",
                             conn="mem", size=len(cached),
                             ms=(time.time() - t_start) * 1000, note="hit")
            return cached

        with self._get_lock(name):
            cached = self._cache_get(name)
            if cached is not None:
                if patient:
                    record_event("CACHE", name, code=200, host="local-mem",
                                 conn="mem", size=len(cached),
                                 ms=(time.time() - t_start) * 1000, note="coalesced")
                return cached

            entry = self.upstream_for(name)
            if not entry:
                return None
            url, gen, from_seg_host = entry

            if self.base and gen < self.token_gen:
                url = self._rebuild(url, name, from_seg_host)

            t0 = time.time()
            deadline = t0 + SEG_BUDGET
            data = None
            reused = False
            n404 = 0
            hit_403 = False
            attempt = 0

            while attempt < RETRIES and time.time() < deadline:
                attempt += 1
                host_cur = urllib.parse.urlsplit(url).netloc
                try:
                    data, _, _, reused = fetch_ex(url, 8, 1)
                    break
                except UpstreamHTTPError as e:
                    record_event("RETRY", name, code=e.code, host=host_cur,
                                 ms=(time.time() - t0) * 1000,
                                 note="try %d/%d" % (attempt, RETRIES))
                    if e.code == 404:
                        if patient and n404 < 2 and time.time() < deadline:
                            n404 += 1
                            attempt -= 1
                            log("未生成，等 1.2s 再取 %s" % name[:36])
                            time.sleep(1.2)
                            continue
                        log("跳过 %-40s HTTP 404" % name[:40])
                        break
                    if e.code in (401, 403):
                        hit_403 = True
                        log("鉴权失效 %-36s HTTP %d" % (name[:36], e.code))
                        break
                    if 400 <= e.code < 500:
                        log("跳过 %-40s HTTP %d" % (name[:40], e.code))
                        break
                    log("重试 %-40s %d/%d HTTP %d" % (name[:40], attempt, RETRIES, e.code))
                except Exception as e:
                    record_event("RETRY", name, code=0, host=host_cur,
                                 ms=(time.time() - t0) * 1000, note=str(e)[:36])
                    log("重试 %-40s %d/%d %s" % (name[:40], attempt, RETRIES, str(e)[:45]))
                time.sleep(min(0.2 * (2 ** (attempt - 1)), 1.5))

            if not data and self.base and time.time() < deadline:
                alt = self._rebuild(url, name, from_seg_host)
                if alt and alt != url:
                    try:
                        data, _, _, reused = fetch_ex(alt, 8, 1)
                        url = alt
                    except UpstreamHTTPError as e:
                        if e.code in (401, 403):
                            hit_403 = True
                        data = None
                    except Exception:
                        data = None

            if not data and (hit_403 or patient) and time.time() < deadline:
                if self.refresh(force=hit_403, reason="seg %s" % ("403" if hit_403 else "fail"), min_gen=gen):
                    alt2 = self._rebuild(url, name, from_seg_host)
                    if alt2:
                        try:
                            data, _, _, reused = fetch_ex(alt2, 8, 1)
                            url = alt2
                        except Exception:
                            data = None

            if not data:
                record_event("ERR", name, code=0,
                             host=urllib.parse.urlsplit(url).netloc,
                             ms=(time.time() - t0) * 1000, note="give up")
                log("放弃 %s（耗时 %.2fs）" % (name[:40], time.time() - t0))
                return None

            with self.cache_lock:
                self.map[name] = (url, self.token_gen, from_seg_host)
            self._cache_put(name, data)
            record_event(
                "UPSTREAM" if patient else "PREFETCH",
                name, code=200,
                host=urllib.parse.urlsplit(url).netloc,
                conn="keepalive" if reused else "new",
                size=len(data),
                ms=(time.time() - t0) * 1000,
            )
            log("OK   %-42s %5.2f MB  %.2fs"
                % (name[:42], len(data) / 1048576, time.time() - t0))
            return data

    def prefetch_next(self, name, count=None):
        n = AHEAD if count is None else count
        m = re.search(r"(\d+)(\.[A-Za-z0-9]+)$", name)
        if not m:
            return
        num, ext = int(m.group(1)), m.group(2)
        head = name[:m.start(1)]
        for k in range(1, n + 1):
            nxt = "%s%d%s" % (head, num + k, ext)
            if self._cache_get(nxt) is not None:
                continue
            with self.cache_lock:
                if nxt not in self.map:
                    continue
            POOL.submit(self.get_segment, nxt, False)

    def _rebuild(self, old_url, name, from_seg_host=None):
        if not self.base:
            return old_url
        bp = urllib.parse.urlsplit(self.base)
        op = urllib.parse.urlsplit(old_url) if old_url else bp
        scheme = op.scheme or bp.scheme or "http"
        rel = re.sub(r"^[0-9a-f]{6}__", "", name)
        if from_seg_host is None:
            from_seg_host = (
                not rel.endswith((".m3u8",) + INIT_EXTS)
                and bool(op.netloc and bp.netloc and op.netloc != bp.netloc)
            )
        host = (self.seg_host or op.netloc or bp.netloc) if from_seg_host else bp.netloc
        bdir = self._base_dir(self.base)
        path = (bdir + "/" + rel.lstrip("/")) if bdir else ("/" + rel.lstrip("/"))
        return urllib.parse.urlunsplit((scheme, host, path, op.query, ""))

    def rewrite(self, text, base_url):
        if "#EXT-X-STREAM-INF" in text:
            kept = []
            for ln in text.splitlines():
                if (ln.startswith("#EXT-X-MEDIA:") and "TYPE=AUDIO" in ln
                        and "DEFAULT=YES" not in ln):
                    continue
                kept.append(ln)
            text = "\n".join(kept) + "\n"

        out, segs = [], []
        for line in text.splitlines():
            s = line.strip()
            if not s:
                out.append(line)
                continue
            if s.startswith("#"):
                out.append(URI_RE.sub(
                    lambda m: 'URI="%s"' % self.localize(m.group(1), base_url), line))
            else:
                k, loc = self.localize_pair(s, base_url)
                out.append(loc)
                segs.append(k)
        return "\n".join(out) + "\n", segs


def _prefetch(sess, pl_name, segs, raw=""):
    if PREFETCH <= 0:
        return
    ts = [x for x in segs if x.lower().endswith(SEG_EXTS)]
    if not ts:
        return
    with sess.cache_lock:
        first_visit = pl_name not in sess.prefetched_pls
        if first_visit:
            sess.prefetched_pls.add(pl_name)
        new_ts = [n for n in ts if n not in sess.seen_segs]
        for n in ts:
            sess.seen_segs[n] = True
            sess.seen_segs.move_to_end(n)
        while len(sess.seen_segs) > 200:
            sess.seen_segs.popitem(last=False)

    if first_visit:
        start = max(0, len(ts) - 10) if len(ts) >= 10 else 0
        targets = ts[start:max(start, len(ts) - 1)][:PREFETCH]
    elif "#EXT-X-ENDLIST" not in raw and new_ts:
        # 直播列表每次滚动出新分片时立即后台预取尾部新分片，与播放器拉取并行
        targets = new_ts[-2:]
    else:
        return

    for n in targets:
        if sess._cache_get(n) is None:
            POOL.submit(sess.get_segment, n, False)


_sessions = {}
_sessions_lock = threading.Lock()
ACTIVE_PORT = DEFAULT_PORT


def session_for(url):
    sid = hashlib.md5(url.encode()).hexdigest()[:12]
    with _sessions_lock:
        s = _sessions.get(sid)
        if s is None:
            s = Session(sid, url)
            _sessions[sid] = s
        s.touch()
    return s


# ---------------------------------------------------------------------------
# HTTP 服务
# ---------------------------------------------------------------------------
_UI_HTML = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>IPTV Proxy 实时请求监控</title>
<style>
  :root { color-scheme: dark; }
  body { margin:0; font: 13px/1.45 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; background:#0f1117; color:#e6edf3; }
  header { position:sticky; top:0; background:#161b22; border-bottom:1px solid #30363d; padding:10px 16px; display:flex; flex-wrap:wrap; gap:12px; align-items:center; justify-content:space-between; }
  .title { font-weight:700; font-size:14px; color:#58a6ff; }
  .stats { display:flex; flex-wrap:wrap; gap:10px; font-size:12px; }
  .pill { background:#21262d; border:1px solid #30363d; border-radius:6px; padding:3px 8px; }
  .pill b { color:#fff; }
  .btns { display:flex; gap:8px; }
  button { background:#21262d; color:#e6edf3; border:1px solid #30363d; border-radius:6px; padding:4px 10px; cursor:pointer; font:inherit; }
  button:hover { border-color:#58a6ff; }
  main { padding:10px 16px 24px; }
  table { width:100%; border-collapse:collapse; }
  th, td { text-align:left; padding:5px 8px; border-bottom:1px solid #21262d; white-space:nowrap; }
  th { color:#8b949e; font-weight:600; position:sticky; top:50px; background:#0f1117; }
  tr:hover { background:#161b22; }
  .tag { display:inline-block; min-width:68px; text-align:center; border-radius:4px; padding:1px 6px; font-weight:700; font-size:11px; }
  .CACHE { background:#1b4721; color:#56d364; }
  .PREFETCH { background:#0c2d6b; color:#79c0ff; }
  .UPSTREAM { background:#1f3a5f; color:#a5d6ff; }
  .STREAM { background:#124844; color:#58d1c9; }
  .M3U8, .MASTER { background:#3b2e00; color:#e3b341; }
  .RETRY, .REFRESH { background:#4b2900; color:#ffa657; }
  .ERR { background:#5a1e1e; color:#ff7b72; }
  .ok { color:#56d364; } .warn { color:#ffa657; } .bad { color:#ff7b72; } .dim { color:#8b949e; }
</style>
</head>
<body>
<header>
  <div><span class="title">IPTV Proxy 请求监控</span> <span id="meta" class="dim"></span></div>
  <div class="stats" id="stats"></div>
  <div class="btns">
    <button id="pauseBtn">暂停刷新</button>
    <button id="clearBtn">清空记录</button>
  </div>
</header>
<main>
  <table>
    <thead>
      <tr><th>#</th><th>时间</th><th>阶段</th><th>状态</th><th>连接</th><th>耗时</th><th>大小</th><th>资源</th><th>上游主机</th><th>备注</th></tr>
    </thead>
    <tbody id="rows"></tbody>
  </table>
</main>
<script>
let paused = false;
const pauseBtn = document.getElementById('pauseBtn');
pauseBtn.onclick = () => { paused = !paused; pauseBtn.textContent = paused ? '继续刷新' : '暂停刷新'; };
document.getElementById('clearBtn').onclick = () => fetch('/__events?clear=1').then(() => { document.getElementById('rows').innerHTML = ''; });
function fmtBytes(b) { if (!b) return '-'; if (b < 1024) return b + ' B'; if (b < 1048576) return (b/1024).toFixed(1) + ' KB'; return (b/1048576).toFixed(2) + ' MB'; }
async function tick() {
  if (!paused) {
    try {
      const d = await (await fetch('/__events?limit=80')).json();
      const s = d.stats || {};
      const total = (s.mem_hits||0) + (s.upstream_ok||0);
      const hitRate = total ? (((s.mem_hits||0)/total)*100).toFixed(0) + '%' : '-';
      const kaTotal = (s.keepalive_reused||0) + (s.new_tcp||0);
      const kaRate = kaTotal ? (((s.keepalive_reused||0)/kaTotal)*100).toFixed(0) + '%' : '-';
      document.getElementById('meta').textContent = `127.0.0.1:${d.port} · 上游: ${d.upstream_proxy}`;
      document.getElementById('stats').innerHTML =
        `<span class="pill">内存命中 <b>${s.mem_hits||0}</b> (${hitRate})</span>` +
        `<span class="pill">后台预取 <b>${s.prefetch_ok||0}</b></span>` +
        `<span class="pill">长连接复用 <b>${s.keepalive_reused||0}</b>/${kaTotal} (${kaRate})</span>` +
        `<span class="pill">重试 <b>${s.retries||0}</b></span>` +
        `<span class="pill">续期 <b>${s.refreshes||0}</b></span>` +
        `<span class="pill">失败 <b>${s.errors||0}</b></span>`;
      const esc = (v) => String(v == null ? '' : v)
        .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
      const evs = (d.events || []).slice().reverse();
      document.getElementById('rows').innerHTML = evs.map(e => {
        const cls = e.code >= 400 || e.code === 0 ? (e.stage === 'ERR' ? 'bad' : 'warn') : 'ok';
        const connTxt = e.conn === 'keepalive' ? '长连接复用' : (e.conn === 'new' ? '新建TCP' : (e.conn === 'mem' ? '本地内存' : '-'));
        const stg = esc(e.stage), nm = esc(e.name), hst = esc(e.host || '-'), nt = esc(e.note || '');
        return `<tr><td class="dim">${Number(e.seq)||0}</td><td class="dim">${esc(e.ts)}</td>` +
          `<td><span class="tag ${stg}">${stg}</span></td>` +
          `<td class="${cls}">${Number(e.code)||'ERR'}</td><td class="dim">${connTxt}</td>` +
          `<td>${Number(e.ms)||0} ms</td><td>${fmtBytes(e.bytes)}</td>` +
          `<td title="${nm}">${nm}</td><td class="dim">${hst}</td><td class="dim">${nt}</td></tr>`;
      }).join('');
    } catch (_) {
      document.getElementById('meta').textContent = '等待代理重连...';
    }
  }
  setTimeout(tick, 600);
}
tick();
</script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle(self):
        try:
            super().handle()
        except OSError:
            pass

    def _send(self, code, body, ctype, extra=None, head_only=False):
        try:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Access-Control-Allow-Origin", "*")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            if not head_only and body:
                self.wfile.write(body)
        except OSError:
            pass

    def _stat(self):
        with _sessions_lock:
            items = list(_sessions.values())
        out = {
            "port": ACTIVE_PORT,
            "upstream_proxy": UPSTREAM_PROXY or "direct",
            "prefetch": PREFETCH,
            "ahead": AHEAD,
            "retries": RETRIES,
            "cache_max": CACHE_MAX,
            "session_count": len(items),
            "sessions": [],
        }
        now = time.time()
        for s in items:
            with s.cache_lock:
                cached, inits, mapped = len(s.cache), len(s.init_cache), len(s.map)
            out["sessions"].append({
                "sid": s.sid,
                "origin": s.origin,
                "base": s.base,
                "seg_host": s.seg_host,
                "token_gen": s.token_gen,
                "cached_segments": cached,
                "cached_inits": inits,
                "known_files": mapped,
                "idle_secs": round(now - s.last_access, 1),
            })
        self._send(200, json.dumps(out, ensure_ascii=False, indent=2).encode("utf-8"),
                   "application/json")

    def _events_api(self, query):
        qs = urllib.parse.parse_qs(query or "")
        if qs.get("clear") == ["1"]:
            with _events_lock:
                _events.clear()
        try:
            limit = max(1, min(250, int((qs.get("limit") or ["40"])[0])))
        except ValueError:
            limit = 40
        try:
            since = int((qs.get("since") or ["0"])[0])
        except ValueError:
            since = 0
        with _events_lock:
            evs = [e for e in _events if e["seq"] > since][-limit:]
            st = dict(_stats)
        out = {
            "port": ACTIVE_PORT,
            "upstream_proxy": UPSTREAM_PROXY or "direct",
            "stats": st,
            "events": evs,
        }
        self._send(200, json.dumps(out, ensure_ascii=False).encode("utf-8"),
                   "application/json; charset=utf-8")

    def do_HEAD(self):
        self._dispatch(head_only=True)

    def do_GET(self):
        self._dispatch(head_only=False)

    def _dispatch(self, head_only=False):
        p = urllib.parse.urlsplit(self.path)
        if p.path == "/__stat":
            return self._stat()
        if p.path == "/__events":
            return self._events_api(p.query)
        if p.path == "/__ui":
            return self._send(200, _UI_HTML.encode("utf-8"),
                              "text/html; charset=utf-8", head_only=head_only)
        if p.path == "/__open":
            return self._open_url(p.query, head_only=head_only)
        if p.scheme in ("http", "https") and p.netloc:
            if p.hostname in ("127.0.0.1", "localhost") and (p.port or 80) == ACTIVE_PORT:
                return self._local(p.path, head_only=head_only)
            return self._proxy(p, head_only=head_only)
        return self._local(p.path, head_only=head_only)

    def _open_url(self, query, head_only=False):
        qs = urllib.parse.parse_qs(query or "", keep_blank_values=False)
        raw_url = (qs.get("url") or [""])[0].strip()
        up = urllib.parse.urlsplit(raw_url)
        scheme = up.scheme.lower()
        if scheme not in ("http", "https") or not up.netloc:
            return self._send(400, b"invalid url", "text/plain", head_only=head_only)
        dest_port = up.port or (443 if scheme == "https" else 80)
        if up.hostname in ("127.0.0.1", "localhost", "::1") and dest_port == ACTIVE_PORT:
            return self._send(400, b"loopback rejected", "text/plain", head_only=head_only)
        return self._proxy(up, head_only=head_only)

    def _local(self, path, head_only=False):
        m = LOCAL_RE.match(path)
        if not m:
            return self._send(404, b"not found", "text/plain", head_only=head_only)
        sid, name = m.group(1), urllib.parse.unquote(m.group(2))
        with _sessions_lock:
            sess = _sessions.get(sid)
        if sess is None:
            return self._send(404, b"unknown session", "text/plain", head_only=head_only)
        sess.touch()

        entry = sess.upstream_for(name)
        upstream = entry[0] if entry else None
        entry_gen = entry[1] if entry else -1
        if upstream is None:
            log("本地请求未登记 %s / %s（map 有 %d 项）" % (sid, name[:44], len(sess.map)))

        if name.lower().endswith(".m3u8") or (upstream and ".m3u8" in upstream.lower()):
            target = (
                upstream if (upstream and entry_gen >= sess.token_gen)
                else sess._rebuild(upstream or name, name, from_seg_host=False)
            )
            data = final = None
            reused = False
            need_refresh = False
            t0 = time.time()
            for i in range(3):
                host_cur = urllib.parse.urlsplit(target).netloc
                try:
                    data, final, _, reused = fetch_ex(target, 5.0, 1, no_cache=True)
                    break
                except UpstreamHTTPError as e:
                    record_event("RETRY", name, code=e.code, host=host_cur,
                                 ms=(time.time() - t0) * 1000,
                                 note="m3u8 %d/3" % (i + 1))
                    log("子列表异常 %s HTTP %d (try %d/3)" % (name, e.code, i + 1))
                    if e.code in (401, 403):
                        need_refresh = True
                        break
                except Exception as e:
                    record_event("RETRY", name, code=0, host=host_cur,
                                 ms=(time.time() - t0) * 1000, note=str(e)[:36])
                    log("子列表重试 %s (%d/3): %s" % (name, i + 1, str(e)[:45]))
                time.sleep(0.3 * (i + 1))

            if data is None:
                sess.refresh(force=need_refresh, reason="m3u8 %s" % name)
                try:
                    entry2 = sess.upstream_for(name)
                    target2 = (
                        entry2[0] if (entry2 and entry2[1] >= sess.token_gen)
                        else sess._rebuild(upstream or name, name, from_seg_host=False)
                    )
                    data, final, _, reused = fetch_ex(target2, 8, 2, no_cache=True)
                except Exception as e2:
                    record_event("ERR", name, code=502,
                                 host=urllib.parse.urlsplit(target).netloc,
                                 ms=(time.time() - t0) * 1000, note=str(e2)[:40])
                    return self._send(502, str(e2).encode(), "text/plain", head_only=head_only)

            raw = data.decode("utf-8", "replace")
            is_main = (not sess.main) or (name == sess.main)
            ev_note = ""
            if is_main:
                sess.update_max_seq(raw)
                sess.main_ready.set()
            else:
                if sess.max_seq == 0:
                    sess.main_ready.wait(timeout=1.2)
                cur_seq = sess._parse_seq(raw)
                if cur_seq is not None and 3 < (sess.max_seq - cur_seq) <= 300:
                    try:
                        sdata, sfinal, _, sreused = fetch_ex(target, 5.0, 1, no_cache=True)
                        sraw = sdata.decode("utf-8", "replace")
                        sseq = sess._parse_seq(sraw)
                        if sseq is not None and sseq > cur_seq:
                            log("子列表同步修正 %s: %d -> %d (main=%d)"
                                % (name, cur_seq, sseq, sess.max_seq))
                            data, final, reused, raw = sdata, sfinal, sreused, sraw
                            ev_note = "sync-snap"
                    except Exception:
                        pass

            recovered = sess.check_stale_and_recover(name, raw, upstream)
            if recovered is not None:
                data, final, reused = recovered
                raw = data.decode("utf-8", "replace")
                ev_note = "stale-recovered"
            sess.update_max_seq(raw)
            record_event("M3U8", name, code=200,
                         host=urllib.parse.urlsplit(final).netloc,
                         conn="keepalive" if reused else "new",
                         size=len(data), ms=(time.time() - t0) * 1000,
                         note=ev_note)

            sess._scan_seg_host(raw, final, is_main=is_main)
            text, segs = sess.rewrite(raw, final)
            if is_main:
                _prefetch(sess, name, segs, raw=raw)
            return self._send(200, text.encode("utf-8"),
                              "application/vnd.apple.mpegurl", head_only=head_only)

        body = sess.get_segment(name)
        if body is None:
            return self._send(404, b"segment unavailable", "text/plain", head_only=head_only)
        if not name.endswith(INIT_EXTS):
            sess.prefetch_next(name)
        low = name.lower()
        if low.endswith(".key"):
            ctype = "application/octet-stream"
        elif low.endswith((".mp4", ".m4s", ".m4v", ".m4i")):
            ctype = "video/mp4"
        elif low.endswith((".m4a", ".aac")):
            ctype = "audio/mp4"
        else:
            ctype = "video/mp2t"
        return self._send(200, body, ctype, head_only=head_only)

    def _serve_playlist(self, sess, p, data, final, reused, t0, head_only, note=None, allow_stale_check=True):
        """重写并下发 m3u8 播放列表，同时触发预温/预取与监控记录。"""
        pl_name = os.path.basename(p.path) or "master.m3u8"
        raw = data.decode("utf-8", "replace")
        if allow_stale_check and not sess.main and "#EXT-X-STREAM-INF" not in raw:
            recovered = sess.check_stale_and_recover(pl_name, raw, final)
            if recovered is not None:
                data, final, reused = recovered
                raw = data.decode("utf-8", "replace")
                note = note or "stale-recovered"
        with sess.lock:
            sess.set_token_state(final, raw)
            do_warm = bool(sess.main and not sess._warm_started)
            if do_warm:
                sess._warm_started = True
        text, segs = sess.rewrite(raw, final)
        if do_warm:
            POOL.submit(sess.warm_main)
        elif not sess.main:
            _prefetch(sess, pl_name, segs, raw=raw)
        record_event(
            "MASTER", os.path.basename(p.path) or "index.m3u8", code=200,
            host=urllib.parse.urlsplit(final).netloc,
            conn="keepalive" if reused else "new",
            size=len(data), ms=(time.time() - t0) * 1000,
            note=note or ("main=" + sess.main if sess.main else "%d segs" % len(segs)),
        )
        log("playlist [%s] %d segs <- %s%s" % (
            sess.sid, len(segs), urllib.parse.urlsplit(final).netloc,
            ("  main=" + sess.main) if sess.main else ""))
        return self._send(200, text.encode("utf-8"),
                          "application/vnd.apple.mpegurl", head_only=head_only)

    @staticmethod
    def _pop_recent_master(sess, max_age=1.5):
        with sess.lock:
            cur = sess.recent_master
            if cur and (time.time() - cur[0]) <= max_age:
                sess.recent_master = None
                return cur
        return None

    def _recover_pinned(self, sess, p, t0, head_only, reason, min_gen=None):
        with sess.lock:
            if min_gen is None or sess.token_gen == min_gen:
                sess.pinned_url = ""
        if sess.refresh(force=True, reason=reason, min_gen=min_gen):
            rm = self._pop_recent_master(sess, max_age=5.0)
            if rm is not None:
                _, data, rfinal, rreused = rm
                return self._serve_playlist(
                    sess, p, data, rfinal, rreused, t0, head_only,
                    note="pinned-refreshed", allow_stale_check=False,
                )
            with sess.lock:
                new_pinned = sess.pinned_url
            if new_pinned:
                try:
                    data, rfinal, _, rreused = fetch_ex(new_pinned, 8, 2, no_cache=True)
                    return self._serve_playlist(
                        sess, p, data, rfinal, rreused, t0, head_only,
                        note="pinned-refreshed", allow_stale_check=False,
                    )
                except Exception:
                    pass
        return None

    def _proxy(self, p, head_only=False):
        url = urllib.parse.urlunsplit(p)
        raw_range = (self.headers.get("Range") or "").strip()
        # libmpv/ffmpeg 默认对所有流带 Range: bytes=0-；视为整文件请求以免绕过 pinned_url 与 recent_master 复用
        req_hdrs = {"Range": raw_range} if (raw_range and raw_range.lower() != "bytes=0-") else None
        t0 = time.time()

        existing_sess = None
        pinned_url = ""
        pinned_gen = None
        if not head_only and not req_hdrs:
            sid = hashlib.md5(url.encode()).hexdigest()[:12]
            with _sessions_lock:
                existing_sess = _sessions.get(sid)
            if existing_sess is not None:
                existing_sess.touch()
                # 若 refresh() 1.5s 内刚从同一入口拿回最新列表，直接复用
                rm = self._pop_recent_master(existing_sess)
                if rm is not None:
                    _, data, final, reused = rm
                    return self._serve_playlist(
                        existing_sess, p, data, final, reused, t0, head_only,
                        note="reused-refresh", allow_stale_check=False,
                    )
                with existing_sess.lock:
                    pinned_url = existing_sess.pinned_url
                    pinned_gen = existing_sess.token_gen

        # 已拿到 302 后的实际列表地址时优先直接轮询 pinned_url，避免每次 4s 轮询重撞限流入口
        fetch_url = pinned_url or url
        using_pinned = bool(pinned_url and pinned_url != url)
        resp = release = final = None
        reused = False
        max_tries = 2
        for i in range(max_tries):
            try:
                resp, final, release, reused = _pool.open_stream(fetch_url, headers=req_hdrs, timeout=10)
                break
            except UpstreamHTTPError as e:
                ehost = urllib.parse.urlsplit(e.url).netloc or urllib.parse.urlsplit(fetch_url).netloc
                if using_pinned:
                    record_event("RETRY", os.path.basename(p.path) or p.netloc, code=e.code,
                                 host=ehost, ms=(time.time() - t0) * 1000, note="pinned->refresh")
                    recovered = self._recover_pinned(
                        existing_sess, p, t0, head_only, "master %d" % e.code, min_gen=pinned_gen)
                    if recovered is not None:
                        return recovered
                    return self._send(e.code, str(e).encode(), "text/plain", head_only=head_only)

                is_last = (i == max_tries - 1) or (400 <= e.code < 500 and e.code != 403)
                record_event("ERR" if is_last else "RETRY",
                             os.path.basename(p.path) or p.netloc, code=e.code,
                             host=ehost, ms=(time.time() - t0) * 1000,
                             note=("m3u8 %d/%d" % (i + 1, max_tries)) if not is_last else "")
                if is_last:
                    return self._send(e.code, str(e).encode(), "text/plain", head_only=head_only)
                time.sleep(0.5 * (i + 1))
                continue
            except Exception as e:
                cur_host = urllib.parse.urlsplit(fetch_url).netloc
                is_last = (i == max_tries - 1)
                record_event("RETRY" if not is_last else "ERR",
                             os.path.basename(p.path) or p.netloc, code=0,
                             host=cur_host, ms=(time.time() - t0) * 1000, note=str(e)[:36])
                if is_last:
                    if using_pinned:
                        recovered = self._recover_pinned(
                            existing_sess, p, t0, head_only, "master err", min_gen=pinned_gen)
                        if recovered is not None:
                            return recovered
                    log("转发失败 %s: %s" % (fetch_url[:60], e))
                    return self._send(502, str(e).encode(), "text/plain", head_only=head_only)
            time.sleep(0.15 * (2 ** i))

        ok = False
        try:
            ctype = resp.getheader("Content-Type", "")
            cl = resp.getheader("Content-Length")
            crange = resp.getheader("Content-Range")
            aranges = resp.getheader("Accept-Ranges")
            first = resp.read(65536)
            is_playlist = (
                ".m3u8" in p.path.lower()
                or "mpegurl" in ctype.lower()
                or first.lstrip()[:7] == b"#EXTM3U"
            )
            if not is_playlist:
                # 非 m3u8 流（如 udpxy /rtp/...、HTTP TS/FLV）直接分块直通转发，同时上报 STREAM 监控事件
                stream_name = urllib.parse.urlsplit(final).path.strip("/") or p.netloc
                stream_host = urllib.parse.urlsplit(final).netloc
                stream_note = (ctype.split(";", 1)[0].strip() or "direct-stream")
                record_event(
                    "STREAM", stream_name, code=resp.status, host=stream_host,
                    conn="keepalive" if reused else "new", size=len(first),
                    ms=(time.time() - t0) * 1000, note=stream_note,
                )
                self.send_response(resp.status)
                self.send_header("Content-Type", ctype or "application/octet-stream")
                if crange:
                    self.send_header("Content-Range", crange)
                if aranges:
                    self.send_header("Accept-Ranges", aranges)
                if cl:
                    self.send_header("Content-Length", cl)
                else:
                    self.send_header("Connection", "close")
                    self.close_connection = True
                self.end_headers()
                if not head_only:
                    if first:
                        self.wfile.write(first)
                    tick_t = time.time()
                    tick_bytes = 0
                    while True:
                        chunk = resp.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        tick_bytes += len(chunk)
                        now = time.time()
                        if now - tick_t >= 4.0:
                            record_event(
                                "STREAM", stream_name, code=resp.status, host=stream_host,
                                conn="-", size=tick_bytes,
                                ms=(now - tick_t) * 1000, note="live-chunk",
                            )
                            tick_t = now
                            tick_bytes = 0
                else:
                    # HEAD 请求只需响应头与关闭上游流，绝不能 resp.read() 阻塞等待直播 EOF
                    return
                ok = True
                return

            rest = resp.read()
            ok = True
            data = first + rest
        except OSError:
            return
        except Exception as e:
            log("读取异常 %s: %s" % (url[:60], e))
            return self._send(502, str(e).encode(), "text/plain", head_only=head_only)
        finally:
            if release:
                release(ok)

        sess = session_for(url)
        return self._serve_playlist(sess, p, data, final, reused, t0, head_only)

    def do_CONNECT(self):
        host_raw, sep, port_str = self.path.rpartition(":")
        if not sep or not host_raw or ("]" in port_str):
            host_raw, port_str = self.path, "443"
        host = host_raw.strip("[]")
        try:
            port = int(port_str or 443)
        except ValueError:
            port = 443
        try:
            if KeepAlivePool._should_use_proxy(host):
                remote = socket.create_connection(
                    (_PROXY_PARSED.hostname, _PROXY_PARSED.port or 8080), timeout=15)
                req_target = "%s:%d" % (host_raw, port)
                req_connect = "CONNECT %s HTTP/1.1\r\nHost: %s\r\n" % (req_target, req_target)
                if _PROXY_AUTH:
                    req_connect += "Proxy-Authorization: %s\r\n" % _PROXY_AUTH
                remote.sendall((req_connect + "\r\n").encode())
                buf = b""
                while b"\r\n\r\n" not in buf:
                    ch = remote.recv(4096)
                    if not ch:
                        break
                    buf += ch
                if b" 200" not in buf.split(b"\r\n")[0]:
                    remote.close()
                    return self._send(502, b"tunnel refused", "text/plain")
            else:
                remote = socket.create_connection((host, port), timeout=15)
        except Exception as e:
            log("CONNECT 失败 %s: %s" % (self.path, e))
            return self._send(502, b"tunnel failed", "text/plain")

        self.send_response(200, "Connection Established")
        self.end_headers()

        def pump(src, dst):
            try:
                while True:
                    b = src.recv(65536)
                    if not b:
                        break
                    dst.sendall(b)
            except OSError:
                pass
            finally:
                try:
                    dst.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        t = threading.Thread(target=pump, args=(self.connection, remote), daemon=True)
        t.start()
        pump(remote, self.connection)
        remote.close()

    def log_message(self, fmt, *args):
        pass


def _reaper():
    while True:
        time.sleep(60)
        cutoff = time.time() - SESSION_TTL
        with _sessions_lock:
            stale = [sid for sid, s in _sessions.items() if s.last_access < cutoff]
            for sid in stale:
                del _sessions[sid]
        if stale:
            log("清理空闲会话: %s" % ", ".join(stale))


_WIN_KERNEL32 = ctypes.WinDLL("kernel32", use_last_error=True) if sys.platform == "win32" else None


def _pid_alive(pid):
    if sys.platform == "win32":
        PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
        STILL_ACTIVE = 259
        h = _WIN_KERNEL32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
        if not h:
            return ctypes.get_last_error() == 5
        try:
            code = ctypes.c_ulong()
            if _WIN_KERNEL32.GetExitCodeProcess(h, ctypes.byref(code)):
                return code.value == STILL_ACTIVE
            return False
        finally:
            _WIN_KERNEL32.CloseHandle(h)
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def _watch_parent(parent_pid, srv, port_file):
    while True:
        time.sleep(2)
        if not _pid_alive(parent_pid):
            if port_file:
                try:
                    os.remove(port_file)
                except OSError:
                    pass
            try:
                srv.shutdown()
            except Exception:
                pass
            os._exit(0)


class ExclusiveHTTPServer(ThreadingHTTPServer):
    # Windows 下 SO_REUSEADDR 允许多个进程抢占同一端口，必须关闭才能准确触发占用回落
    allow_reuse_address = (sys.platform != "win32")
    daemon_threads = True


def _bind_server(port, prefer_port):
    if prefer_port > 0:
        occupied = False
        try:
            with socket.create_connection(("127.0.0.1", prefer_port), timeout=0.08):
                occupied = True
        except OSError:
            pass
        if not occupied:
            try:
                return ExclusiveHTTPServer(("127.0.0.1", prefer_port), Handler)
            except OSError:
                pass
    return ExclusiveHTTPServer(("127.0.0.1", port), Handler)


def main():
    global ACTIVE_PORT
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--prefer-port", type=int, default=0)
    ap.add_argument("--port-file", default="")
    ap.add_argument("--parent-pid", type=int, default=0)
    ap.add_argument("--upstream-proxy", default=None)
    args, _ = ap.parse_known_args()

    if args.upstream_proxy is not None:
        _apply_upstream_proxy(args.upstream_proxy)

    srv = _bind_server(args.port, args.prefer_port)
    ACTIVE_PORT = srv.server_address[1]

    if args.port_file:
        tmp = args.port_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(str(ACTIVE_PORT))
        os.replace(tmp, args.port_file)

    print("=" * 68)
    print(" 通用跨平台 HLS 优化代理（纯标准库连接池）")
    print(" 上游代理 : %s" % (UPSTREAM_PROXY or "直连"))
    print(" 监听     : 127.0.0.1:%d" % ACTIVE_PORT)
    print(" 预取 %d 片 | 后向 %d 片 | 重试 %d 次 | 缓存 %d 片 | 按需刷新"
          % (PREFETCH, AHEAD, RETRIES, CACHE_MAX))
    print("=" * 68, flush=True)

    threading.Thread(target=_reaper, daemon=True, name="reaper").start()
    if args.parent_pid > 0:
        threading.Thread(
            target=_watch_parent, args=(args.parent_pid, srv, args.port_file),
            daemon=True, name="parent-watch",
        ).start()

    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止")
    finally:
        if args.port_file:
            try:
                os.remove(args.port_file)
            except OSError:
                pass


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except Exception:
        import traceback
        traceback.print_exc()
        if sys.stdin and sys.stdin.isatty():
            try:
                input("\n启动失败，按回车关闭窗口...")
            except Exception:
                pass
