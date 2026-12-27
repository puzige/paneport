"""Evaluate counter deltas. An incomplete or unprivileged run is never a native pass."""
from collections import Counter
import json
from pathlib import Path
import sys

SCENES = ("uncovered", "same-process", "external-two", "external-one")
CLICK = ("down", "up", "click")
TYPED = ("key", "release", "input", "chars", "letters")


def evaluate(row):
    if any(row[key] for key in ("frontChanged", "stackChanged", "shieldLostKey")) or not row["samples"]:
        return "foreground/stack changed"
    a, b = row["changes"]["A"], row["changes"].get("B", {})
    if row["shieldEvents"] or any(b.get(k) for k in CLICK + TYPED + ("other",)):
        return "wrong recipient"
    if row["kind"] in ("both", "mouse") and not all(a.get(k) == 1 for k in CLICK):
        return "no complete click"
    if row["kind"] in ("both", "key") and not all(a.get(k) == 1 for k in TYPED):
        return "no complete text"
    if a.get("offPoint") or a.get("other"):
        return "unexpected event/point"
    if a.get("focus") or a.get("blur") or b.get("focus") or b.get("blur"):
        return "page focus changed"
    if row["browserFocus"] != "stable":
        return "browser focus " + row["browserFocus"]
    if a.get("meta"):
        return "modified click"
    return "delivered, focus stable"


def summarize(data):
    counts = Counter()
    for trial in data.get("trials", []):
        key = (trial["scene"], trial["mode"], trial["kind"])
        counts[key + (evaluate(trial),)] += 1
    for key, count in counts.items():
        print(*key, count, sep="\t")
    if not data.get("finished") or data.get("failure"):
        print("Incomplete run", data.get("failure", "missing completion"))
        return 2
    if not data.get("native"):
        print("Control only. Native authorization unavailable.")
        return 2
    for scene in SCENES:
        rows = [row for row in data["trials"] if row["scene"] == scene
                and row["mode"] == "relative" and row["kind"] == "both"]
        if not rows:
            print("Missing native trials", scene)
            return 2
        if not all(evaluate(row) == "delivered, focus stable" for row in rows):
            print("Native click + key did not meet all acceptance criteria")
            return 1
    print("Combined native trials met acceptance criteria")
    return 0


if __name__ == "__main__":
    sys.exit(summarize(json.loads(Path(sys.argv[1]).read_text())))
