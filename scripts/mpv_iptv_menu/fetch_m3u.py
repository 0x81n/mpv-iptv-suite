#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
IPTV 多 M3U 订阅解析与缓存同步脚本（纯 Python 标准库，跨平台 Windows / macOS）

功能：
1. 读取 script-opts/iptv_sources.txt（支持远程 http(s) 订阅与本地 .m3u/.m3u8 文件）。
2. 自动识别编码（UTF-8 BOM / UTF-8 / GB18030）与 gzip 压缩响应。
3. 解析 #EXTINF 属性（group-title、tvg-name、tvg-logo）与 #EXTGRP 分组。
4. 支持配置或继承 mpv_iptv_proxy.conf 的上游代理，并将结果写入缓存 JSON 供 mpv 秒开选台。
"""
import argparse
import gzip
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

UA = ("Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 "
      "Chrome/124.0.0.0 Mobile Safari/537.36")
ATTR_RE = re.compile(r'([A-Za-z0-9_-]+)\s*=\s*"([^"]*)"')


def _split_extinf(line):
    """拆分 #EXTINF 行，返回 (attr_text, title)。"""
    body = line[len("#EXTINF:"):]
    in_quote = False
    comma_idx = -1
    for i, ch in enumerate(body):
        if ch == '"':
            in_quote = not in_quote
        elif ch == "," and not in_quote:
            comma_idx = i
            break
    if comma_idx >= 0:
        return body[:comma_idx], body[comma_idx + 1:].strip()
    return body, ""


def _decode_text(raw):
    if raw[:2] == b"\x1f\x8b":
        try:
            raw = gzip.decompress(raw)
        except Exception:
            pass
    for enc in ("utf-8-sig", "utf-8", "gb18030"):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", "replace")


def parse_m3u(text):
    """解析 M3U 文本，返回频道列表 [{name, group, url, logo}, ...]。"""
    channels = []
    cur_title = ""
    cur_group = ""
    cur_logo = ""
    extgrp = ""
    in_extinf = False

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("#EXTINF:"):
            attr_str, title = _split_extinf(line)
            attrs = {k.lower(): v.strip() for k, v in ATTR_RE.findall(attr_str)}
            cur_title = title or attrs.get("tvg-name") or attrs.get("tvg-id") or ""
            cur_group = attrs.get("group-title") or extgrp or "未分组"
            cur_logo = attrs.get("tvg-logo") or ""
            in_extinf = True
            continue
        if line.startswith("#EXTGRP:"):
            extgrp = line[len("#EXTGRP:"):].strip() or "未分组"
            if in_extinf and (not cur_group or cur_group == "未分组"):
                cur_group = extgrp
            continue
        if line.startswith("#"):
            continue

        # URL 行
        url = line
        if url.startswith(("http://", "https://", "rtmp://", "rtsp://", "udp://", "rtp://")):
            name = cur_title or os.path.basename(urllib.parse.urlsplit(url).path) or url
            group = cur_group or extgrp or "未分组"
            channels.append({
                "name": name,
                "group": group,
                "url": url,
            })
        cur_title = ""
        cur_group = ""
        cur_logo = ""
        in_extinf = False

    return channels


def _read_proxy_conf(conf_dirs):
    if isinstance(conf_dirs, str):
        conf_dirs = [conf_dirs]
    for conf_dir in conf_dirs:
        if not conf_dir:
            continue
        for fname in ("mpv_iptv_proxy.conf", "hls_proxy.conf"):
            p = os.path.join(conf_dir, fname)
            if not os.path.isfile(p):
                continue
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as f:
                    for line in f:
                        s = line.strip()
                        if not s or s.startswith("#") or "=" not in s:
                            continue
                        k, v = s.split("=", 1)
                        if k.strip() == "upstream_proxy":
                            return v.strip()
            except OSError:
                pass
    return ""


