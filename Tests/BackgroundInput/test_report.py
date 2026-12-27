"""Offline regression assertions for the acceptance criteria."""
import contextlib
import io
import unittest
from report import SCENES, evaluate, summarize


def trial(scene):
    return dict(scene=scene, kind="both", mode="relative", samples=40,
                changes={"A": dict(down=1, up=1, click=1, key=1, release=1,
                                   input=1, chars=1, letters=1), "B": {}},
                frontChanged=False, stackChanged=False, shieldLostKey=False, shieldEvents=0,
                browserFocus="stable")


class Scoring(unittest.TestCase):
    def test_focus_and_delivery_are_independent(self):
        for key in ("focus", "blur", "other", "offPoint", "meta"):
            row = trial("same-process")
            row["changes"]["A"][key] = 1
            self.assertNotEqual(evaluate(row), "delivered, focus stable", key)
        for key in ("frontChanged", "stackChanged", "shieldLostKey", "shieldEvents"):
            row = trial("external-two")
            row[key] = True
            self.assertNotEqual(evaluate(row), "delivered, focus stable", key)
        for status in ("changed", "unknown"):
            row = trial("external-two")
            row["browserFocus"] = status
            self.assertNotEqual(evaluate(row), "delivered, focus stable")

    def test_wrong_window_even_if_target_received_click(self):
        row = trial("same-process")
        row["changes"]["B"]["key"] = 1
        self.assertEqual(evaluate(row), "wrong recipient")
        row["changes"]["B"] = {"blur": 1}
        self.assertEqual(evaluate(row), "page focus changed")

    def test_incomplete_input_or_duplicates(self):
        row = trial("external-one")
        for key in row["changes"]["A"]:
            for count in (0, 2):
                row["changes"]["A"][key] = count
                self.assertNotEqual(evaluate(row), "delivered, focus stable", key)
            row["changes"]["A"][key] = 1

    def test_controls_never_substitute_for_native_trials(self):
        with contextlib.redirect_stdout(io.StringIO()):
            data = dict(native=True, finished=True, trials=[trial(s) for s in SCENES])
            self.assertEqual(summarize(data), 0)
            data["trials"][1]["mode"] = "webControl"
            self.assertEqual(summarize(data), 2)
            data["trials"][1]["mode"] = "relative"
            data["trials"][1]["browserFocus"] = "changed"
            self.assertEqual(summarize(data), 1)
            data["finished"] = False
            self.assertEqual(summarize(data), 2)


if __name__ == "__main__":
    unittest.main()
