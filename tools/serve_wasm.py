from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class IsolatedHandler(SimpleHTTPRequestHandler):
    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        super().end_headers()


if __name__ == "__main__":
    build_dir = Path(__file__).resolve().parent.parent / "build"
    if not build_dir.is_dir():
        raise SystemExit(f"Build directory not found: {build_dir}")

    handler = partial(IsolatedHandler, directory=str(build_dir))
    with ThreadingHTTPServer(("127.0.0.1", 8000), handler) as server:
        print("Serving Nev at http://127.0.0.1:8000/", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            print("\nServer stopped.")