def _resolve_proxy(mode, default_proxy, conf_dir):
    m = (mode or "auto").strip()
    low = m.lower()
    if low in ("direct", "none", "off"):
        return ""
    if low == "proxy":
        m = default_proxy or "auto"
        low = m.lower()
    if low != "auto":
        return m if "://" in m else ("http://" + m)

    # auto：优先读参数/mpv_iptv_proxy.conf -> 环境变量 -> 系统代理 -> 7890 -> 直连
    cand = (default_proxy or "").strip()
    if cand and cand.lower() not in ("auto", "direct", "none", "off"):
        return cand if "://" in cand else ("http://" + cand)
    if cand.lower() in ("direct", "none", "off"):
        return ""

    hp = _read_proxy_conf(conf_dir)
    if hp:
        if hp.lower() in ("direct", "none", "off"):
            return ""
        return hp if "://" in hp else ("http://" + hp)

    env_val = (os.environ.get("HLS_PROXY") or os.environ.get("HTTP_PROXY") or "").strip()
    if env_val:
        return env_val if "://" in env_val else ("http://" + env_val)

    try:
        sp = urllib.request.getproxies()
        for k in ("http", "https"):
            val = (sp.get(k) or "").strip()
            if val:
                return val if "://" in val else ("http://" + val)
    except Exception:
        pass

    try:
        with socket.create_connection(("127.0.0.1", 7890), timeout=0.15):
            return "http://127.0.0.1:7890"
    except OSError:
        return ""


def _fetch_via_curl(url, proxy_url, timeout=35):
    curl_bin = shutil.which("curl")
    if not curl_bin:
        return None
    cmd = [
        curl_bin, "-sS", "-L", "-f",
        "--max-redirs", "8",
        "--connect-timeout", "15",
        "--max-time", str(timeout),
        "--retry", "2",
        "--retry-delay", "1",
        "-A", UA,
        "-H", "Cache-Control: no-cache",
    ]
    if proxy_url:
        cmd.extend(["-x", proxy_url])
    else:
        cmd.extend(["--noproxy", "*"])
    cmd.append(url)
    kw = {"capture_output": True, "timeout": timeout + 10}
    if sys.platform == "win32":
        kw["creationflags"] = 0x08000000
    r = subprocess.run(cmd, **kw)
    if r.returncode != 0:
        err = (r.stderr or b"").decode("utf-8", "replace").strip()
        raise RuntimeError(err or ("curl exit %d" % r.returncode))
    if not r.stdout:
        raise RuntimeError("empty response body")
    return r.stdout


def _fetch_via_urllib(url, proxy_url, timeout=30, retries=3):
    last = None
    for i in range(retries):
        req = urllib.request.Request(
            url,
            headers={
                "User-Agent": UA,
                "Accept": "*/*",
                "Accept-Encoding": "gzip, identity",
                "Cache-Control": "no-cache",
            },
        )
        if proxy_url:
            opener = urllib.request.build_opener(
                urllib.request.ProxyHandler({"http": proxy_url, "https": proxy_url})
            )
        else:
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(req, timeout=timeout) as resp:
                return resp.read()
        except Exception as e:
            last = e
            if i + 1 < retries:
                time.sleep(0.8 * (2 ** i))
    raise last


def _fetch_once(url, proxy_url, timeout=35):
    try:
        res = _fetch_via_curl(url, proxy_url, timeout=timeout)
        if res is not None:
            return res
    except Exception:
        if not shutil.which("curl"):
            raise
        # 若 curl 失败，再用 urllib 重试一轮兜底
        try:
            return _fetch_via_urllib(url, proxy_url, timeout=min(timeout, 30), retries=2)
        except Exception as ue:
            raise ue
    return _fetch_via_urllib(url, proxy_url, timeout=min(timeout, 30), retries=3)


def _fetch_url(url, proxy_url, allow_direct_fallback=False, timeout=35):
    try:
        return _fetch_once(url, proxy_url, timeout=timeout)
    except Exception as first_err:
        if allow_direct_fallback and proxy_url:
            try:
                return _fetch_once(url, "", timeout=timeout)
            except Exception:
                pass
        raise first_err


