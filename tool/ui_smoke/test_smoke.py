"""Standard-library tests: run from repo root with unittest discovery."""
import io
import time
import unittest
from xml.sax.saxutils import quoteattr

import android_smoke as android
import local_api_smoke as api


def node(label, box, package=android.PACKAGE):
    return f'<node package={quoteattr(package)} text="" content-desc={quoteattr(label)} bounds={quoteattr(box)} enabled="true"/>'


def surface(*entries):
    return android.Surface("<hierarchy>" + "".join(node(*entry) for entry in entries) + "</hierarchy>")


class SurfaceTests(unittest.TestCase):
    def test_nav_row_disambiguates_heading_and_semantic_label(self):
        entries = [
            ("Models", "[0,20][80,50]"),
            ("Chat", "[10,80][150,100]"),
            ("Chat\nChat", "[0,900][100,960]"),
            ("Models", "[100,900][200,960]"),
            ("Server", "[200,900][300,960]"),
            ("Settings", "[300,900][400,960]"),
            ("Apps", "[400,900][500,960]"),
        ]
        ui = surface(*entries)
        self.assertEqual(android.center(ui.tabs()["Models"]), (150, 930))
        self.assertEqual(android.center(ui.tabs()["Chat"]), (50, 930))

    def test_never_selects_matching_foreign_dialog(self):
        ui = surface(("Cloud", "[10,10][50,50]", "android"))
        self.assertFalse(ui.has("Cloud"))

    def test_rejects_ambiguous_setting(self):
        ui = surface(("Inference mode\nLocal", "[10,10][50,50]"),
                     ("Inference mode", "[10,60][50,100]"))
        self.assertIsNone(ui.unique("Inference mode"))

    def test_matches_complete_label_not_substring(self):
        ui = surface(("My models", "[10,10][50,50]"))
        self.assertTrue(ui.has("My models"))
        self.assertFalse(ui.has("models"))

    def test_no_navigation_with_missing_tab(self):
        self.assertIsNone(surface(("Chat", "[0,900][100,960]")).tabs())


class NavigationTests(unittest.TestCase):
    class Fake:
        def __init__(self):
            self.state = "Chat"
            self.taps = []
        def ready(self):
            pass
        def launch(self, timeout):
            pass
        def surface(self):
            tabs = [(label, f"[{i*100},900][{i*100+100},960]") for i, label in enumerate(android.TABS)]
            labels = {
                "Chat": ["Chats"], "Models": ["My models", "Browse", "Cloud"],
                "Server": ["Local API server"], "Settings": ["Appearance", "Haptic feedback", "Inference mode"],
                "Apps": ["New app"], "runtime": ["Local (on-device)", "Tarkh", "Cloud API"],
            }
            if self.state == "runtime":
                tabs = []
            extras = [(label, f"[0,{i*80}][100,{i*80+50}]") for i, label in enumerate(labels[self.state])]
            return surface(*tabs, *extras)
        def tap(self, box):
            self.taps.append(box)
            x, y = android.center(box)
            self.state = android.TABS[x // 100] if y == 930 else "runtime"
        def back(self):
            self.state = "Settings"

    def test_successful_flow_uses_real_labels(self):
        fake = self.Fake()
        nav = android.Navigator(fake, timeout=0.1)
        results = nav.run(0.1)
        self.assertTrue(all(case["status"] == "pass" for case in results))
        self.assertEqual(fake.state, "Chat")

    def test_stops_after_failure(self):
        fake = self.Fake()
        fake.ready = lambda: (_ for _ in ()).throw(android.SmokeError("setup failure"))
        nav = android.Navigator(fake, timeout=0.1)
        results = nav.run(0.1)
        self.assertEqual(results[0]["status"], "fail")
        self.assertTrue(all(case["status"] == "skipped" for case in results[1:]))
        self.assertEqual(fake.taps, [])


class ApiTests(unittest.TestCase):
    def test_exact_model_is_required_and_only_local_allowed(self):
        caps = {"model": "m", "capabilities": {"streaming": True}}
        api.require_model({"data": [{"id": "m", "owned_by": "local"}]}, caps, "m")
        for owned_by in ("system", "mesh:node", "provider"):
            with self.assertRaises(api.SmokeError):
                api.require_model({"data": [{"id": "m", "owned_by": owned_by}]}, caps, "m")

    def test_successful_sse_stream_metrics(self):
        response = io.BytesIO(b'data: {"model":"m","choices":[{"delta":{"content":"FL"}}]}\n\n'
                              b'data: {"model":"m","choices":[{"delta":{"content":"INT"}}]}\n\n'
                              b'data: [DONE]\n\n')
        metrics = api.parse_stream(response, "m", time.monotonic(), 1)
        self.assertTrue(metrics["exact_match"])
        self.assertEqual(metrics["output_chars"], 5)

    def test_missing_done_does_not_pass(self):
        response = io.BytesIO(b'data: {"model":"m","choices":[{"delta":{"content":"FLINT"}}]}\n\n')
        with self.assertRaises(api.SmokeError):
            api.parse_stream(response, "m", time.monotonic(), 1)

    def test_model_drift_rejected(self):
        response = io.BytesIO(b'data: {"model":"other","choices":[{"delta":{"content":"FLINT"}}]}\n\n'
                              b'data: [DONE]\n\n')
        with self.assertRaises(api.SmokeError):
            api.parse_stream(response, "m", time.monotonic(), 1)


if __name__ == "__main__":
    unittest.main()
