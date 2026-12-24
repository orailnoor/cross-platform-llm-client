# agent.md — PrivateLM / Free-LocalAI: dezentrales Flint-System + Proxmox-LXC

Datum: 2026-12-05 · App: **PrivateLM** (`/home/jonas/free_localai`) · Server: **[flint_server.dart](/home/jonas/free_localai/flint_server.dart)** · Router: **[flint_router.dart](/home/jonas/free_localai/flint_router.dart)** · Bridge: **`libplm_bridge.so`** (vendored llama.cpp; Flint; **recover**-Version). 
Ausführliches Protokoll: [PROTOKOLL_DEZENTRAL.md](/home/jonas/free_localai/PROTOKOLL_DEZENTRAL.md).

---

## 1) Leistungsüberblick (ehrlich, gemessen)

**Messmethode:** TPS = `plm_generate_tokens` ÷ Wandzeit der **Generierung**; 256 Tok; ein Stream; **ohne** Prefill/HTTP; CPU-only; n_ctx 8192 (Inkling 2048); temp 0.7/top_p 0.95/top_k 40/min_p 0.05/rep 1.1. Nichts ist geschätzt.

### Hardware-Inventar (SSH-verifiziert)

| Knoten | Was | CPU | RAM | GPU |
|---|---|---|---|---|
| **Proxmox** `pve` 192.168.1.150 root | PVE **9.2.26 Hypervisor** | 12c | **16 Gi (nur ~5,7 Gi frei!)** | iGPU | viele VMs/CTs; knappe RAM |
| **Neuer LXC** `flint-node` CT120 192.168.1.167 | Debian 13, 4c/3Gi/8G | – | 3 Gi | – |
| **JonasPC** `jonaspc` 192.168.1.59 jonas | CachyOS | Ryzen 9 9900X 12c/24t | **60 Gi** | **Quadro P2000** + iGPU | schnellster Knoten |
| **Omarchy** `omarchy` 192.168.1.109 jonas | Omarchy | **8c** | 15 Gi | iGPU | dieser Agent-Rechner |
| **Windows** `win` 192.168.1.35 | – | – | – | aktuell **nicht erreichbar** |
| (später) | **Handy/iPad** | Android+iOS, `llama_flutter_android`/Metal | – | – | App-Knoten/RPC-Worker vorgesehen |

**CPU-only**, **kein funktionierendes GPU-Backend**; P2000/Pascal langsamer + 5 GB. **JonasPC heute nicht erreichbar** (war ok).

### Flint-40B-A2.5B-8GB-REAP50-UD-IQ2_XXS (6,5 GB, Flint-Arch, **quantisiert**)

| Konfig | TPS |
|---|---|
| **nur JonasPC, single, n_threads=4 (vorher)** | 22,3 |
| JonasPC **n_threads=9** | **32,8** (↑~47 %) |
| Thread-Sweep | 1→9,2 · 2→15,3 · 4→22,3 · 6→27,9 · 8→32,7 · **9→32,8** · 12→28,9 · 16→28,8 · **24→1,4** · auto→30,4 |
| **2-Node RPC-Cluster** (JonasPC+Omarchy, equal) | 32,3 |
| **+ Worker-Weight=4** | 32,9 |
| **getrennte parallele Cluster** (je 2-Node, n_threads=5) | je ~20,3 · kombiniert ~40,6 · pro Stream ↓ Contention |
| **Replikation + Failover + Router** (echte Knotenausfall-Tests) | s. §3 |
| **end-to-end via Proxmox-LXC-Router → Omarchy-Node** (heute) | **~4,9 TPS** (8c-Knoten; **nicht** die 32,8 von JonasPC!) |
| **GPU/Vulkan P2000** | langsamer + Crash → CPU-only |
| **n_ctx 8192 vs 4096** | ~gleich |

**Kleineres schnellstes Flint = IQ2_XXS**; `flint-Q4_K_M` (22 GB) langsamer. **n_threads≈9** auf 12c/24t; **24/SMT kollabiert**; Concurrency nicht gebatcht (Bridge serialisiert). 

### Andere Modelle (ehrlich)

- **Amazon-FMR/Ergo** (Amazon Frontier Model Research): **1,1 T MoE/55 B aktiv**, MXFP4 ~626 GB / BF16 ~2,2 TB, **kein** GGUF/llama.cpp-offiziell; **vLLM-nightly + GPU**. **NICHT** auf ~90-GB-Cluster + altem llama.cpp + keiner Pipeline. → **nicht lauffähig hier.** 
- **Inkling 2 Mini** (Thinking Machines): ~26,4 B MoE/3–5,4 B aktiv, **looped**, multimodal; **quantisiert GGUF**; **llama.cpp b12600 + inkling2_loop**. **GETESTET: lädt + generiert, aber ~0,1 TPS** auf 8c/15-GiB + knapp RAM + looped + CPU-only. **Multimodal nicht verdrahtet; EOS-Warnung.** → läuft, **nicht schnell**. 

### Fehlertoleranz (gemessen)

