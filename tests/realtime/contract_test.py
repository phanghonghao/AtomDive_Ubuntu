"""Cross-layer action vocabulary must not drift between the server, bridge and Swift client.

The server schema (serve/realtime/policy.py), the SD bridge validator (client/bridge/sd.py)
and the Swift decoder (client/Sources/Action.swift each keep a copy of the action names,
modifier names and key enum. This test reads all three and fails on a mismatch.
"""
import inspect
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = next(p for p in Path(__file__).resolve().parents if (p / "serve/realtime/policy.py").exists())
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from serve.realtime import policy  # noqa: E402

SD = ROOT / "client/bridge/sd.py"
SWIFT = ROOT / "client/Sources/Action.swift"


def swift_string_literals(block: str) -> list[str]:
    return [json.loads('"' + raw + '"') for raw in re.findall(r'"((?:[^"\\]|\\.)*)"', block)]


def swift_action_names(text: str) -> set[str]:
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if "var valid: Bool {" in line)
    names: set[str] = set()
    for line in lines[start + 1:]:
        match = re.match(r"\s*case\s+(.+?):\s*$", line)
        if match:
            names.update(part.strip().strip('"') for part in match.group(1).split(","))
            continue
        if re.match(r"\s*default:", line):
            break
    return names - {"default"}


def swift_modifiers(text: str) -> set[str]:
    match = re.search(r"static let shortModifiers: Set<String> = \[(.*?)\]", text, re.S)
    return set(swift_string_literals(match.group(1)))


def swift_buttons(text: str) -> set[str]:
    match = re.search(r"static let buttons: Set<String> = \[(.*?)\]", text, re.S)
    return set(swift_string_literals(match.group(1)))


def swift_keys(text: str) -> set[str]:
    named = re.search(r"static let namedKeys: \[String\] = \[(.*?)\]", text, re.S)
    lower = re.search(r'Set\("([a-z0-9]+)"\.map', text)
    punct = re.search(r"\.union\(Set\(\[(.*?)\]\)\)", text, re.S)
    return (set(swift_string_literals(named.group(1)))
            | set(lower.group(1)) | set(swift_string_literals(punct.group(1))))


@unittest.skipUnless(SD.exists() and SWIFT.exists(), "client checkout not present")
class ContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sd_text = SD.read_text()
        cls.swift_text = SWIFT.read_text()
        import client.bridge.sd as sd  # noqa: PLC0415
        cls.sd = sd
        cls.bridge_text = inspect.getsource(sd.valid_tool)

    def test_action_names_match(self):
        server = set(policy.FIELDS) | set(policy.DESKTOP_FIELDS) | policy.LIVE_PREPARATIONS
        bridge = set(re.findall(r'name == "([a-z_]+)"', self.bridge_text))
        swift = swift_action_names(self.swift_text)
        self.assertEqual(server, bridge)
        self.assertEqual(server, swift)

    def test_modifier_and_button_vocabulary_match(self):
        modifiers = set(policy.MODIFIER["enum"])
        self.assertEqual(modifiers, set(self.sd.MODIFIERS))
        self.assertEqual(modifiers, swift_modifiers(self.swift_text))
        buttons = set(policy.BUTTON["enum"])
        self.assertEqual(buttons, set(self.sd.BUTTONS))
        self.assertEqual(buttons, swift_buttons(self.swift_text))

    def test_key_enum_matches(self):
        self.assertEqual(set(policy.KEYS), set(self.sd.KEYS))
        self.assertEqual(set(policy.KEYS), swift_keys(self.swift_text))


if __name__ == "__main__":
    unittest.main()
