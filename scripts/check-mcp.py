#!/usr/bin/env python3
"""Verify both stdio modes from outside the checkout, using the synthetic chart only."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

STUDIO = {"schema", "list_images", "list_recipes", "render", "contact_sheet", "compare",
          "fingerprint", "fit_to_fingerprint", "lint", "save_candidate"}
DESKTOP = {"inspect_photo", "edit_and_review", "request_access", "current_photo", "selection", "current_recipe", "histogram", "preview", "apply_adjustments",
           "agent_status", "request_user_action", "finish_edit", "apply_mask", "request_batch"}


def run(executable, desktop):
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, REDLAMP_ROOT=tmp)
        env.pop("REDLAMP_DESKTOP_SESSION", None)
        if desktop:
            env["REDLAMP_DESKTOP_SESSION"] = ""  # Never invite a running editor during the closed-session smoke test.
        recipe = "redlamp/essentials/punchy"
        chart = {"image": "chart", "run": "test"}
        images = {"images": ["chart"]}
        calls = {
            "schema": {}, "list_images": {}, "list_recipes": {},
            "render": dict(chart, recipe=recipe, size=192),
            "contact_sheet": dict(images, recipes=[recipe], run="test", tile=128),
            "compare": dict(chart, a=recipe, b=recipe),
            "fingerprint": images,
            "fit_to_fingerprint": dict(images, references=["chart"], evaluations=2),
            "lint": {"recipe": recipe},
            "save_candidate": dict(images, run="test", recipe=recipe),
        }
        if desktop:
            calls.update({name: {} for name in DESKTOP})
        queries = [("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                   "clientInfo": {"name": "redlamp-check", "version": "1"}}),
                   ("tools/list", {}), ("ping", {})]
        queries.extend(("tools/call", {"name": name, "arguments": args}) for name, args in calls.items())
        invalid = [
            ("render", dict(chart, recipe=recipe, size=0)),
            ("render", dict(chart, recipe=recipe, run="../escape")),
            ("fit_to_fingerprint", dict(images, references=["chart"], seed=-1)),
        ]
        queries.extend(("tools/call", {"name": name, "arguments": args}) for name, args in invalid)
        stream = "".join(json.dumps(dict(jsonrpc="2.0", id=i, method=m, params=p)) + "\n"
                         for i, (m, p) in enumerate(queries))
        args = [executable, "mcp"] + (["--desktop"] if desktop else [])
        process = subprocess.run(args, cwd=tmp, env=env, input=stream, text=True, capture_output=True, timeout=150)
        if process.returncode:
            raise RuntimeError((process.returncode, process.stderr[-500:]))
        responses = [json.loads(line) for line in process.stdout.splitlines()]
        assert [r["id"] for r in responses] == list(range(len(queries)))
        assert responses[0]["result"]["capabilities"].get("tools") is not None
        tools = responses[1]["result"]["tools"]
        assert {t["name"] for t in tools} == (DESKTOP if desktop else STUDIO)
        if desktop:
            schemas = {tool["name"]: tool["inputSchema"] for tool in tools}
            edit = schemas["edit_and_review"]
            assert set(edit["required"]) == {"request", "revision", "photo", "adjustments"}
            assert "target" in schemas["apply_mask"]["required"]
            assert set(edit["properties"]["target"]["enum"]) == {
                "subject", "sky", "people", "linear", "radial", "luminanceRange", "colorRange"
            }
            assert edit["properties"]["geometry"]["maxItems"] == 4
            assert "inspect_photo" in responses[0]["result"]["instructions"]
        for name, response in zip(calls, responses[3:]):
            result = response["result"]
            assert bool(result.get("isError")) == desktop, (name, str(result)[:180])
            assert result["content"][0]["text"]
            if not desktop and name in {"render", "contact_sheet", "compare"}:
                assert result["content"][1]["type"] == "image"
        assert all(r["result"].get("isError") for r in responses[-len(invalid):])
        if desktop:
            assert not list(Path(tmp).iterdir())
        else:
            assert not Path(tmp, "build/escape").exists()
            assert list(Path(tmp, "build/recipe-runs/test").rglob("*.redrecipe"))
        print(executable.parent.name, "desktop closed" if desktop else "studio", len(tools), "tools passed")


if __name__ == "__main__":
    if len(sys.argv) < 2 or not __debug__:
        sys.exit("Run without -O and pass at least one path to the redlamp executable.")
    for path in sys.argv[1:]:
        for mode in (True, False):
            run(Path(path).resolve(strict=True), mode)
