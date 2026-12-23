#!/usr/bin/env python3
"""chat.py OPTIONS...: scripts/serve.py, whose options these are, with a page at / to talk to the model from a browser."""
import os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, "../scripts")]        # serve.py: beside this file on the board
import serve

PAGE = open(os.path.join(HERE, "chat.html"), "rb").read()


class Handler(serve.Handler):
    def do_GET(self):
        if self.path.split("?")[0] != "/":
            return super().do_GET()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(PAGE)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(PAGE)


serve.Handler = Handler
if __name__ == "__main__":
    serve.main()
