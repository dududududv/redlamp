"""B138. Validate the Mac app manifest against the reviewed source, never an SDK's plist."""

import plistlib
import re
import sys
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / "apps/RedlampMac/Resources/PrivacyInfo.xcprivacy"
API = "NSPrivacyAccessedAPI"
DATA = "NSPrivacyCollectedDataType"
TRACKING = "NSPrivacyTracking"
# Redlamp Mac source inventory, not a list of requirements for every Apple app.
CATEGORIES = {API + "Category" + name for name in ("UserDefaults", "FileTimestamp", "DiskSpace", "SystemBootTime")}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique_strings(values, pattern, key):
    require(isinstance(values, list) and values, f"missing {key}")
    for item in values:
        require(isinstance(item, str) and re.fullmatch(pattern, item), f"invalid {key}")
    require(len(set(values)) == len(values), f"duplicate {key}")


def entries(manifest, key, name, fields):
    items = manifest.get(key)
    require(isinstance(items, list), f"missing or invalid {key}")
    seen = set()
    for item in items:
        require(isinstance(item, dict) and set(item) == fields | {name}, f"invalid entry in {key}")
        value = item[name]
        require(isinstance(value, str) and value not in seen, f"invalid or duplicate {name}")
        seen.add(value)
        yield item


def validate(manifest):
    keys = {TRACKING, API + "Types", DATA + "s"}
    require(isinstance(manifest, dict) and keys <= set(manifest) <= keys | {TRACKING + "Domains"},
            "expected explicit tracking, collected data and API declarations")
    require(type(manifest[TRACKING]) is bool, "tracking must be a boolean")
    domains = manifest.get(TRACKING + "Domains", [])
    if manifest[TRACKING]:
        unique_strings(domains, r"[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}", "tracking domains")
    else:
        require(domains == [], "unexpected tracking domains")

    categories = set()
    for item in entries(manifest, API + "Types", API + "Type", {API + "TypeReasons"}):
        categories.add(item[API + "Type"])
        unique_strings(item[API + "TypeReasons"], r"[0-9A-F]{4}\.[1-9][0-9]*", "API reasons")
    require(CATEGORIES <= categories, "missing audited API categories: " + ", ".join(sorted(CATEGORIES - categories)))

    fields = {DATA + suffix for suffix in ("Linked", "Tracking", "Purposes")}
    for item in entries(manifest, DATA + "s", DATA, fields):
        require(re.fullmatch(DATA + "[A-Z][a-zA-Z0-9]+", item[DATA]), "invalid data type")
        for suffix in ("Linked", "Tracking"):
            require(type(item[DATA + suffix]) is bool, f"{suffix} must be a boolean")
        require(not item[DATA + "Tracking"] or manifest[TRACKING], "inconsistent tracking declaration")
        unique_strings(item[DATA + "Purposes"], DATA + r"Purpose[A-Z][a-zA-Z0-9]+", "purposes")


def check(path, source=SOURCE):
    require(path.is_file() and not path.is_symlink(), f"missing or linked privacy manifest: {path}")
    document = plistlib.loads(path.read_bytes())
    validate(document)
    require(source.is_file() and not source.is_symlink(), f"missing reviewed privacy manifest: {source}")
    reference = plistlib.loads(source.read_bytes())
    validate(reference)
    # Xcode may change the plist encoding. Reason selection and collection scope need
    # human review when the source changes. Syntax alone is insufficient.
    require(document == reference, "privacy manifest differs from reviewed source")


if __name__ == "__main__":
    try:
        check(Path(sys.argv[1]))
    except Exception as error:
        sys.exit(f"error: PrivacyInfo.xcprivacy: {error}")
