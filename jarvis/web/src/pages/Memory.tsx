import { useEffect, useState } from "react";
import { api } from "../api";

type Memory = { id: number; title: string; content: string; tags: string; updated_at: string };

export default function Memory() {
  const [items, setItems] = useState<Memory[]>([]);
  const [q, setQ] = useState("");
  const [form, setForm] = useState({ title: "", content: "", tags: "" });
  const [editId, setEditId] = useState<number | null>(null);
  const [open, setOpen] = useState(false);
  const [err, setErr] = useState("");

  const load = (query = q) =>
    api
      .get(`/api/memory?q=${encodeURIComponent(query)}`)
      .then(setItems)
      .catch((e) => setErr(String(e)));

  useEffect(() => {
    load("");
  }, []);

  const save = async () => {
    if (!form.title || !form.content) return;
    try {
      if (editId) await api.put(`/api/memory/${editId}`, form);
      else await api.post("/api/memory", form);
      setForm({ title: "", content: "", tags: "" });
      setEditId(null);
      setOpen(false);
      load();
    } catch (e) {
      setErr(String(e));
    }
  };

  const edit = (m: Memory) => {
    setEditId(m.id);
    setForm({ title: m.title, content: m.content, tags: m.tags });
    setOpen(true);
  };

  const del = async (id: number) => {
    if (!confirm("Memory wirklich löschen?")) return;
    await api.del(`/api/memory/${id}`);
    load();
  };

  return (
    <div className="space-y-3">
      <div className="flex gap-2">
        <input
          value={q}
          onChange={(e) => setQ(e.target.value)}
          onKeyDown={(e) => e.key === "Enter" && load()}
          placeholder="Memory durchsuchen …"
          className="flex-1 rounded-xl border border-[#1f2a37] bg-[#121821] px-3 py-2 text-sm outline-none focus:border-cyan-600"
        />
        <button onClick={() => load()} className="rounded-xl border border-[#1f2a37] px-3 text-sm">🔍</button>
        <button
          onClick={() => {
            setEditId(null);
            setForm({ title: "", content: "", tags: "" });
            setOpen(true);
          }}
          className="rounded-xl bg-cyan-600 px-3 text-sm"
        >
          +
        </button>
      </div>

      {open && (
        <div className="card space-y-2 p-3">
          <input value={form.title} onChange={(e) => setForm({ ...form, title: e.target.value })} placeholder="Titel" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <textarea value={form.content} onChange={(e) => setForm({ ...form, content: e.target.value })} placeholder="Inhalt" rows={4} className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <input value={form.tags} onChange={(e) => setForm({ ...form, tags: e.target.value })} placeholder="Tags (kommagetrennt)" className="w-full rounded-lg border border-[#1f2a37] bg-[#0b0f14] px-3 py-2 text-sm outline-none" />
          <div className="flex gap-2">
            <button onClick={save} className="flex-1 rounded-lg bg-cyan-600 py-2 text-sm">Speichern</button>
            <button onClick={() => setOpen(false)} className="rounded-lg border border-[#1f2a37] px-4 text-sm">Abbrechen</button>
          </div>
        </div>
      )}

      {err && <p className="text-xs text-red-400">{err}</p>}

      {items.map((m) => (
        <div key={m.id} className="card p-3">
          <div className="flex items-start gap-2">
            <div className="min-w-0 flex-1">
              <h3 className="truncate text-sm font-medium text-gray-200">{m.title}</h3>
              <p className="mt-1 whitespace-pre-wrap text-xs text-gray-400">{m.content}</p>
              {m.tags && <p className="mt-1 text-[10px] text-cyan-500">{m.tags}</p>}
            </div>
            <div className="flex flex-col gap-1">
              <button onClick={() => edit(m)} className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-gray-300">✎</button>
              <button onClick={() => del(m.id)} className="rounded border border-[#1f2a37] px-2 py-1 text-[10px] text-red-400">🗑</button>
            </div>
          </div>
        </div>
      ))}
      {items.length === 0 && <p className="py-8 text-center text-xs text-gray-500">Keine Memory-Einträge.</p>}
    </div>
  );
}
