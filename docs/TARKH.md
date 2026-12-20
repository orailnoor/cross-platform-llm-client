# Tarkh-Engine in PrivateLM

[Tarkh](https://github.com/RubenTorney/tarkh) (`quanta_core`) ist eine lokale
Inferenz-Engine für `.tarkh`- und GGUF-Modelle mit einer
OpenAI-kompatiblen HTTP-API. PrivateLM bindet sie auf zwei Wegen ein:

| Weg | Wo | Was |
| --- | --- | --- |
| **Netzwerk** | Android, iPad, iPhone, Linux, macOS, Windows | Die App verbindet sich mit einem Tarkh-Server. Das Modell liegt nur auf dem Host-Gerät. |
| **Lokal** | Android | `quanta_core` wird mit der App ausgeliefert und als lokaler Server gestartet (Foreground-Service). |

Damit gilt: Ein Modell wird **einmal** heruntergeladen. iPad und Android
greifen über dieselbe Server-Adresse darauf zu, statt es auf jedem Gerät
erneut zu laden. Paralleles Laden auf mehreren Geräten ist nicht nötig.

## 1. Server starten (Host-Gerät)

Auf einem Linux-Rechner / Raspberry Pi / Server:

```bash
tool/tarkh_server.sh /pfad/zum/modell.gguf
# oder mit .tarkh:
tool/tarkh_server.sh /pfad/zum/modell.tarkh
```

Das Skript startet `quanta_core --server` auf `0.0.0.0:8080`. Alternativ als
systemd-Dienst: `tool/tarkh-server.service` anpassen und installieren.

Auf Android kann der Server direkt in der App gestartet werden
(Einstellungen → Tarkh server → „Lokal auf diesem Gerät“).

## 2. PrivateLM verbinden (Client-Geräte)

1. Einstellungen → **Tarkh server**. Die App sucht beim Öffnen automatisch
   im lokalen Netz nach Tarkh-Servern (Port `8080`).
2. Gefundene Server erscheinen mit Adresse und Modellname; **Übernehmen**
   trägt die Adresse ein. Bei genau einem Fund passiert das automatisch.
3. Nur noch den **API-Key** eingeben, falls der Server mit
   `LLAMA_API_KEY` gestartet wurde.
4. **Test** drückt: Die App liest `/health` und `/v1/models`.
5. Bei einem Modell auf **Im Chat nutzen** drücken: Der Chat-Modus
   wechselt auf **Tarkh**.

Die Modellliste kommt vom Server. Auf iPad oder Android muss die
Modelldatei dafür nicht vorhanden sein. Alternativ lässt sich Tarkh in
Einstellungen → **Inference mode** direkt auswählen.

## 3. Modelle laden (normale Modell-UI)

`.tarkh`-Modelle erscheinen wie jedes andere Modell in der Model-Ansicht
(Modelle, die auf dem Gerät liegen) und werden über denselben Load-Button
geladen. Beim Laden fragt die App, welche Engine laufen soll:

- **llama.cpp** – GGUF on-device
- **Tarkh (dieses Gerät)** – quanta_core lokal (Android/iPad)
- **Tarkh (Server)** – quanta_core auf einem anderen Gerät im LAN

Nach der Wahl schaltet der Chat automatisch auf Tarkh um; das aktive
Tarkh-Modell erscheint oben in der Modell-Ansicht.

Zugehörige Dateien werden automatisch neben dem Modell gesucht:

| Datei | Zweck |
| --- | --- |
| `*.tarkh` | Hauptmodell |
| `*ple*.tarkh` | PLE-Tabelle (Qwen4) |
| `*dflash2*.pack` | DFLASH-2-Drafter (Speed) |
| `*eagle3*.pack/.bin` | EAGLE-3-Drafter (Speed) |

Für die beste Geschwindigkeit die **für quanta_core angepassten
`.tarkh`-Modelle** verwenden (z. B. aus der Tarkh-App unter
`Android/media/dev.quanta.quanta_app/models`), nicht beliebige GGUF-Dateien:
quanta_core liest GGUF nur für unterstützte Architekturen.

## 4. Native Builds

### Android

```bash
tool/build_tarkh_android.sh   # baut quanta_core und legt es in jniLibs ab
flutter build apk --release --split-per-abi
```

Die Engine wird als `libquanta_core.so` / `libquanta_core_i8mm.so` in
`android/app/src/main/jniLibs/arm64-v8a/` installiert und von
`TarkhEngineProcess.kt` als Kindprozess gestartet. Voraussetzungen: Tarkh
Checkout (`TARKH_REPO`, Standard `/home/jonas/tarkh`) und Android NDK
28.2.13676358.

### iPad / iPhone

Die Apple-Engine wird auf dem **macOS-GitHub-Runner** gebaut und in den
Runner gelinkt – auf Linux ist das nicht möglich:

```bash
# auf macOS mit Xcode (CI macht das automatisch):
TARKH_REPO=/pfad/zu/tarkh tool/build_tarkh_apple.sh
flutter build ios --release --no-codesign
```

`tool/build_tarkh_apple.sh` erzeugt `QuantaCore.xcframework`
(iphoneos + iphonesimulator, arm64) und legt es in
`local_plugins/tarkh_flutter_apple/ios/Frameworks/`. Das Pod
`tarkh_flutter_apple` linkt die Engine force-geladen in den Runner, damit
Dart FFI über `DynamicLibrary.process()` die `quanta_*`-Symbole findet.
`TarkhAppleEngineService` startet den eingebetteten Server auf einem
Loopback-Port; der Rest läuft über denselben HTTP-Weg wie bei einem
entfernten Tarkh-Host.

Beide iOS-Jobs ([flint-app-all-platforms.yml](../.github/workflows/flint-app-all-platforms.yml)
und [release.yml](../.github/workflows/release.yml)) bauen die Engine auf
`macos-latest` automatisch mit. Ohne die Engine funktioniert die App auf dem
iPad weiterhin als Netzwerk-Client eines anderen Tarkh-Hosts.

## Lizenz

`quanta_core` steht unter AGPL-3.0, PrivateLM unter MIT. Das reine
Ansprechen über HTTP trennt beide Werke. Wird `quanta_core` nativ in die App
eingebettet (Android-Weg oben), entsteht ein kombiniertes Werk – dann greift
die AGPL für die Kombination. Das ist bei einer Weitergabe zu beachten.
