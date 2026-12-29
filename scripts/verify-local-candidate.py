#!/usr/bin/env python3
"""Rehearse a clean install and a bundle replacement in an isolated directory."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
OLD_EDIT = {
    "format": "app.redlamp.edit", "modified": "2025-03-22T08:00:00Z", "snapshots": [],
    "recipe": {"processVersion": 1, "version": 3, "treatment": "color", "whiteBalance": "asShot",
               "baseLook": {"id": "redlamp/base/color", "name": "Redlamp Color", "version": 1, "amount": 100},
               "values": {"basic.exposure": 0.5}},
}


def check(app, home, image, sidecar, result):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    strings = app / "Contents/Resources/zh-Hans.lproj/Localizable.strings"
    labels = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", strings]))
    for key, value in {"Library": "图库", "Develop": "编辑", "Exposure": "曝光度",
                       "Export": "导出", "Undo": "撤销", "Save": "存储"}.items():
        if labels.get(key) != value:
            raise ValueError(key)
    if any(not value.strip() for value in labels.values()):
        raise ValueError("Empty translation")
    subprocess.run([app / "Contents/Helpers/redlamp", "render", image, "--recipe", sidecar,
                    "--size", "512", "-o", result], check=True,
                   env=dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home)), timeout=180)
    if b"512" not in subprocess.check_output(["sips", "-g", "pixelWidth", "-g", "pixelHeight", result]):
        raise ValueError("Wrong render dimensions")
    print(len(labels), "nonempty translations, process 1 render", hashlib.sha256(result.read_bytes()).hexdigest())


def main(archive, previous):
    with tempfile.TemporaryDirectory() as workspace:
        root = Path(workspace)
        home = root / "home"
        home.mkdir()
        app = root / "Redlamp.app"
        image = root / "original.ARW"
        image.write_bytes((ROOT / "tests/fixtures/raw/_DSC0009.ARW").read_bytes())
        edit = root / "edit.json"
        edit.write_text(json.dumps(OLD_EDIT))
        originals = [p.read_bytes() for p in (image, edit)]
        subprocess.run(["unzip", "-q", archive, "-d", root], check=True)
        check(app, home, image, edit, root / "clean.png")
        app.rename(root / "staging.app")
        subprocess.run(["ditto", previous, app], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        app.rename(root / "backup.app")
        (root / "staging.app").rename(app)
        check(app, home, image, edit, root / "upgrade.png")
        if [p.read_bytes() for p in (image, edit)] != originals:
            raise ValueError("Original or edit changed")
        if (root / "clean.png").read_bytes() != (root / "upgrade.png").read_bytes():
            raise ValueError("Render changed after upgrade")
        app.rename(root / "candidate.app")
        (root / "backup.app").rename(app)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        print("Install, replacement, read-only edit replay and rollback verified")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
