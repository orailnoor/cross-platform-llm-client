import { useEffect, useState } from "react";
import { api } from "../api";

export default function Devices() {
  const [dev, setDev] = useState<any>(null);
  const [workers, setWorkers] = useState<any[]>([]);
  const [msg, setMsg] = useState("");
  const [execTarget, setExecTarget] = useState<string | null>(null);
  const [cmd, setCmd] = useState("uptime");

  const load = () => {
    api.get("/api/devices").then(setDev).catch(() => undefined);
    api.get("/api/workers").then(setWorkers).catch(() => undefined);
  };
  useEffect(() => {
    load();
  }, []);

  const wake = async (name: string) => {
    try {
      await api.post(`/api/workers/${name}/wake`);
      setMsg(`Wake-on-LAN an ${name} gesendet`);
    } catch (e) {
      setMsg(String(e));
    }
  };

  const exec = async (name: string) => {
    try {
      const r = await api.post(`/api/workers/${name}/exec`, { command: cmd });
      setMsg(r.ok ? r.out.slice(0, 600) : `Fehler: ${r.err}`);
    } catch (e) {
      setMsg(String(e));
    }
  };

  const Dot = ({ on }: { on: boolean }) => <span className={`h-2 w-2 rounded-full ${on ? "bg-emerald-400" : "bg-red-400"}`} />;

  return (
    <div className="space-y-3">
      <h2 className="text-sm font-semibold">Worker-Rechner</h2>
      {workers.map((w) => (
        <div key={w.name} className="card p-3">
          <div className="flex items-center gap-2">
            <Dot on={w.reachable} />
            <h3 className="flex-1 text-sm">{w.name}</h3>
            <span className="text-[10px] text-gray-500">{w.host}</span>
          </div>
          <div className="mt-1 flex flex-wrap gap-x-3 text-[11px] text-gray-400">
            <span>SSH: {w.ssh === true ? "ok" : w.ssh === false ? "verweigert" : "–"}</span>
            {w.cpu && <span>CPU: {w.cpu}</span>}
            {w.mem && <span>RAM: {w.mem} MB</span>}
            {w.uptime && <span>{w.uptime}</span>}
          </div>
          <div className="mt-2 flex flex-wrap gap-2">
            <button onClick={() => wake(w.name)} className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-cyan-300">⏻ Aufwecken</button>
            <button onClick={() => setExecTarget(execTarget === w.name ? null : w.name)} className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-gray-300">⌨ Befehl</button>
            {w.mac && <span className="text-[10px] text-gray-600">MAC {w.mac}</span>}
          </div>
          {execTarget === w.name && (
            <div className="mt-2 flex gap-2">
              <input value={cmd} onChange={(e) => setCmd(e.target.value)} className="flex-1 rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-2 py-1.5 text-xs outline-none" />
              <button onClick={() => exec(w.name)} className="rounded bg-cyan-600 px-3 text-xs">SSH</button>
            </div>
          )}
        </div>
      ))}

      {msg && <pre className="card max-h-40 overflow-auto whitespace-pre-wrap p-3 text-[10px] text-gray-400">{msg}</pre>}

      <h2 className="pt-2 text-sm font-semibold">Geräte</h2>
      <div className="card divide-y divide-[#1f2a37]">
        {(dev?.nas ?? []).map((n: any) => (
          <div key={n.name} className="flex items-center gap-2 p-3 text-xs">
            <Dot on={n.online} />
            <span className="flex-1">NAS · {n.name}</span>
            <span className="text-gray-600">{n.host}</span>
          </div>
        ))}
        <div className="flex items-center gap-2 p-3 text-xs">
          <Dot on={dev?.phone?.online} />
          <span className="flex-1">Smartphone · Pixel 8 Pro</span>
          <span className="text-gray-600">ADB {dev?.phone?.host}</span>
        </div>
        <div className="flex items-center gap-2 p-3 text-xs">
          <Dot on={dev?.printer?.online} />
          <span className="flex-1">3D-Drucker · Moonraker</span>
          <span className="text-gray-600">{dev?.printer?.url || "nicht konfiguriert"}</span>
        </div>
      </div>
    </div>
  );
}
