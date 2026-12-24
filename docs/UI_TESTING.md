# Free Local AI: inexpensive phone, desktop and local API smoke tests

This is a first executable test layer for the device-spanning interface
(roadmap #16) and repeatable tests, benchmarks and model comparison (#31).
No paid API, device farm, Maestro subscription, root, Shizuku permission or
model download is necessary for the Android navigation suite.

**Do not confuse a passed smoke test with complete Skydive-style device
control or cross-device synchronization.** The current harness validates the
real app's launch and core UI navigation on a selected phone. Actual
synchronization, external agent tool use, performance under load and visual
layout correctness need additional scenarios.

## 1. Android: real device, no emulator required

You need Python 3.9+ and [Android SDK Platform-Tools](https://developer.android.com/tools/releases/platform-tools),
with `adb` on your PATH. Use a spare/test phone or a local emulator, unlock it,
enable USB debugging and accept that computer's ADB fingerprint **on your
device**. The test only targets an explicit serial and the application's
package `com.orailnoor.privatelm`.

From the repository root, build or obtain the debug APK matching the commit
under test. With the project's Flutter/Android toolchain already configured:

```bash
flutter pub get
flutter build apk --debug

adb devices -l
# Choose the serial shown for your dedicated/reviewed test device.
SERIAL=YOUR_TEST_DEVICE_SERIAL
adb -s "$SERIAL" install -r build/app/outputs/flutter-apk/app-debug.apk
```

Installation above is a deliberate manual choice. The test runner never
installs/uninstalls apps, clears application data, changes permissions, starts
a network service, selects providers or downloads a model. Use a disposable
test profile; if an older APK has a different signature, stop rather than
uninstalling your normal installation. Resolve startup dialogs manually and
keep the app visible, the screen unlocked and the phone in portrait mode.

```bash
mkdir -p test-results
python3 tool/ui_smoke/android_smoke.py \
  --serial "$SERIAL" \
  --build-id "$(git rev-parse --short HEAD)" \
  --output test-results/android-baseline.json
```

The `--build-id` must identify the APK actually installed, not merely a checkout
when the APK came from elsewhere. Use a different filename for each run.

The navigation selectors are the app's current English semantics/text:
`Chat`, `Models`, `Server`, `Settings`, `Apps` in
`lib/views/home_view.dart`; `My models`, `Browse`, `Cloud` in
`lib/views/model_view.dart`; `Local API server` in `lib/views/server_view.dart`;
`Inference mode` and its runtime options in `lib/views/settings_view.dart`;
and the `Chats` and `New app` app-bar tooltips. If those labels change, update
the corresponding tests; do not silently make them optional.

| Test case | Required result |
|---|---|
| launch-v1 | App launches and five navigation destinations form one bottom row |
| chat-v1 | Chat view exposes its Chats drawer control |
| models-v1 | My models, Browse, Cloud selector is visible |
| server-v1 | Local API server card opens; nothing is started/toggled |
| settings-v1 | Appearance, Haptic feedback, Inference mode are visible |
| runtime-options-v1 | Local (on-device), Tarkh and Cloud API display without selecting any; Back returns to navigation |
| apps-v1 | New app action is exposed, without creating an app |
| return-chat-v1 | Chat view can be revisited |

UI hierarchy data is read through ADB's UIAutomator and the runner removes its
own temporary device-side XML. Raw UI dumps, screenshots, chat contents,
API keys and serial numbers are not included in the report. The output contains
pass/fail/skipped steps, duration, supplied build ID, Android API level, app
version, hardware model and (when available) post-navigation process PSS in
KiB. These are navigation and approximate process-memory metrics, not model
inference performance. A missing semantic label is a real test failure (or
accessibility problem), not a reason to hard-code coordinates. The runner
stops on the first failure to avoid unexpected taps. Increase
`--launch-timeout` (default 90 s) or `--timeout` on slow test hardware.

For interactive observation/control on your own Android test phone, free
[scrcpy](https://github.com/Genymobile/scrcpy) works with the same selected ADB
connection. It is not required by the automated runner. An Android emulator is
optional; check space, RAM and hardware acceleration first (`df -h`,
`free -h`, `test -r /dev/kvm` on Linux). If KVM is unavailable or the
Proxmox host has very little free RAM, prefer a physical phone; merely installing
a system image does not establish that GPU inference is supported. Do not
install a large emulator/SDK just to get a simulated green test.

## 2. Repeatable local model/API measurements

The same test can exercise a desktop instance or Android's **own local
OpenAI server**. In the app, import a test GGUF or LiteRT model, load it,
open **Server**, leave network access off, and start the server. The app
uses port 8080 (`lib/controllers/server_controller.dart`).

On an Android device, use an explicit ADB forward so no LAN-exposed service
is needed. Choose a free host port and remove the forward when finished:

```bash
adb -s "$SERIAL" forward --no-rebind tcp:18080 tcp:8080
python3 tool/ui_smoke/local_api_smoke.py \
  --port 18080 --build-id "$(git rev-parse --short HEAD)" \
  --output test-results/android-api-health.json
# After completing the checks:
adb -s "$SERIAL" forward --remove tcp:18080
```

For desktop, use `--port 8080` instead. If the test server requires a key, set
it in the command environment as `PRIVATELM_TEST_API_KEY` (e.g. read it into
the shell without echo). Do not put keys in command arguments or version
control. The runner uses a direct IPv4 loopback connection without an HTTP
proxy or redirect support, and makes no cloud/provider calls.

The basic check hits `/health`, `/v1/models` and
`/v1/server/capabilities`. To add the versioned generation case, provide the
exact model ID listed by the server plus its revision/quantization identifier
(prefer the SHA-256 of your authorized local model file). For example:

```bash
python3 tool/ui_smoke/local_api_smoke.py \
  --port 8080 --build-id "$(git rev-parse --short HEAD)" \
  --model-id "EXACT_LOCAL_MODEL_ID" --model-revision "MODEL_FILE_SHA256" \
  --output test-results/desktop-model-case.json
```

The runner refuses models that the app does not list as `owned_by: local`,
checks the selected model against capabilities, and rejects stream chunks
that identify a different model. This matters because the current server can
otherwise serve the currently loaded model for a mismatching requested ID.
It uses a fixed instruction/prompt, 16-token limit, SSE stream, and an exact
`FLINT` success condition. The report stores first-text latency, end-to-end
duration, output characters, character throughput and exact-match quality;
it does not report fabricated tokens/s (the endpoint currently omits token
usage). An API health-only run explicitly marks generation as skipped.

For model/version comparison, retain reports under distinct build/model
revision names. Set the same app-level sampling temperature, context length,
backend, GPU offload and hardware/power mode; record those settings
alongside the report. The server does not currently honor a per-request
temperature override, so the script does not claim to control it. Run the
generation case repeatedly with the same model already loaded; distinguish
cold and warm cases. Latency and PSS do **not** make a quality benchmark by
themselves. Record output score, runtime and configuration, and compare
multiple runs rather than a single number.

## 3. Desktop/headless path (no phone)

The existing Flutter unit/widget tests are the cheapest regression layer:

```bash
flutter pub get
flutter analyze
flutter test test/runtime_manager_test.dart test/tarkh_engine_test.dart \
  test/openai_server_service_test.dart test/t3_agent_service_test.dart \
  test/agent_mesh_service_test.dart test/mesh_security_test.dart \
  test/agent_webview_host_test.dart
python3 -B -m unittest discover -s tool/ui_smoke -v
```

With a compatible Linux desktop Flutter toolchain, build the debug bundle:

```bash
flutter build linux --debug
```

The application has an existing debug-only screenshot hook,
`PRIVATELM_AUTO_SHOT` (see `lib/main.dart`). Create an isolated data directory,
instead of using your normal chats and settings. If on a headless Linux machine
with Xvfb already installed, use a temporary virtual display (the application
still needs GTK, a working renderer and its native dependencies):

```bash
t="$(mktemp -d)"
mkdir -p "$t/data"
PRIVATELM_DATA_DIR="$t/data" PRIVATELM_AUTO_SHOT="$t/startup.png" \
  xvfb-run -a ./build/linux/x64/debug/bundle/privatelm
# Check the screenshot exists and inspect it. Stop this test instance with Ctrl-C.
```

On a regular desktop omit `xvfb-run -a`. A screenshot is evidence of rendering,
not proof that taps, model loading or sync work; run the UI and API scenarios
above. Keep the test data private. For headless mesh tests the app also supports
`PRIVATELM_CLUSTER=1`, `PRIVATELM_DATA_DIR`, and `PRIVATELM_AUTOLOAD` with a
valid authorized model path. The current `tool/mesh_e2e.sh` includes
machine-specific paths and destructive temporary-directory cleanup, and
`test/webclient_e2e_test.dart` is presently skipped / uses a machine-local
model path. Do not count those as passing CI or run them against normal data.
Review/adapt their paths first and use disposable node directories.

### 4. Next versioned acceptance cases

| Case | Prerequisite | Acceptance evidence |
|---|---|---|
| responsive-navigation-v2 | Test phone in portrait/landscape, desktop at narrow/wide window sizes | Same core destinations usable with touch/keyboard and no clipping; screenshot or explicit failure per size |
| local-chat-v2 | Small authorized GGUF/LiteRT and explicit model revision | Prompt returns an answer on device; stop/cancel and reload work; latency/resource metrics retained |
| device-session-sync-v1 | Two isolated test devices, pairing/sync feature configured | Synthetic chat/session created on A appears accurately on B; edits/reconnect are verified; no real user conversations |
| device-agent-tool-v1 | Test host and phone, safe read-only sandbox target, authorized access | Agent can observe UI, navigate a harmless app screen and verify expected state; no action outside test target |
| provider-tool-contract-v1 | Local mock OpenAI/T3 endpoint, no real API keys | Versioned fixture validates model selection, streaming and tool result/error recovery |
| model-regression-v2 | Known model files and identical runtime conditions | Several fixed prompts with predefined scoring rules, repeated warm/cold timing, memory and actual token usage when available |

The module boundaries are deliberately small (#43): Android navigation receives
only the device interface (`ready`, `launch`, `surface`, `tap`, `back`), so fake
surfaces can test selectors without a device; local API scenarios operate over
loopback HTTP and emit a versioned JSON result. Tests can later move into CI
as a hardware-opt-in job, or be driven by a device lab, without changing the app.
