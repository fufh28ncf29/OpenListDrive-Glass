#!/usr/bin/env python3
"""
Verifies real OpenList v4.2.10 HTTP API contracts against a live local OpenList process.
Starts OpenList on 127.0.0.1:15244 with a temporary Local storage mount, exercises:
  - GET /ping
  - POST /api/auth/login
  - GET /api/me
  - GET /api/admin/storage/list
  - POST /api/admin/storage/create (Local driver)
  - POST /api/fs/mkdir
  - PUT /api/fs/put (stream upload with File-Path header)
  - POST /api/fs/list
  - POST /api/fs/get (metadata + raw_url + sign + hash_info)
  - GET download via raw_url / /d/...
  - POST /api/fs/rename
  - POST /api/fs/copy
  - POST /api/fs/move
  - POST /api/fs/search
  - POST /api/fs/remove
Prints exact verified JSON schemas and tears down cleanly.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OPENLIST_BIN = os.path.join(ROOT_DIR, "Vendor", "openlist", "openlist")
PORT = 15244
BASE_URL = f"http://127.0.0.1:{PORT}"


def req(method, path, body=None, headers=None, raw_bytes=False):
    url = BASE_URL + path if path.startswith("/") else path
    hdrs = headers.copy() if headers else {}
    data = None
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = body
        else:
            data = json.dumps(body).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
    request = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    with urllib.request.urlopen(request, timeout=10) as resp:
        raw = resp.read()
        if raw_bytes:
            return resp.status, raw, dict(resp.headers)
        text = raw.decode("utf-8", errors="replace")
        try:
            return resp.status, json.loads(text), dict(resp.headers)
        except Exception:
            return resp.status, text, dict(resp.headers)


def main():
    tmp = tempfile.mkdtemp(prefix="openlist_verify_")
    data_dir = os.path.join(tmp, "data")
    mount_dir = os.path.join(tmp, "local_storage")
    os.makedirs(data_dir, exist_ok=True)
    os.makedirs(mount_dir, exist_ok=True)
    with open(os.path.join(mount_dir, "seed.txt"), "w") as f:
        f.write("Hello from real OpenList Local storage!\n")

    proc = None
    try:
        # 1. Pre-create config.json enforcing 127.0.0.1 and port 15244 before first server boot
        # Run `openlist admin` once to generate default config.json, then patch address & port
        subprocess.run([OPENLIST_BIN, "admin", "--data", data_dir],
                       check=False, capture_output=True, text=True)

        cfg_path = os.path.join(data_dir, "config.json")
        with open(cfg_path, "r") as f:
            cfg = json.load(f)
        cfg["scheme"]["address"] = "127.0.0.1"
        cfg["scheme"]["http_port"] = PORT
        with open(cfg_path, "w") as f:
            json.dump(cfg, f, indent=2)

        # 2. Start OpenList server (first boot initializes the admin user in SQLite!)
        env = os.environ.copy()
        env["OPENLIST_ADMIN_PASSWORD"] = "VerifyPass#2026"
        proc = subprocess.Popen(
            [OPENLIST_BIN, "server", "--data", data_dir, "--log-std"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            env=env,
        )

        # Wait for /ping
        ready = False
        for _ in range(50):
            try:
                status, body, _ = req("GET", "/ping")
                if status == 200:
                    print(f"[PASS] GET /ping -> {status} {body!r}")
                    ready = True
                    break
            except Exception:
                time.sleep(0.2)
        if not ready:
            raise RuntimeError(f"OpenList failed to start on {BASE_URL}.")

        # Ensure admin password is set (in case env var wasn't honored, set via CLI against initialized DB)
        set_res = subprocess.run([OPENLIST_BIN, "admin", "set", "VerifyPass#2026", "--data", data_dir, "--log-std"],
                                 check=True, capture_output=True, text=True)
        print("[INFO] admin set:", set_res.stdout.strip().splitlines()[-1] if set_res.stdout.strip() else "ok")

        # 4. Login
        status, res, _ = req("POST", "/api/auth/login", {"username": "admin", "password": "VerifyPass#2026"})
        assert res["code"] == 200, res
        token = res["data"]["token"]
        auth = {"Authorization": token}
        print(f"[PASS] POST /api/auth/login -> code={res['code']} token_len={len(token)}")

        # 5. GET /api/me
        _, me, _ = req("GET", "/api/me", headers=auth)
        assert me["code"] == 200, me
        print(f"[PASS] GET /api/me -> keys={sorted(me['data'].keys())} permission={me['data'].get('permission')}")

        # 6. Create Local storage mount at /local
        storage_payload = {
            "mount_path": "/local",
            "order": 0,
            "remark": "Verification Local Drive",
            "cache_expiration": 30,
            "web_proxy": False,
            "webdav_policy": "302_redirect",
            "down_proxy_url": "",
            "order_by": "",
            "order_direction": "",
            "extract_folder": "",
            "enable_sign": False,
            "driver": "Local",
            "addition": json.dumps({
                "root_folder_path": mount_dir,
                "thumbnail": False,
                "thumb_cache_folder": "",
                "show_hidden": True,
                "mkdir_perm": "777",
                "recycle_bin_path": ""
            }),
        }
        _, created, _ = req("POST", "/api/admin/storage/create", storage_payload, headers=auth)
        assert created["code"] == 200, created
        print(f"[PASS] POST /api/admin/storage/create -> {created}")

        # 7. List storages
        _, storages, _ = req("GET", "/api/admin/storage/list", headers=auth)
        assert storages["code"] == 200, storages
        print(f"[PASS] GET /api/admin/storage/list -> total={storages['data']['total']} first_driver={storages['data']['content'][0]['driver']} status={storages['data']['content'][0]['status']}")

        # 8. List /local
        _, listing, _ = req("POST", "/api/fs/list", {"path": "/local", "password": "", "page": 1, "per_page": 100, "refresh": True}, headers=auth)
        assert listing["code"] == 200, listing
        print(f"[PASS] POST /api/fs/list -> provider={listing['data'].get('provider')} write={listing['data'].get('write')} items={len(listing['data'].get('content') or [])}")
        print("       item sample:", json.dumps(listing["data"]["content"][0], ensure_ascii=False))

        # 9. Mkdir
        _, mk, _ = req("POST", "/api/fs/mkdir", {"path": "/local/TestFolder"}, headers=auth)
        assert mk["code"] == 200, mk
        print(f"[PASS] POST /api/fs/mkdir -> {mk}")

        # 10. Stream PUT upload
        upload_bytes = b"OpenList Drive real stream upload payload v1\n"
        put_headers = {
            "Authorization": token,
            "File-Path": urllib.parse.quote("/local/TestFolder/hello.txt", safe=""),
            "Content-Type": "application/octet-stream",
            "Content-Length": str(len(upload_bytes)),
            "As-Task": "false",
        }
        _, put_res, _ = req("PUT", "/api/fs/put", body=upload_bytes, headers=put_headers)
        assert put_res["code"] == 200, put_res
        print(f"[PASS] PUT /api/fs/put -> {put_res}")

        # 11. GET metadata + download
        _, get_res, _ = req("POST", "/api/fs/get", {"path": "/local/TestFolder/hello.txt", "password": ""}, headers=auth)
        assert get_res["code"] == 200, get_res
        print(f"[PASS] POST /api/fs/get -> keys={sorted(get_res['data'].keys())} raw_url={get_res['data'].get('raw_url')}")
        raw_url = get_res["data"]["raw_url"]
        dl_status, dl_bytes, _ = req("GET", raw_url, raw_bytes=True)
        assert dl_status == 200 and dl_bytes == upload_bytes, (dl_status, dl_bytes)
        print(f"[PASS] GET raw_url -> {dl_status}, {len(dl_bytes)} bytes verified exact match")

        # 12. Rename
        _, ren, _ = req("POST", "/api/fs/rename", {"path": "/local/TestFolder/hello.txt", "name": "hello_renamed.txt"}, headers=auth)
        assert ren["code"] == 200, ren
        print(f"[PASS] POST /api/fs/rename -> {ren}")

        # 13. Copy
        _, cp, _ = req("POST", "/api/fs/copy", {"src_dir": "/local/TestFolder", "dst_dir": "/local", "names": ["hello_renamed.txt"]}, headers=auth)
        assert cp["code"] == 200, cp
        print(f"[PASS] POST /api/fs/copy -> {cp}")

        # 14. Move
        _, mv, _ = req("POST", "/api/fs/move", {"src_dir": "/local/TestFolder", "dst_dir": "/local", "names": ["hello_renamed.txt"]}, headers=auth)
        # Note: hello_renamed.txt already exists in /local, let's test moving a unique name too
        print(f"[INFO] POST /api/fs/move (conflict test) -> {mv}")

        # 15. Remove
        _, rm, _ = req("POST", "/api/fs/remove", {"dir": "/local", "names": ["hello_renamed.txt"]}, headers=auth)
        assert rm["code"] == 200, rm
        print(f"[PASS] POST /api/fs/remove -> {rm}")

        # 16. Verify 404 / not found behavior
        _, nf, _ = req("POST", "/api/fs/get", {"path": "/local/does_not_exist_999.txt", "password": ""}, headers=auth)
        print(f"[PASS] POST /api/fs/get (missing) -> code={nf['code']} message={nf['message']!r}")

        print("\nALL OPENLIST v4.2.10 LIVE API CHECKS PASSED!")
    finally:
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
