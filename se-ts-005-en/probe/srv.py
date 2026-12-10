import http.server, socketserver, sys
ip, port = sys.argv[1], int(sys.argv[2])
BIG = b"x" * 200000
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b = BIG if self.path.startswith("/big") else b"ok\n"
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True; allow_reuse_address = True
S((ip, port), H).serve_forever()