**Replikation + Failover + Supervisor**, **nicht** Split-Fault-Tolerance:
- **`recover()`** + `POST /v1/recover`, `generateWithRecovery`, re-register **nur erreichbare** Worker, reload, retry. 
- **Failover-Router** (Down-Mark, Re-Join, Retry). **Restart=always.** **`FLINT_REQUIRE_CLUSTER`**. 
- **Knoten killen → API weiter → Knoten zurück → Re-Join** ✅; **Split-Cluster** kann Knotenausfall mit Gewichten **nicht** überleben ❌. 

---

## 2) Vorgang — **Proxmox-LXC anlegen + starten** (was ich gemacht habe)

Auf **`pve`** (root, `ssh pve`), **neuer** Container, nichts Bestehendes angefasst:

```bash
# 1) Template (Debian 13 standard) – war bereits im Cache; sonst:
pveam update
pveam download local debian-13-standard_13.6-1_amd64.tar.zst

# 2) LXC erstellen + starten
pct create 120 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst \
  --hostname flint-node \
  --cores 4 --memory 3072 --swap 512 \
  --rootfs local-lvm:8 \
  --net0 name=eth0,bridge=vmbr0,ip=dhcp \
  --unprivileged 1 --onboot 1 --start 1
# (WARN „nesting" kann man ignorieren; VMID 120 frei gewählt)
pct status 120                 # running
pct exec 120 -- ip addr        # IP ermitteln -> 192.168.1.167
```

**Bewusst schlank:** LXC 120 braucht **kein Modell/kein RAM-fressendes Gewicht**, weil **hier `flint_router`** läuft; **RAM-knapper Hypervisor** + viele VMs → **3 GiB**. 

### Router in LXC starten (kompilierter, eigenständiger Dart-Binary, kein dart im CT)

```bash
# auf Admin-Maschine kompilieren:
dart compile exe flint_router.dart -o flint_router
scp flint_router pve:/tmp/flint_router
ssh pve
pct push 120 /tmp/flint_router /tmp/flint_router
pct exec 120 -- sh -c 'chmod +x /tmp/flint_router'
pct exec 120 -- sh -c 'nohup env \
  FLINT_NODES=http://192.168.1.109:8081,http://192.168.1.59:8081 \
  FLINT_ROUTER_HOST=0.0.0.0 FLINT_ROUTER_PORT=8090 \
  /tmp/flint_router > /tmp/router.log 2>&1 &'
```

### Modellknoten (Flint) – repliziert, selbstheilend

```bash
LD_LIBRARY_PATH=<libdir> \
FLINT_MODEL=/home/jonas/Documents/models/Flint-40B-A2.5B-8GB-REAP50-UD-IQ2_XXS.gguf \
FLINT_BRIDGE=<libdir>/libplm_bridge.so \
FLINT_HOST=0.0.0.0 FLINT_PORT=8081 FLINT_N_THREADS=9 \
dart run flint_server.dart
```
Für Fault-Tolerance **Router→≥2 replizierte Knoten** + **`tool/flint-node.service`/`tool/flint-router.service`** (`Restart=always`) + `tool/run_with_restart.sh`. 

**Optional RPC-Split (Kapazität für größere Modelle, NICHT fault-tolerant):** `FLINT_CLUSTER=ip:50052,...`, `FLINT_CLUSTER_WEIGHTS`, `FLINT_LOCAL_WEIGHT`; Worker `plm_worker_start`. 

---

## 3) Was GESTARTET ist (aktueller Zustand)

- **LXC120 `flint-node`** auf Proxmox **läuft**. 
- **`flint_router`** im LXC **:8090** läuft; **`FLINT_NODES=http://192.168.1.109:8081`**. 
- **Flint-Knoten** auf **omarchy :8081** läuft (8c, patched bridge `~/flint-runtime`). 
- **Verifiziert:** `GET http://192.168.1.167:8090/health` → `nodes_up=1`; `POST /v1/chat/completions` über LXC-Router → echte Antwort + `usage`. **~4,9 TPS** (dieser 8c-Knoten). 

**API:**
```bash
curl http://192.168.1.167:8090/health
curl http://192.168.1.167:8090/v1/models
curl -X POST http://192.168.1.167:8090/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"Hallo"}],"max_tokens":256}'
curl -X POST http://<node>:8081/v1/recover     # recover
```

---

## 4) Honesty / Caveats

- **Kein Single-Machine-Only.** Replikation+Failover real; Split-Cluster nicht fault-tolerant. 
- **TPS hängt vom Knoten:** 32,8 (JonasPC 9900X) vs ~4,9 (omarchy 8c, heute) vs ~0,1 (Inkling-CPU). 
- **JonasPC aktuell nicht erreichbar**; **win** down; **pve-CT** RAM-knapp + Hypervisor; **Ergo** passt nicht; **Inkling** langsam + multimodal nicht verdrahtet. 
- **`usage`** gefüllt (gefixt); **Modell-ID** korrekt; **`local_weight`** Code-Fix + Rebuild (Cross-Machine-Wirkung **nochmal messen**). 
- **Windows-/Handy-iPad-Knoten**, **GPU-Backend**, **Ergo**, **Inkling-Speed**, **Split-Re-Sharding**, **Auth/mTLS**, **echtes Poweroff**, **größeres Modell + Effizienz** = offen. 
- **Keine Secrets** protokolliert. 
