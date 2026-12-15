import { useEffect, useState } from "react";
import { api } from "../api";

export default function Skills() {
  const [data, setData] = useState<any>({ skills: [], workspace_branches: [] });
  const [form, setForm] = useState({ name: "", description: "", content: "" });
  const [open, setOpen] = useState(false);
  const [result, setResult] = useState<any>(null);
  const [err, setErr] = useState("");

  const load = () => api.get("/api/skills").then(setData).catch((e) => setErr(String(e)));
  useEffect(() => {
    load();
  }, []);

  const create = async () => {
    setResult(null);
    try {
      const r = await api.post("/api/skills", form);
      setResult(r);
      if (r.ok) {
        setForm({ name: "", description: "", content: "" });
        load();
      }
    } catch (e) {
      setErr(String(e));
    }
  };

  return (
    <div className="space-y-3">
      <div className="flex items-center justify-between">
        <h2 className="text-sm font-semibold">Skills ({data.skills.length})</h2>
        <button onClick={() => setOpen((v) => !v)} className="rounded-lg bg-cyan-600 px-3 py-1.5 text-xs">+ Skill</button>
      </div>

      {open && (
        <div className="card space-y-2 p-3">
          <p className="text-[10px] text-gray-500">
            Der Skill wird auf einem Git-Branch angelegt, validiert und nur bei Erfolg nach <code>main</code> gemerged –
            sonst automatisch zurückgerollt.
          </p>
          <input value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} placeholder="Name (z. B. nas-backup)" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <input value={form.description} onChange={(e) => setForm({ ...form, description: e.target.value })} placeholder="Kurzbeschreibung" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <textarea value={form.content} onChange={(e) => setForm({ ...form, content: e.target.value })} rows={6} placeholder="Anleitung / Markdown-Inhalt des Skills" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <div className="flex gap-2">
            <button onClick={create} className="flex-1 rounded-lg bg-cyan-600 py-2 text-sm">Anlegen & testen</button>
            <button onClick={() => setOpen(false)} className="rounded-lg border border-[#1f2a37] px-4 text-sm">Abbrechen</button>
          </div>
          {result && (
            <pre className={`max-h-32 overflow-auto whitespace-pre-wrap rounded p-2 text-[10px] ${result.ok ? "bg-emerald-900/20 text-emerald-300" : "bg-red-900/20 text-red-300"}`}>
              {JSON.stringify(result, null, 2)}
            </pre>
          )}
        </div>
      )}

      {err && <p className="text-xs text-red-400">{err}</p>}

      {data.skills.map((s: any) => (
        <div key={s.path} className="card p-3">
          <div className="flex items-center gap-2">
            <h3 className="flex-1 truncate text-sm">{s.name}</h3>
            <span className={`rounded px-1.5 py-0.5 text-[9px] ${s.source === "hermes" ? "bg-violet-900/40 text-violet-300" : "bg-cyan-900/40 text-cyan-300"}`}>{s.source}</span>
          </div>
          <p className="mt-1 text-[11px] text-gray-400">{s.description}</p>
        </div>
      ))}

      <div className="card p-3">
        <h3 className="text-xs font-semibold text-gray-300">Workspace-Branches</h3>
        <div className="mt-1 flex flex-wrap gap-1">
          {(data.workspace_branches ?? []).map((b: string) => (
            <span key={b} className="rounded bg-[#1f2a37] px-1.5 py-0.5 text-[10px] text-gray-400">{b}</span>
          ))}
        </div>
      </div>
    </div>
  );
}
