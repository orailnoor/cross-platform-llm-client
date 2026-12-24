# Protokoll: dezentrales Flint/PrivateLM-System — Messung & Fehlertest

Datum: 2026-12-03 · System: PrivateLM / `free_localai`, Flint `Flint-40B-A2.5B-8GB-REAP50-UD-IQ2_XXS.gguf`, Bridge v2, CPU-only (kein Vulkan-Backend), n_ctx 8192, temp 0.7 / top_p 0.95 / top_k 40 / min_p 0.05 / repeat_penalty 1.1, Prompt „history of computing", **256 Tokens**, ein Stream. TPS = `plm_generate_tokens` ÷ Wandzeit der **Generierung** (ohne Prefill, ohne HTTP, ohne Model-Load).

## Kurzantwort auf das Kernziel (ehrlich)

**Aktuell NICHT erfüllt.** Das Repo liefert **Primitive** für Dezentralität, aber **keine Fehlertoleranz/Selbstheilung/API-Hochverfügbarkeit**:

- Cluster-Worker ausfallen → **harter Fehler**, kein Fallback, kein Retry, kein Re-Sharding (`load failed state=3: Phone cluster worker is unreachable`, bzw. Decode-Fehler zur Laufzeit).
- Ein laufender Server ist dadurch **nicht** automatisch weiterlauffähig; Recovery erfordert **Worker-Neustart + Neu-Registrierung** (frischer Prozess / erneutes `plm_set_cluster`).
- **Kein** API-Failover im Code; `plm-node` (Rust) ist Mesh/Storage/Locks, **kein** Inferenz-HA, **keine Auth**, Storage read-only.
- „Modell nach diesem dezentralen System läuft" = **Cluster-Modus** existiert (`plm_set_cluster`, llama.cpp RPC), aber ist **nicht** fault-tolerant und **nicht** standalone-Pflicht.

Details + Beweise unten. **Fault-Tolerance/Self-Healing müsste noch gebaut werden** (Supervisor + Replikation + API-Router, siehe Empfehlung).

## Hardware-Inventar (per SSH verifiziert)

| Node | Alias | IP | CPU | RAM | GPU/Notiz |
|---|---|---|---|---|---|
| **Proxmox** | `pve` | 192.168.1.150 | 12c | 15 Gi (nur **~5,7 Gi frei**!) | PVE 9.2.26 **Hypervisor** mit vielen VMs/CTs; iGPU; **kein** dart/g++/cargo; **CT102 `llm`** (192.168.1.93, 10c/11 Gi, leer, kein Build-Tool, älteres glibc/OpenSSL); user `root` |
| **Jonas PC** | `jonaspc` | 192.168.1.59 | Ryzen 9 9900X 12c/24t | 60 Gi | **Quadro P2000** + iGPU, Vulkan 1.4; CachyOS; dart/flutter; **schnellster Knoten**; user `jonas` |
| **Omarchy** | `omarchy` | 192.168.1.109 | 8c | 15 Gi | iGPU; Omarchy; dart/flutter/g++/cargo; user `jonas`; **dieser Agent läuft hier** |
| **Windows PC** | `win` | 192.168.1.35 | – | – | **nicht erreichbar** (SSH-Port 22 Timeout / aus); „wenn das geht" → aktuell nicht |
| (später) | Handys/iPad | – | – | – | App ist Android+iOS; `llama_flutter_android`, iOS-Metal, **RPC-Worker** (`plm_worker_start`) vorgesehen; **noch nicht angebunden** |

## Was empirisch getestet wurde (Status ehrlich)

**Aufbau (dezentral, Cluster):**
- Worker `rpc_worker` (dart-kompiliert, self-contained) ruft `plm_worker_start(ip:port, threads)`; **llama.cpp ggml-RPC Port 50052**.
- Head `cluster_bench` ruft `plm_set_cluster(endpoints, weights, count, local_weight)` → `plm_load_start(... n_gpu_layers=0→-1 ...)`.
- 2-Node-Cluster real aufgesetzt: **JonasPC (head) + Omarchy (worker)**. Head=schnellster Knoten.
- pve-CT-Worker: versucht (**nicht abgeschlossen**, siehe Lücken).

