import { useEffect, useState } from "react";
import { api } from "../api";

function Bar({ label, value, detail }: { label: string; value: number; detail?: string }) {
  const color = value > 90 ? "bg-red-500" : value > 75 ? "bg-amber-500" : "bg-cyan-500";
  return (
    <div>
      <div className="mb-1 flex justify-between text-xs text-gray-400">
        <span>{label}</span>
        <span>{detail ?? `${value.toFixed(0)}%`}</span>
      </div>
      <div className="h-1.5 overflow-hidden rounded-full bg-[#1f2a37]">
        <div className={`h-full ${color}`} style={{ width: `${Math.min(value, 100)}%` }} />
      </div>
    </div>
  );
}

export default function Dashboard() {
  const [s, setS] = useState<any>(null);
  const [err, setErr] = useState("");

  useEffect(() => {
    let alive = true;
    const load = () =>
      api
        .get("/api/status")
        .then((d) => alive && setS(d))
        .catch((e) => alive && setErr(String(e)));
    load();
    const iv = setInterval(load, 10000);
    return () => {
      alive = false;
      clearInterval(iv);
    };
  }, []);

  if (err) return <p className="p-4 text-sm text-red-400">{err}</p>;
  if (!s) return <p className="p-4 text-sm text-gray-400">Lade Status …</p>;

  return (
    <div className="space-y-3">
      <div className="card p-4">
        <div className="flex items-center gap-2">
          <span className={`h-2 w-2 rounded-full ${s.local_health?.ok ? "bg-emerald-400" : "bg-red-400"}`} />
          <h2 className="text-sm font-semibold">JARVIS Core</h2>
          <span className="ml-auto text-[10px] text-gray-500">seit {Math.floor(s.uptime_s / 3600)}h</span>
        </div>
        <div className="mt-3 space-y-1 text-xs text-gray-400">
          <p>Agent: <span className="text-gray-200">{s.agent}</span></p>
          <p>Router: <span className="text-gray-200">{s.model_router}</span></p>
          <p>Lokale KI: <span className={s.local_health?.ok ? "text-emerald-400" : "text-red-400"}>{s.local_health?.ok ? "online" : "offline"}</span></p>
          <p>LiteLLM: <span className={s.litellm?.ok ? "text-emerald-400" : "text-amber-400"}>{s.litellm?.ok ? `${s.litellm.models?.length ?? 0} Modelle` : "nicht erreichbar"}</span></p>
        </div>
      </div>

      <div className="card space-y-3 p-4">
        <Bar label="CPU" value={s.cpu.percent} detail={`${s.cpu.cores} Kerne · ${s.cpu.percent.toFixed(0)}%`} />
        <Bar label="RAM" value={s.memory.percent} detail={`${s.memory.used_mb} / ${s.memory.total_mb} MB`} />
        <Bar label="Speicher" value={s.disk.percent} detail={`${s.disk.free_gb} GB frei`} />
      </div>

      <div className="grid grid-cols-3 gap-2">
        {[
          ["Memory", s.counts.memories],
          ["Tasks", s.counts.tasks],
          ["Aktiv", s.counts.active_runs],
        ].map(([label, v]) => (
          <div key={label as string} className="card p-3 text-center">
            <div className="text-lg font-semibold text-cyan-300">{v as number}</div>
            <div className="text-[10px] text-gray-500">{label as string}</div>
          </div>
        ))}
      </div>

      <div className="card p-4">
        <h3 className="mb-2 text-xs font-semibold text-gray-300">Letzte Ereignisse</h3>
        <div className="space-y-1.5">
          {(s.events ?? []).map((e: any) => (
            <div key={e.id} className="flex gap-2 text-[11px]">
              <span className={e.level === "error" ? "text-red-400" : e.level === "warn" ? "text-amber-400" : "text-gray-500"}>
                {e.level}
              </span>
              <span className="text-gray-400">{e.source}</span>
              <span className="min-w-0 flex-1 truncate text-gray-300">{e.message}</span>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}
