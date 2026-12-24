import { useEffect, useState } from "react";
import { api } from "../api";

export default function Tasks() {
  const [data, setData] = useState<any>({ tasks: [], runs: [] });
  const [form, setForm] = useState({ name: "", prompt: "", kind: "agent", schedule: "" });
  const [open, setOpen] = useState(false);
  const [err, setErr] = useState("");

  const load = () => api.get("/api/tasks").then(setData).catch((e) => setErr(String(e)));
  useEffect(() => {
    load();
    const iv = setInterval(load, 15000);
    return () => clearInterval(iv);
  }, []);

  const create = async () => {
    if (!form.name || !form.prompt) return;
    try {
      await api.post("/api/tasks", form);
      setForm({ name: "", prompt: "", kind: "agent", schedule: "" });
      setOpen(false);
      load();
    } catch (e) {
      setErr(String(e));
    }
  };

  return (
    <div className="space-y-3">
      <div className="flex items-center justify-between">
        <h2 className="text-sm font-semibold">Aufgaben & Scheduler</h2>
        <button onClick={() => setOpen((v) => !v)} className="rounded-lg bg-cyan-600 px-3 py-1.5 text-xs">+ Aufgabe</button>
      </div>

      {open && (
        <div className="card space-y-2 p-3">
          <input value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} placeholder="Name" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <textarea value={form.prompt} onChange={(e) => setForm({ ...form, prompt: e.target.value })} rows={3} placeholder="Prompt oder Shell-Befehl" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <div className="flex gap-2">
            <select value={form.kind} onChange={(e) => setForm({ ...form, kind: e.target.value })} className="rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-2 py-2 text-xs">
              <option value="agent">Hermes-Agent</option>
              <option value="shell">Shell</option>
              <option value="check">Systemcheck</option>
            </select>
            <input value={form.schedule} onChange={(e) => setForm({ ...form, schedule: e.target.value })} placeholder="Cron z. B. 0 8 * * *" className="flex-1 rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-xs outline-none" />
          </div>
          <div className="flex gap-2">
            <button onClick={create} className="flex-1 rounded-lg bg-cyan-600 py-2 text-sm">Anlegen</button>
            <button onClick={() => setOpen(false)} className="rounded-lg border border-[#1f2a37] px-4 text-sm">Abbrechen</button>
          </div>
        </div>
      )}

      {err && <p className="text-xs text-red-400">{err}</p>}

      {data.tasks.map((t: any) => (
        <div key={t.id} className="card p-3">
          <div className="flex items-center gap-2">
            <span className={`h-1.5 w-1.5 rounded-full ${t.enabled ? "bg-emerald-400" : "bg-gray-600"}`} />
            <h3 className="min-w-0 flex-1 truncate text-sm">{t.name}</h3>
            <span className="text-[10px] text-gray-500">{t.kind}</span>
          </div>
          <p className="mt-1 line-clamp-2 text-[11px] text-gray-500">{t.prompt}</p>
          <div className="mt-1 flex flex-wrap items-center gap-2 text-[10px] text-gray-500">
            {t.schedule && <span className="rounded bg-[#1f2a37] px-1.5 py-0.5">⏱ {t.schedule}</span>}
            {t.last_status && (
              <span className={t.last_status === "done" ? "text-emerald-400" : "text-red-400"}>{t.last_status}</span>
            )}
          </div>
          <div className="mt-2 flex gap-2">
            <button onClick={() => api.post(`/api/tasks/${t.id}/run`).then(load)} className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-cyan-300">▶ Ausführen</button>
            <button onClick={() => api.post(`/api/tasks/${t.id}/toggle`).then(load)} className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-gray-300">{t.enabled ? "Pause" : "Aktivieren"}</button>
            <button
              onClick={() => confirm("Task löschen?") && api.del(`/api/tasks/${t.id}`).then(load)}
              className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-red-400"
            >
              Löschen
            </button>
          </div>
        </div>
      ))}

      <h3 className="pt-2 text-xs font-semibold text-gray-300">Letzte Läufe</h3>
      {data.runs.slice(0, 20).map((r: any) => (
        <details key={r.id} className="card p-2 text-xs">
          <summary className="flex cursor-pointer items-center gap-2">
            <span className={r.status === "done" ? "text-emerald-400" : r.status === "running" ? "text-cyan-300" : "text-red-400"}>{r.status}</span>
            <span className="min-w-0 flex-1 truncate text-gray-300">{r.name}</span>
            <span className="text-[10px] text-gray-600">{r.started_at?.slice(5, 16)}</span>
          </summary>
          <pre className="mt-2 max-h-48 overflow-auto whitespace-pre-wrap text-[10px] text-gray-500">{r.output?.slice(-3000)}</pre>
        </details>
      ))}
    </div>
  );
}
