"""A stand-in for NewExplorer's USB Cable Mode server, for screenshots of the Windows Companion on CI.

Run: python Scripts/mock_iphone.py <port> <pin>. It answers the routes the Companion window uses with
made-up photos and files. Pictures are drawn with Pillow; nothing here is real data.
"""
import io
import json
import random
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from PIL import Image, ImageDraw, ImageFilter

PORT = int(sys.argv[1])
PIN = sys.argv[2]
NOW = time.time()

PALETTES = [
    ((255, 183, 94), (237, 100, 166)), ((86, 204, 242), (47, 128, 237)), ((168, 224, 99), (86, 171, 47)),
    ((246, 211, 101), (253, 160, 133)), ((161, 140, 209), (251, 194, 235)), ((67, 206, 162), (24, 90, 157)),
    ((255, 236, 210), (252, 182, 159)), ((44, 62, 80), (76, 161, 175)), ((240, 152, 25), (237, 222, 93)),
]

PHOTOS = []
for i in range(64):
    video = i % 9 == 4
    PHOTOS.append({
        "id": f"P{i:03d}",
        "name": f"IMG_{4120 + i:04d}." + ("MOV" if video else "HEIC"),
        "date": NOW - i * 5400,
        "is_video": video,
        "duration": 14.0 + i if video else 0,
        "width": 4032, "height": 3024,
    })

FILES = {
    "app_files": {
        "/": [("Projects", True, 0), ("Invoices 2026", True, 0), ("Trip to Djerba.pdf", False, 2_480_000),
              ("Budget.xlsx", False, 84_200), ("Notes.txt", False, 3_100), ("Drone footage.mp4", False, 912_000_000)],
        "/Projects": [("NewExplorer", True, 0), ("Logo.svg", False, 12_400), ("Roadmap.docx", False, 220_000)],
    },
    "on_my_iphone": {"/": [("Downloads", True, 0), ("Keynote", True, 0), ("Scan 12 Dec.pdf", False, 1_200_000)]},
    "icloud_drive": {"/": [("Desktop", True, 0), ("Documents", True, 0), ("Photos export.zip", False, 52_000_000)]},
}

_cache = {}


def picture(pid, size):
    key = (pid, size)
    if key in _cache:
        return _cache[key]
    rnd = random.Random(pid)
    top, bottom = PALETTES[rnd.randrange(len(PALETTES))]
    w, h = (size, size) if size <= 400 else (size, size * 3 // 4)
    img = Image.new("RGB", (w, h))
    d = ImageDraw.Draw(img)
    for y in range(h):
        t = y / max(1, h - 1)
        d.line([(0, y), (w, y)], fill=tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
    r = rnd.randint(w // 10, w // 5)
    cx, cy = rnd.randint(r, w - r), rnd.randint(r, h // 2)
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(255, 248, 230))
    for layer in range(3):
        base = h * (0.62 + 0.12 * layer)
        pts = [(0, h)]
        for x in range(0, w + 1, max(4, w // 16)):
            pts.append((x, base - rnd.randint(0, h // 6)))
        pts.append((w, h))
        shade = 40 + layer * 25
        d.polygon(pts, fill=(shade, shade + 30, shade + 45))
    img = img.filter(ImageFilter.GaussianBlur(radius=max(1, w // 200)))
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=85)
    _cache[key] = buf.getvalue()
    return _cache[key]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, code, body, ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)
        if u.path == "/_nx_usb/ping":
            return self.send(200, {"app": "NewExplorer", "version": "1.0.51", "requires_pin": True})
        if self.headers.get("x-nx-pin") != PIN:
            return self.send(401, b"Bad PIN", "text/plain")
        if u.path == "/_nx_usb/roots":
            return self.send(200, {"roots": [
                {"id": "photos", "title": "Photos", "is_photos": True},
                {"id": "app_files", "title": "App files", "is_photos": False},
                {"id": "on_my_iphone", "title": "On My iPhone", "is_photos": False},
                {"id": "icloud_drive", "title": "iCloud Drive", "is_photos": False}]})
        if u.path == "/_nx_usb/photos/albums":
            return self.send(200, {"albums": [
                {"id": "all", "title": "Recents", "count": len(PHOTOS), "builtin": True},
                {"id": "favorites", "title": "Favourites", "count": 12, "builtin": True},
                {"id": "videos", "title": "Videos", "count": sum(p["is_video"] for p in PHOTOS), "builtin": True},
                {"id": "a1", "title": "Djerba 2026", "count": 38, "builtin": False}]})
        if u.path == "/_nx_usb/photos/items":
            items = PHOTOS
            kind = q.get("kind", "all")
            if kind == "photo":
                items = [p for p in items if not p["is_video"]]
            elif kind == "video":
                items = [p for p in items if p["is_video"]]
            off, lim = int(q.get("offset", 0)), int(q.get("limit", 120))
            page = items[off:off + lim]
            return self.send(200, {"items": page, "total": len(items), "has_more": off + lim < len(items)})
        if u.path == "/_nx_usb/photos/thumb":
            return self.send(200, picture(q.get("id", ""), 320), "image/jpeg")
        if u.path == "/_nx_usb/photos/download":
            return self.send(200, picture(q.get("id", ""), 1600), "image/jpeg")
        if u.path == "/_nx_usb/files/list":
            rows = FILES.get(q.get("root", ""), {}).get(q.get("path", "/"), [])
            base = q.get("path", "/").rstrip("/")
            return self.send(200, {"entries": [
                {"name": n, "path": f"{base}/{n}", "is_dir": d, "size": s, "mtime": NOW - i * 86400 * 3}
                for i, (n, d, s) in enumerate(rows)]})
        if u.path == "/_nx_usb/files/search":
            return self.send(200, {"results": []})
        return self.send(200, {"ok": True, "state": "idle"})

    do_GET = do_POST = do_PUT = do_DELETE = do_PROPFIND = handle_any


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