def _parse_sources(sources_file, extra_sources):
    items = []
    seen = set()

    def add_line(raw):
        s = raw.strip()
        if not s or s.startswith("#"):
            return
        parts = [x.strip() for x in s.split("|")]
        if len(parts) == 1:
            url = parts[0]
            p = urllib.parse.urlsplit(url)
            name = p.netloc or os.path.basename(url) or ("订阅%d" % (len(items) + 1))
            proxy_mode = "auto"
        elif len(parts) == 2:
            name, url = parts[0], parts[1]
            proxy_mode = "auto"
        else:
            name, url, proxy_mode = parts[0], parts[1], parts[2]
        if not url or url in seen:
            return
        seen.add(url)
        items.append({
            "id": hashlib.md5(url.encode("utf-8")).hexdigest()[:10],
            "name": name or ("订阅%d" % (len(items) + 1)),
            "url": url,
            "proxy_mode": proxy_mode or "auto",
        })

    if sources_file and os.path.isfile(sources_file):
        with open(sources_file, "r", encoding="utf-8-sig", errors="replace") as f:
            for ln in f:
                add_line(ln)

    if extra_sources:
        for chunk in extra_sources.split(";"):
            add_line(chunk)

    return items


def sync_all(sources_file, cache_dir, mpv_dir, ttl_mins=360, force=False,
             default_proxy="auto", extra_sources="", only=""):
    os.makedirs(cache_dir, exist_ok=True)
    conf_dir = [
        os.path.join(mpv_dir, "script-opts") if mpv_dir else "",
        os.path.dirname(sources_file) if sources_file else "",
    ]
    sources = _parse_sources(sources_file, extra_sources)
    ttl_sec = max(1, ttl_mins) * 60
    now = time.time()
    only_val = (only or "").strip()

    def _is_target(src):
        if not only_val:
            return True
        return src["id"] == only_val or src["name"] == only_val

    target_sources = [s for s in sources if _is_target(s)]
    if only_val and not target_sources:
        target_sources = []

    prog_path = os.path.join(cache_dir, "sync_progress.json")
    prog_lock = threading.Lock()
    prog_order = [s["id"] for s in target_sources]
    prog_map = {
        s["id"]: {"id": s["id"], "name": s["name"], "state": "pending", "count": 0, "err": ""}
        for s in target_sources
    }

    def _write_progress():
        done = sum(1 for item in prog_map.values() if item["state"] not in ("pending", "fetching"))
        payload = {
            "done": done,
            "total": len(prog_order),
            "items": [prog_map[k] for k in prog_order],
        }
        tmp_p = prog_path + ".tmp"
        try:
            with open(tmp_p, "w", encoding="utf-8") as pf:
                json.dump(payload, pf, ensure_ascii=False)
            os.replace(tmp_p, prog_path)
        except OSError:
            pass

    def _set_prog(sid, state, count=0, err=""):
        with prog_lock:
            if sid in prog_map:
                prog_map[sid]["state"] = state
                prog_map[sid]["count"] = count
                prog_map[sid]["err"] = err
            _write_progress()

    with prog_lock:
        _write_progress()

    def sync_one(src):
        sid = src["id"]
        is_target = _is_target(src)
        raw_cache = os.path.join(cache_dir, f"src_{sid}.m3u")
        is_remote = src["url"].startswith(("http://", "https://"))
        raw_bytes = None
        source_status = "cached"
        fetched_at = 0
        err_msg = None
        did_update = False

        if is_remote:
            if not is_target:
                need_fetch = False
            else:
                need_fetch = force or bool(only_val) or (not os.path.isfile(raw_cache))
                if not need_fetch:
                    try:
                        mtime = os.path.getmtime(raw_cache)
                        fetched_at = int(mtime)
                        if (now - mtime) >= ttl_sec:
                            need_fetch = True
                    except OSError:
                        need_fetch = True

            if need_fetch:
                _set_prog(sid, "fetching")
                proxy_url = _resolve_proxy(src["proxy_mode"], default_proxy, conf_dir)
                allow_fb = (src["proxy_mode"] or "auto").strip().lower() == "auto"
                try:
                    raw_bytes = _fetch_url(src["url"], proxy_url, allow_direct_fallback=allow_fb)
                    tmp = raw_cache + ".tmp"
                    with open(tmp, "wb") as wf:
                        wf.write(raw_bytes)
                    os.replace(tmp, raw_cache)
                    fetched_at = int(time.time())
                    source_status = "updated"
                    did_update = True
                except Exception as e:
                    err_msg = f"{src['name']}: {str(e)[:80]}"
                    if os.path.isfile(raw_cache):
                        source_status = "stale_cache"
                    else:
                        source_status = "error"

            if raw_bytes is None and os.path.isfile(raw_cache):
                with open(raw_cache, "rb") as rf:
                    raw_bytes = rf.read()
                fetched_at = int(os.path.getmtime(raw_cache))
        else:
            if not is_target:
                pass
            else:
                _set_prog(sid, "fetching")
            local_path = src["url"]
            if not os.path.isabs(local_path):
                local_path = os.path.join(mpv_dir, local_path)
            if os.path.isfile(local_path):
                with open(local_path, "rb") as rf:
                    raw_bytes = rf.read()
                fetched_at = int(os.path.getmtime(local_path))
                source_status = "local"
            else:
                err_msg = f"{src['name']}: 文件不存在 ({local_path})"
                source_status = "error"

        channels = parse_m3u(_decode_text(raw_bytes)) if raw_bytes else []
        groups = []
        group_counts = {}
        for ch in channels:
            g = ch["group"]
            if g not in group_counts:
                groups.append(g)
                group_counts[g] = 0
            group_counts[g] += 1

        _set_prog(sid, source_status, len(channels), err_msg or "")

        return {
            "source": {
                "id": sid,
                "name": src["name"],
                "url": src["url"],
                "status": source_status,
                "updated_at": fetched_at,
                "count": len(channels),
                "groups": [{"name": g, "count": group_counts[g]} for g in groups],
                "channels": channels,
            },
            "err": err_msg,
            "updated": did_update,
        }

    out_sources = []
    total_channels = 0
    errors = []
    updated_count = 0

    if sources:
        with ThreadPoolExecutor(max_workers=min(6, len(sources))) as pool:
            for item in pool.map(sync_one, sources):
                s = item["source"]
                out_sources.append(s)
                total_channels += s["count"]
                if item["err"]:
                    errors.append(item["err"])
                if item["updated"]:
                    updated_count += 1

    catalog = {
        "generated_at": int(time.time()),
        "sources_file": sources_file,
        "sources": out_sources,
        "total_channels": total_channels,
        "errors": errors,
    }
    cat_path = os.path.join(cache_dir, "catalog.json")
    tmp_cat = cat_path + ".tmp"
    with open(tmp_cat, "w", encoding="utf-8") as cf:
        json.dump(catalog, cf, ensure_ascii=False)
    os.replace(tmp_cat, cat_path)

    return {
        "ok": True,
        "catalog": cat_path,
        "sources_count": len(out_sources),
        "updated_count": updated_count,
        "total_channels": total_channels,
        "errors": errors,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sources-file", required=True)
    ap.add_argument("--cache-dir", required=True)
    ap.add_argument("--mpv-dir", required=True)
    ap.add_argument("--ttl-mins", type=int, default=360)
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--default-proxy", default="auto")
    ap.add_argument("--extra-sources", default="")
    ap.add_argument("--only", default="")
    args = ap.parse_args()

    res = sync_all(
        sources_file=args.sources_file,
        cache_dir=args.cache_dir,
        mpv_dir=args.mpv_dir,
        ttl_mins=args.ttl_mins,
        force=args.force,
        default_proxy=args.default_proxy,
        extra_sources=args.extra_sources,
        only=args.only,
    )
    print(json.dumps(res, ensure_ascii=False))


if __name__ == "__main__":
    main()