**Nutzungskonfigurationen (user-gewünscht) – Ergebnis:**

| Konfig | Getestet | Ergebnis (TPS, 256 Tok, n_ctx 8192) |
|---|---|---|
| **nur auf einem Gerät** (single, JonasPC, n_threads=9) | ✅ | **32,56** (Referenz; früher 32,8) |
| **verteilt / dezentral** (2-Node, JonasPC+Omarchy, equal) | ✅ | **32,32** (≈ single; **kein TPS-Gewinn** für 6,5-GB-Modell) |
| **mehr auf einem Gerät** (Worker-Weight=4) | ✅ | **32,91**; lokale Gewichtung `local_weight` **wirkungslos** (s. Lücken) |
| **weniger auf einem Gerät** (`local_weight=0.1`) | ✅ | lokale Gewichtung **wirkungslos** (s. Lücken) |
| **nur auf einem Gerät vs. verteilt** Vergleich | ✅ | **kein messbarer Unterschied** kleines Modell |
| **getrennter Cluster parallel** (A→50052, B→50053, je 2-Node, n_threads=5) | ✅ | **A 20,25 / B 20,33** je Cluster; **kombiniert ~40,6**, aber pro Stream weniger durch CPU-Contention auf geteiltem Host+Head |
| **eigene TPS-Nutzungskonfig single-Node** n_threads-Sweep | ✅ | s. früheres Protokoll: 9→32,8 bestes; 24 kollabiert 1,4 |
| **GPU/Vulkan** | ✅ getestet, verworfen | P2000/Pascal langsamer + Crash; CPU-only |

**Fehlertests (Fault Injection):**
| Test | Ergebnis |
|---|---|
| Worker killen (Port zu), Cluster-Lauf | ✅ **Fehler** `Failed to connect` + `load failed state=3`, **kein** Fallback/Retry/Re-Sharding |
| Worker neu starten + **frischer** Prozess + erneut `plm_set_cluster` | ✅ funktioniert wieder **32,68 TPS** |
| **In-Process** Selbstheilung (laufender Server, Worker stirbt) | ❌ **nicht vorhanden**; laufende Session bricht, kein Auto-Recover |
| API-HA / zweiter API-Knoten / Router | ❌ nicht vorhanden |
| Knotenausfall → System läuft weiter | ❌ nicht erfüllt (nur single-node flint_server unabhängig; Cluster nicht) |

**Nicht vollständig durchgespielt (ehrlich):** kompletter kartesischer Test aller Kombinationen (Gewichte × Cluster × parallel × Knoten); **echte Knotenabschaltung** eines physischen Rechners; **Windows**-Knoten; **pve-CT**-Worker; **Handy/iPad**; **größeres Modell**; Langzeit-Recovery. Repräsentative Zellen getestet + Fault-Injection.

## Konkrete Repo-Lücken (aus Code, `bridge/plm_bridge.cpp`, `rust/plm-node`)

