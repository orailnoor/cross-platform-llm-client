import { useEffect, useRef, useState } from "react";
import { api, streamChat } from "../api";

type Msg = { role: "user" | "assistant"; content: string; reasoning?: string; model?: string };

export default function Chat() {
  const [msgs, setMsgs] = useState<Msg[]>([]);
  const [input, setInput] = useState("");
  const [busy, setBusy] = useState(false);
  const [session, setSession] = useState<number | null>(null);
  const [sessions, setSessions] = useState<any[]>([]);
  const [showSessions, setShowSessions] = useState(false);
  const [model, setModel] = useState("");
  const [agent, setAgent] = useState(true);
  const [err, setErr] = useState("");
  const bottom = useRef<HTMLDivElement>(null);

  const loadSessions = () => api.get("/api/sessions").then(setSessions).catch(() => undefined);

  useEffect(() => {
    loadSessions();
  }, []);
  useEffect(() => {
    bottom.current?.scrollIntoView({ behavior: "smooth" });
  }, [msgs]);

  const send = async () => {
    const text = input.trim();
    if (!text || busy) return;
    setInput("");
    setErr("");
    setBusy(true);
    setMsgs((m) => [...m, { role: "user", content: text }, { role: "assistant", content: "" }]);
    try {
      await streamChat(text, session, (e) => {
        if (e.type === "start") {
          setSession(e.session_id ?? null);
          setModel(e.model ?? "");
        } else if (e.type === "delta") {
          setMsgs((m) => {
            const copy = [...m];
            copy[copy.length - 1] = { ...copy[copy.length - 1], content: copy[copy.length - 1].content + (e.text || "") };
            return copy;
          });
        } else if (e.type === "reasoning") {
          setMsgs((m) => {
            const copy = [...m];
            copy[copy.length - 1] = { ...copy[copy.length - 1], reasoning: (copy[copy.length - 1].reasoning || "") + (e.text || "") };
            return copy;
          });
        } else if (e.type === "tool") {
          setMsgs((m) => {
            const copy = [...m];
            const last = copy[copy.length - 1];
            copy[copy.length - 1] = { ...last, content: last.content + `⚙️ ${e.name}(${JSON.stringify(e.args ?? {})})\n` };
            return copy;
          });
        } else if (e.type === "error") {
          setErr(e.error || "Fehler");
        } else if (e.type === "done") {
          loadSessions();
        }
      }, agent);
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const openSession = async (sid: number) => {
    const history = await api.get(`/api/sessions/${sid}`);
    setSession(sid);
    setMsgs(history.map((h: any) => ({ role: h.role, content: h.content })));
    setShowSessions(false);
  };

  return (
    <div className="flex h-full flex-col">
      <div className="mb-2 flex items-center gap-2">
        <button onClick={() => setShowSessions((v) => !v)} className="rounded-lg border border-[#1f2a37] px-2 py-1 text-[11px] text-gray-300">
          ☰ Verlauf
        </button>
        <button
          onClick={() => {
            setSession(null);
            setMsgs([]);
          }}
          className="rounded-lg border border-[#1f2a37] px-2 py-1 text-[11px] text-gray-300"
        >
          + Neu
        </button>
        <span className="ml-auto truncate text-[10px] text-gray-500">{model || "auto-routing"}</span>
        <button
          onClick={() => setAgent((v) => !v)}
          className={`rounded-lg border px-2 py-1 text-[10px] ${agent ? "border-cyan-700 text-cyan-300" : "border-[#1f2a37] text-gray-500"}`}
        >
          Agent {agent ? "an" : "aus"}
        </button>
      </div>

      {showSessions && (
        <div className="card mb-2 max-h-56 overflow-y-auto p-2">
          {sessions.length === 0 && <p className="p-2 text-xs text-gray-500">Keine Sitzungen</p>}
          {sessions.map((s) => (
            <button key={s.id} onClick={() => openSession(s.id)} className="block w-full truncate rounded px-2 py-2 text-left text-xs text-gray-300 active:bg-[#1a2330]">
              {s.title} <span className="text-gray-600">· {s.msgs}</span>
            </button>
          ))}
        </div>
      )}

      <div className="min-h-0 flex-1 space-y-2 overflow-y-auto">
        {msgs.length === 0 && (
          <div className="mt-8 text-center text-xs text-gray-500">
            <p className="text-2xl">◉</p>
            <p className="mt-2">JARVIS bereit. Frage etwas oder starte eine Aufgabe.</p>
          </div>
        )}
        {msgs.map((m, i) => (
          <div key={i} className={`max-w-[92%] whitespace-pre-wrap rounded-2xl px-3 py-2 text-[13px] leading-relaxed ${m.role === "user" ? "ml-auto bg-cyan-900/40 text-cyan-50" : "bg-[#121821] text-gray-200"}`}>
            {m.reasoning && (
              <details className="mb-1 text-[10px] text-gray-500">
                <summary className="cursor-pointer">Denkprozess</summary>
                <pre className="mt-1 max-h-40 overflow-auto whitespace-pre-wrap">{m.reasoning}</pre>
              </details>
            )}
            {m.content || (busy ? "…" : "")}
          </div>
        ))}
        {err && <p className="text-xs text-red-400">{err}</p>}
        <div ref={bottom} />
      </div>

      <div className="safe-bottom mt-2 flex items-end gap-2">
        <textarea
          rows={1}
          value={input}
          onChange={(e) => setInput(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter" && !e.shiftKey) {
              e.preventDefault();
              send();
            }
          }}
          placeholder="Nachricht an JARVIS …"
          className="max-h-32 min-h-[44px] flex-1 resize-none rounded-xl border border-[#1f2a37] bg-[#121821] px-3 py-3 text-sm outline-none focus:border-cyan-600"
        />
        <button onClick={send} disabled={busy} className="h-11 rounded-xl bg-cyan-600 px-4 text-sm font-medium disabled:opacity-40">
          {busy ? "…" : "➤"}
        </button>
      </div>
    </div>
  );
}
