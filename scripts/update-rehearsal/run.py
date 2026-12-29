#!/usr/bin/env python3
"""Run Sparkle's install-on-quit path without release keys or a production feed."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
FRAMEWORKS = ROOT / "Tuist/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
BINARY = "Contents/MacOS/UpdateProbe"
INFO = "Contents/Info.plist"


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def require(value, message):
    if not value:
        raise RuntimeError(message)


class Feed(BaseHTTPRequestHandler):
    def do_GET(self):
        state = self.server
        state.requests.append(self.path)
        if self.path == "/appcast.xml":
            payload = state.feed
        elif self.path == "/update.zip":
            payload = state.archive
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", "application/xml" if self.path.endswith(".xml") else "application/zip")
        self.end_headers()
        if self.path == "/update.zip" and state.interrupt:
            self.wfile.write(payload[:len(payload) // 3])
            self.close_connection = True
        else:
            self.wfile.write(payload)


def compile_probe(work):
    probe = work / "probe"
    run("xcrun", "swiftc", "-parse-as-library", "-swift-version", "6", "-F", FRAMEWORKS,
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        ROOT / "apps/RedlampMac/Sources/Updates.swift", ROOT / "scripts/update-rehearsal/Probe.swift", "-o", probe)
    return probe


def identity():
    identities = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    return next(line.split()[1] for line in identities.splitlines() if '"Apple Development:' in line)


def package(probe, app, app_id, feed_url, public_key, build, signer):
    (app / BINARY).parent.mkdir(parents=True)
    shutil.copy2(probe, app / BINARY)
    run("ditto", FRAMEWORKS / "Sparkle.framework", app / "Contents/Frameworks/Sparkle.framework")
    info = dict(CFBundleName="UpdateProbe", CFBundleIdentifier=app_id, CFBundleExecutable="UpdateProbe",
                CFBundleVersion=str(build), CFBundleShortVersionString=f"1.0.{build}",
                CFBundlePackageType="APPL", LSMinimumSystemVersion="26.0", LSUIElement=True,
                SUFeedURL=feed_url, SUPublicEDKey=public_key, SUVerifyUpdateBeforeExtraction=True)
    (app / INFO).write_bytes(plistlib.dumps(info))
    framework = app / "Contents/Frameworks/Sparkle.framework"
    version = framework / "Versions/B"
    # Match the direct distribution's nested code layout.
    shutil.rmtree(version / "XPCServices")
    for item in [version / "Updater.app",
                 version / "Autoupdate", framework, app]:
        run("codesign", "--force", "--options", "runtime", "--timestamp=none", "--sign", signer, item)
    verify(app, build)


def version(app):
    return plistlib.loads((app / INFO).read_bytes())["CFBundleVersion"]


def verify(app, build):
    run("codesign", "--verify", "--deep", "--strict", app)
    require(version(app) == str(build), f"expected build {build}")


def launch(app, *args):
    result = subprocess.run([app / BINARY, *args], capture_output=True, text=True, timeout=60)
    print(result.stdout, result.stderr[-900:], flush=True)
    result.check_returncode()
    return result.stdout


def exercise(server, work, app_id):
    probe = compile_probe(work)
    local = f"http://127.0.0.1:{server.server_port}"
    current = work / "installed/UpdateProbe.app"
    new = work / "release/UpdateProbe.app"
    backup = work / "backup/UpdateProbe.app"
    signer = identity()
    with subprocess.Popen([probe, "--sign-fixtures"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          env=dict(os.environ, DYLD_FRAMEWORK_PATH=str(FRAMEWORKS)), text=True) as keys:
        try:
            key = keys.stdout.readline().strip()
            require(key, "missing temporary update public key")
            for app, build in ((current, 1), (new, 2)):
                package(probe, app, app_id, local + "/appcast.xml", key, build, signer)
            run("ditto", current, backup)
            archive = work / "update.zip"
            run("ditto", "-c", "-k", "--keepParent", new, archive)
            server.archive = archive.read_bytes()
            def sign(path):
                print(path, file=keys.stdin, flush=True)
                signature = keys.stdout.readline().strip()
                require(signature, "failed to sign fixture")
                return signature
            good = sign(archive)
            mismatch = sign(probe)
        finally:
            keys.stdin.close()
    require(keys.returncode == 0, "fixture signer failed")
    for mode in ("mismatch", "interrupted", "retry"):
        print(mode, flush=True)
        server.requests = []
        server.interrupt = mode == "interrupted"
        signature = mismatch if mode == "mismatch" else good
        server.feed = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Local test</title><item><title>Build 2</title><sparkle:version>2</sparkle:version>
<sparkle:shortVersionString>1.0.2</sparkle:shortVersionString>
<enclosure url="{local}/update.zip" sparkle:edSignature="{signature}" length="{len(server.archive)}" type="application/octet-stream"/>
</item></channel></rss>""".encode()
        result = launch(current, "--check")
        require("/appcast.xml" in server.requests and "/update.zip" in server.requests, "no download")
        if mode != "retry":
            expected = ("3001", "3002") if mode == "mismatch" else ("2001",)
            require("PROBE 1 abort" in result and any(f"CAUSE SUSparkleErrorDomain {code} " in result for code in expected),
                    "update did not fail for the expected reason")
            verify(current, 1)
            continue
        require("PROBE 1 staged" in result, "update not staged")
        for _ in range(150):
            if (current / INFO).exists() and version(current) == "2":
                break
            time.sleep(0.2)
        verify(current, 2)
        require("PROBE 2 boot" in launch(current), "installed build failed to boot")

    # An explicit local recovery from the verified prior app, never a feed downgrade.
    verify(backup, 1)
    displaced = work / "displaced.app"
    current.rename(displaced)
    try:
        backup.rename(current)
        verify(current, 1)
        require("PROBE 1 boot" in launch(current), "recovered build failed to boot")
    except BaseException:
        if current.exists():
            current.rename(backup)
        displaced.rename(current)
        raise
    print("PASS: invalid signature, truncated download, retry, upgrade, verified recovery")


def main():
    app_id = "app.redlamp.qa.updates." + uuid.uuid4().hex
    with tempfile.TemporaryDirectory(prefix="redlamp-update-") as scratch, \
            ThreadingHTTPServer(("127.0.0.1", 0), Feed) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            exercise(server, Path(scratch).resolve(), app_id)
        finally:
            server.shutdown()
            subprocess.run(["defaults", "delete", app_id], stderr=subprocess.DEVNULL)
            for directory in ("Caches", "HTTPStorages"):
                cache = Path.home() / "Library" / directory / app_id
                if cache.is_dir():
                    shutil.rmtree(cache)


if __name__ == "__main__":
    main()