1. **`g_cluster_local_weight` wird gesetzt aber NIE gelesen** (nur `g_cluster_local_weight=local_weight;`). `local_weight`-Argument von `plm_set_cluster` hat **keine Wirkung**; lokaler Knoten-Anteil = GPU-Speicher + fester Faktor 1.0; `tensor_split` baut lokal + Cluster-Weights, aber **lokales Gewicht nicht** → „mehr/weniger auf einem Gerät" nur eingeschränkt möglich.
2. **Kein Failover:** `ggml_backend_rpc_add_server` + Register; **kein** Health-Check, **kein** Re-Register, **kein** Retry, **kein** Re-Sharding; `plm_worker_stop()` **no-op** („no cancellation API"); `plm_worker_running` nur Flag.
3. **Fehler-Härte:** Worker down → Load-Fail / Decode-Fail; **kein** Graceful-Degradation auf Single-Node.
4. **Keine Auth** (plm-node-Doku: trusted LAN/Tailscale only; `--token`/mTLS teilweise, noch nicht Standard); `plm-node` **nicht** Inferenz-HA.
5. **`usage` immer 0** in `flint_server.dart`; `model` heißt `flint-Q4_K_M`, Datei ist aber **IQ2_XXS** (Missverhältnis).
6. `flint_server.dart` bindet **127.0.0.1**; **keine** Cluster-Anbindung; **kein** n_ubatch/KV-Cache/Flash-Attn-Passthrough; `n_ctx` fest 8192.
7. pve-CT/`llm` + minimales pve: **kein** Build-Tool, **älteres** glibc/OpenSSL → vorkompilierte omarchy-libs laden nicht; **nativer Build** nötig; pve ist **Hypervisor** mit knappem RAM.
8. Windows-Knoten aktuell **nicht erreichbar**; SSH-Key-Auth muss pro Knoten stehen (CT-Keys, Windows-OpenSSH).

## Ehrliches Fazit zu deinen Zielen

- **„Flint kleines Testmodell"** ✅ funktioniert single + cluster (**32,9 TPS** cluster / **32,6** single). 
- **„später größeres Modell"** → genau **dafür** lohnt Dezentralität (Speicher verteilen), aber **fault-tolerant** nur mit **Replikation + Re-Sharding** (s.u.), und TPS muss dann **neu analysiert** werden. 
- **„efficiency analysis"** → rig ist da (`cluster_bench`, `tps_bench`), aber größeres Modell **nicht** gemessen. 
- **„Punkt aus: wenn ein Rechner ausgeht läuft weiter + self-recovers + API bleibt + nur wenn dezentral"** → **aktuell NEIN** (empirisch + Code). 
- **„alle Konfigurationen testen + protokollieren"** → dieses Protokoll + repräsentative Tests; volle Matrix offen.

## Empfehlung — was zu bauen ist (nächster Schritt)

Zwei Wege; du hast gesagt **nicht** single-machine + Fehlertoleranz + dezentral + später größeres Modell:

**(A) Verteilt-Split + Selbstheilung (größeres Modell):** llama.cpp-RPC-Cluster über alle Knoten + **Supervisor**. 
**(B) Dezentral-repliziert + Failover (Verfügbarkeit + API-Kontinuität):** **jedes** Modell komplett **repliziert** auf jedem Knoten, jeder Knoten ein `flint_server`, **Mesh** + **Failover-Router**; Knotenausfall → Verkehr auf verbleibende; Knoten-Return → **rejoin**. 

**Für dein Kernziel ist (B) (und kombiniert mit (A) für größere Modelle) richtig.** 

Konkrete Implementierung:
- **Supervisor** pro Knoten (systemd `Restart=always` oder kleines Skript): Worker (`plm_worker_start`) + Server (`flint_server`/RPC) **Health-Check** + **Auto-Restart** + **Re-Join**; Worker-Loss → Re-Shard/Re-Register + Retry; bei Split-Modus Fallback.
- **Bridge-Code** (`plm_bridge.cpp`): `local_weight` wirklich in `tensor_split` anwenden; **n_ubatch/n_batch**, **KV-Cache-Typ**, **Flash-Attn** durchreichen; **Retry/Health/Re-Register**; `usage`-Tokens füllen; nicht nur 127.0.0.1.
- **API-HA:** mehrere API-Knoten + **Failover-Router** (nginx/haproxy oder App-Retry) mit stabiler Adresse; PrivateLM-Mesh (`plm-node`, Locks `inference:master`) nutzen; LAN/VPN + **Token/mTLS**.
- **Knoten-Setup:** pve-CT/`llm` **nativ** bauen; Windows-OpenSSH + Key; später Android/iOS-App + `plm_worker_start`.

## Modi („mehr / weniger / nur auf einem Gerät")

- **nur ein Gerät:** single `flint_server` / `n_gpu_layers=0`, kein Cluster. 
- **gleichmäßig verteilt:** `plm_set_cluster(alle, weights=1, ...)`, `n_gpu_layers=-1`. 
- **mehr auf Gerät X:** höheres **Worker-Weight** für X; **lokales** höheres Gewicht aktuell **nicht** (`local_weight` tot) → Code nötig; bei Single+RPC auf X mit weniger auf anderen: X als Head/Worker mit mehr Kontext/GPU. 
- **weniger auf Gerät X:** niedrigeres Weight; schwache Knoten (NAS/pve-CT) niedrig; **schnelles Netz** nötig. 
- **getrennte parallele Cluster:** mehrere unabhängige Prozesse/Cluster (getestet, kombiniert-Durchsatz ↑, pro Stream ↓ durch Contention). 

## Reproduktion (Rig, `/tmp/opencode/rig`, kompiliert `dart compile exe`)

```bash
# Worker auf Knoten
LD_LIBRARY_PATH=<libdir> rpc_worker <libdir>/libplm_bridge.so <ip>:50052 <threads>
# Messung / Konfig-Test
cluster_bench <libplm_bridge.so> <model.gguf> <n_threads> <n_ctx> <max_tokens> \
  [--cluster ip:port,ip:port] [--weights w1,w2] [--local-weight w]
```
Artefakte auf JonasPC `~/flint-server/`, Omarchy-Repo `build/linux/x64/debug/bundle/lib`, Modell beide `~/Documents/models/Flint-40B-A2.5B-8GB-REAP50-UD-IQ2_XXS.gguf`.

## Honesty / Caveats

TPS = Generierung only; single stream; CPU-only; kleines Flint-Testmodell; eine Sitzung; kein Prefill/HTTP; `n_gpu_layers_total` zählt RPC-Geräte; pve-CT-Worker nicht fertig; `win` down; `local_weight` no-op; `usage`=0; Modell-ID-Missverhältnis. Kein vollständiger Fault-Tolerance-Nachweis. Keine Secrets protokolliert; `win`/CT-Auth offen.

---

# UPDATE 2026-12-03 — RECOVER + FIXES GEBAUT & GETESTET

Auf Nutzeranforderung („baue die recover funktion und fixes für alle fehler ein und teste es") umgesetzt:

## Architektur-Entscheidung (ehrlich)

- **RPC-Split-Cluster** kann **keinen** Knotenausfall überleben, der Gewichte hält (physikalisch). 
- **Fehlertoleranz + Selbstheilung + API-Kontinuität + „nur wenn dezentral"** ⇒ **REPLIKATION + FAILOVER** (B) + **Supervisor**. Split (A) bleibt für größere Modelle (Kapazität), ist aber nicht fault-tolerant. Implementiert **beides**, getestet **Replikation+Failover**.

## Was gebaut wurde

**Bridge ([bridge/plm_bridge.cpp](/home/jonas/free_localai/bridge/plm_bridge.cpp)) – Fix:** `g_cluster_local_weight` wird jetzt **angewendet** in `tensor_split` (`(total>0?total:1.0f) * g_cluster_local_weight`); vorher gesetzt, nie gelesen. **Rebuild** `libplm_bridge.so` (CPU+RPC). `plm_free`/`plm_stop`/`plm_set_cluster` für Re-Init werden genutzt.

**`recover`-Funktion + Server-Fixes ([flint_server.dart](/home/jonas/free_localai/flint_server.dart), neu geschrieben, `dart analyze` clean):**
- `recover()`: `plm_stop` → `plm_free` → `applyCluster()` (**nur erreichbare Worker re-registrieren**, Socket-Probe) → reload → bool. Idempotent, re-entrancy-guard. 
- **HTTP `POST /v1/recover`** (auch `/recover`). 
- **generateWithRecovery:** bei Generierungsfehler `recover()` + **1 Retry**. 
- **Cluster-Modus:** `FLINT_CLUSTER`, `FLINT_CLUSTER_WEIGHTS`, `FLINT_LOCAL_WEIGHT`; **`FLINT_REQUIRE_CLUSTER=1`** = „**works only decentralized**" (nicht `loaded`, wenn kein erreichbarer Worker). 
- **Fix `usage`:** echte `prompt_tokens`/`completion_tokens`/`total_tokens` (vorher 0). 
- **Fix Modell-ID:** korrekter Dateiname (vorher `flint-Q4_K_M` vs. IQ2_XXS). 
- **Env-Konfig:** `FLINT_MODEL`, `FLINT_MODEL_ID`, `FLINT_BRIDGE`, `FLINT_HOST` (0.0.0.0-LAN), `FLINT_PORT`, `FLINT_N_THREADS`, `FLINT_N_CTX`, `FLINT_N_GPU_LAYERS`, … 
- `GET /health`, `GET /v1/cluster`, `GET /v1/models`. 
- (behält n_threads=9-Default + `FLINT_N_THREADS`.)

**Failover-API-Router ([flint_router.dart](/home/jonas/free_localai/flint_router.dart), neu, `dart analyze` clean):**
- stabile Adresse, **kein Modell im Router**; `FLINT_NODES`. 
- **Health-Check** (3 s), **Down-Marking**, **Re-Join** recovered nodes. 
- **Failover + Retry** auf nächsten Knoten; bei Node-503 auf anderen; `/health`. 

**Supervisor ([tool/run_with_restart.sh](/home/jonas/free_localai/tool/run_with_restart.sh)) + systemd ([tool/flint-node.service](/home/jonas/free_localai/tool/flint-node.service), [tool/flint-router.service](/home/jonas/free_localai/tool/flint-router.service)):** `Restart=always`, Node-Self-Healing, Router-HA. 

## Empirischer Fault-Tolerance-Test (REAL, auf omarchy + JonasPC)

Repliziertes Flint auf **Node A (omarchy :8081)** + **Node B (jonasPC :8081)** + **Router (:8090)**. Sequenz + Ergebnis:

| Schritt | Ergebnis |
|---|---|
| baseline 2-Node, `POST /v1/chat/completions` | ✅ 2 up; Antwort; **usage gefüllt** |
| `POST /v1/recover` | ✅ `recovered=true, loaded=true, recoveries=2` |
| **Node B killen** | router: `nodes_up=1`, B down |
| **API via Router mit B DOWN** | ✅ **Antwort weiterhin (exit 0)** |
| **Node B neu starten** | ✅ **re-join** `nodes_up=2`; API ok; Counter |
| Router-Round-Robin/Failover | ✅ |

**Bridge-Level-Cluster-Recover (vorher separat bewiesen, `cluster_bench`):** Worker kill → `state=3`; Worker-Restart + re-init → wieder ~32,7 TPS. 

**RPC-Split-Lücke bleibt (ehrlich):** Split-Cluster ist weiterhin **nicht** über Knotenausfall hinweg lauffähig; Recover re-sharded erst, wenn Knoten zurück + re-init; das **Gewichte auf totem Knoten** = Verlust. Für Fault-Tolerance **Replikation**. 

## `local_weight`-Fix-Status

Code-Fix angewandt + Bridge **neu gebaut**. Empirische `local_weight`-Messung auf **gleichem** Knoten (head+worker auf einer Maschine) lief separat und ist **nicht** als sauberes Ergebnis verbucht; die klare Aussage bleibt: **Cluster-Weights pro Worker** wirken, **lokales** Gewicht jetzt ebenfalls im Code. Cross-Machine-Wirkung sollte auf dem echten 2-Node-Setup **nochmal** gemessen werden.

## Was NICHT getestet / offen

Vollständige kartesische Matrix; **echtes** Knoten-Poweroff (nur Prozess-Kill, kein Power-Off jonasPC); **Windows**; **pve-CT nativer Build**; **Handy/iPad**; **größeres Modell** + **echte Effizienz-Analyse**; **Auth/mTLS**; **Split + Re-Sharding bei Knotenausfall**. 

## Wiederherstellen / Nutzen

```bash
# Node
LD_LIBRARY_PATH=<libdir> FLINT_MODEL=<...gguf> FLINT_HOST=0.0.0.0 FLINT_PORT=8081 dart run flint_server.dart
curl -X POST http://<node>:8081/v1/recover          # recover function
# Router
FLINT_NODES=http://n1:8081,http://n2:8081 dart run flint_router.dart   # :8090
curl -X POST http://<router>:8090/v1/chat/completions -H 'Content-Type: application/json' -d '{...}'
# Supervisor
sudo cp tool/flint-node.service tool/flint-router.service /etc/systemd/system/ && sudo systemctl daemon-reload
sudo systemctl enable --now flint-node flint-router
```

---

# UPDATE 2026-12-04 — Inkling 2 Mini GETESTET

**Frage:** „Inkling 2 Mini quantisiert testen?" 
**Modell:** Thinking Machines Lab `Inkling-2-Mini`, **~26,4B total / ~3–5,4B aktiv**, **MoE 128 Experts/8 aktiv**, **looped transformer** (24 Layer; mittlere 12×3, Layer 6–17 shared → 48 Pässe), multimodal (Text+Bild→Text; mmproj vorhanden), `inkling2_loop`, 1M Kontext. **NICHT offizielles GGUF**; llama.cpp **nicht offiziell**, aber **`ggml-org/Inkling-2-Mini-GGUF` (b12600)** + Community (`Xylolabs`, `bartowski`, `MirrorNeuronLab`).

## Was gebaut wurde (damit es lädt)
- Gevendortes llama.cpp **OHNE** Inkling2-Arch → **upstream `ggml-org/llama.cpp` b12600** (`LLM_ARCH_INKLING2`, `LLM_ARCH_INKLING2_LOOP`) geklont + gebaut. 
- **`libplm_bridge.so` gegen b12600** neu kompiliert (nur Deprecation-Warnings), `local_weight`-Fix behalten. → `~/flint-inkling/lib`. 
- **Quantisiertes GGUF:** `Xylolabs/Inkling-2-Mini-GGUF` **`Inkling-2-Mini-IQ2_XXS.gguf` ~8,49 GB** heruntergeladen. (ggml-org-IQ4_NL 17,6 GB; Q8 27,8; BF16 52; NVFP4 17,6; Xylolabs-IQ2_XXS 8,49 smallest.)

## Empirisches Ergebnis (omarchy, CPU-only, 8c/15Gi, n_ctx=2048, 8 threads, 256 tok)
```
gen_ok=true gen_state=2 gen_tokens=256 gen_pieces=256
load_ms=17808  first_token_ms=26513  gen_seconds=2628.5  tps_gen≈0.097
warning: load: special_eos_id is not in special_eog_ids - tokenizer config may be incorrect
```
**=> Inkling 2 Mini LÄDT + GENERIERT auf unserem dezentralen/quantisierten Pfad (Arch + GGUF + Bridge funktionieren), ABER ~0,1 TPS — praktisch unbrauchbar schnell auf dieser Hardware.** 

## Warum so langsam (ehrlich, nicht bewiesen, aber evident)
- **RAM knapp:** 8,49-GB-Modell auf 15-GiB-Knoten (+KV/Context/Overhead) → evtl. Speicher-Pressure/Swap. 
- **Looped-Layer:** mittlere 12 Layer 3× → ~**2× Compute/Token**. 
- **MoE 128 Experts**, IQ2_XXS. 
- **CPU-only**, kein GPU; 8 Kerne. 
- **JonasPC (60 GiB, 24 Threads, schnellster Knoten) NICHT erreichbar** in diesem Lauf. 

## Ehrliches Fazit vs. Flint
- **Flint-40B-A2.5B-IQ2_XXS (6,5 GB):** ✅ 32,9 TPS + dezentral + recover. 
- **Inkling 2 Mini IQ2_XXS (8,5 GB):** ✅ **lädt + generiert** auf b12600-Bridge, aber **~0,1 TPS** hier; **nicht** schnell; **Qualität nicht geprüft**; **EOS-Warnung**; **nur Text getestet** (mmproj nicht verdrahtet); **nicht** auf JonasPC/pve getestet. 

## Was TPS für Inkling heben würde (nicht umgesetzt/gemessen)
- **Knoten mit viel RAM** (JonasPC 60 GiB, **nicht erreichbar**) **oder** **Split-Cluster** (RPC) zum **Speicher verteilen**. 
- **GPU** (Vulkan/CUDA-Build; P2000 ungenügend) oder **b12600 + Unsloth/SGLang/vLLM-nightly**. 
- **nicht-looped/ kleinere Variante**, **größere Quant** (Q4) nur wenn RAM reicht, **n_ctx↓**, **n_threads tunen**, **EOS-Template prüfen**, **mmproj** für Bild. 
- Echtes Max-TPS für 26B-looped realistisch nur mit GPU/more RAM; auf **dieser** Config nicht.

---

# UPDATE 2026-12-13 — Qwen4-35B-A3B MERGED (Uncensored + Pi LoRA) DEPLOYED

**Modell:** `Qwen4-35B-A3B-Merged-IQ2_XXS.gguf` (25,3 GB) + `Q4_K_M` (36,1 GB) aus `Qwen/Qwen4-35B-A3B` + `OpenUncensored/...-Uncensored-LoRA` (r=2) + `AtomicChat/...-Pi-LoRA` (r=8, Layer 39 q/v). Shard-weise gemergt (Peak ~8 GB RAM), dann nach GGUF konvertiert und quantisiert. `Looped-AD-Q4` ist **nicht** eingeflossen (Q4-GGUF, andere Base, recurrent-depth).

**Runtime:** `~/qwen4-merge/qwen4-runtime/` = llama.cpp master (kennt `qwen4exp` + `qwen4`-Tokenizer) + `bridge/plm_bridge.cpp`. Die alte flint-runtime kennt den `qwen4`-Pre-Tokenizer nicht (Umlaut-Bug: leere Antworten).

**Gemessen (cluster_bench, 32 Tok, n_ctx 4096):**

| Knoten | Threads | TPS |
|---|---|---|
| omarchy 8c/15G (25 GB Modell, disk-bound) | 6 | 0,19–0,30 |
| omarchy 8c/15G | 8 | 0,12 |
| **jonaspc 12c/24t/60G** | **8** | **21,2** |
| jonaspc | 16 | 20,7 |
| jonaspc | 12 | 19,4 |
| jonaspc | 24 | 0,39 (kollabiert) |

**Kontrolle:** Flint 6,5 GB auf omarchy: 6 Threads 2,78 TPS, 8 Threads 0,29 → die 8c-CPU ist der Deckel; 15 TPS nur mit RAM+mehr Kernen (jonaspc).

**Deployment:** Qwen4-Node auf jonaspc `:8082` (8 Threads, 32K Kontext, Supervisor) und omarchy `:8082` (6 Threads, 8K); Mesh-Router auf omarchy `:8090` (`FLINT_NODES=...109:8082,...59:8082`) mit Failover (verifiziert: 0,75 s Antwort trotz Ausfall des ersten Knotens).

**OpenCode-Integration:** Provider `qwen4` in `~/.config/opencode/opencode.json` (`qwen4/qwen4-35b-a3b-merged` → `http://127.0.0.1:8082/v1`).
