"""Run browser feedback regression cases against an isolated loopback server and WAIHarness."""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
from threading import Thread
import time


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/redirect", "/broken"):
            self.send_response(302)
            self.send_header("Location", "/next" if self.path == "/redirect" else "/drop")
            self.end_headers()
            return
        if self.path == "/drop":
            self.close_connection = True
            return
        if self.path == "/next?first":
            time.sleep(1)
        if self.path == "/short":
            time.sleep(0.15)
        if self.path == "/empty":
            self.send_response(204)
            self.end_headers()
            return
        if self.path == "/resource":
            time.sleep(8)
        if self.path == "/next":
            time.sleep(0.4)
        body = """<!doctype html><title>Fixture</title>
            <input aria-label="Name">
            <button aria-expanded="false" aria-controls="panel"
                onclick="this.setAttribute('aria-expanded','true')">Expand</button><div id="panel"></div>
            <a href="/empty">Cancel</a>
            <button onclick="window.open('/popup')">Immediate</button>
            <button onclick="setTimeout(()=>window.open('/popup'),100)">Later</button>
            <button onclick="window.open('').document.write('<p>Written</p>')">Write</button>
            <button onclick="window.open('').location.href='/next'">Forward</button>
            <button onclick="fetch('/data').then(()=>setTimeout(()=>this.textContent='Updated',150))">Fetch</button>
            <div style="height:3200px">Contents</div>"""
        if self.path == "/early":
            body += '<img src="/short">'
        if self.path == "/old":
            body += '<img src="/resource">'
        if self.path == "/next":
            body += '<p>Destination</p>'
        if self.path == "/popup":
            body = "<title>Popup</title><script>setTimeout(()=>window.close(),200)</script>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        try:
            self.wfile.write(body.encode())
        except BrokenPipeError:
            pass


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        origin = f"http://127.0.0.1:{server.server_port}"
        binary = Path(sys.argv[1]) / "Contents/MacOS/WAIHarness"
        subprocess.run([binary], env={**os.environ, "WAI_FEEDBACK_ORIGIN": origin}, check=True, timeout=75)
