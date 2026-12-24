import { useEffect, useState } from "react";
import { api, Unauthorized } from "./api";
import Dashboard from "./pages/Dashboard";
import Chat from "./pages/Chat";
import Memory from "./pages/Memory";
import Tasks from "./pages/Tasks";
import Devices from "./pages/Devices";
import Skills from "./pages/Skills";

const TABS = [
  { id: "chat", label: "Chat", icon: "💬" },
  { id: "dashboard", label: "Status", icon: "📊" },
  { id: "memory", label: "Memory", icon: "🧠" },
  { id: "tasks", label: "Tasks", icon: "⚙️" },
  { id: "devices", label: "Geräte", icon: "🖥️" },
  { id: "skills", label: "Skills", icon: "🧩" },
] as const;

type TabId = (typeof TABS)[number]["id"];

export default function App() {
  const [tab, setTab] = useState<TabId>("chat");
  const [auth, setAuth] = useState<"loading" | "ok" | "login">("loading");
  const [password, setPassword] = useState("");
  const [error, setError] = useState("");

  const check = async () => {
    try {
      const me = await api.me();
      setAuth(me.authenticated || !me.auth_required ? "ok" : "login");
    } catch {
      setAuth("login");
    }
  };

  useEffect(() => {
    check();
  }, []);

  const login = async () => {
    setError("");
    try {
      await api.login(password);
      setPassword("");
      await check();
    } catch (e) {
      setError(e instanceof Unauthorized ? "Falsches Passwort" : String(e));
    }
  };

  if (auth === "loading") {
    return <div className="flex h-full items-center justify-center text-sm text-gray-400">JARVIS startet …</div>;
  }

  if (auth === "login") {
    return (
      <div className="flex h-full flex-col items-center justify-center gap-4 px-6">
        <div className="text-4xl">◉</div>
        <h1 className="text-xl font-semibold tracking-widest text-cyan-300">JARVIS</h1>
        <p className="text-center text-xs text-gray-400">Persönliches KI-System · Anmeldung erforderlich</p>
        <input
          type="password"
          value={password}
          onChange={(e) => setPassword(e.target.value)}
          onKeyDown={(e) => e.key === "Enter" && login()}
          placeholder="Passwort"
          className="w-full max-w-xs rounded-xl border border-[#1f2a37] bg-[#121821] px-4 py-3 text-sm outline-none focus:border-cyan-500"
        />
        {error && <p className="text-xs text-red-400">{error}</p>}
        <button onClick={login} className="w-full max-w-xs rounded-xl bg-cyan-600 px-4 py-3 text-sm font-medium active:bg-cyan-700">
          Anmelden
        </button>
      </div>
    );
  }

  return (
    <div className="flex h-full flex-col">
      <main className="min-h-0 flex-1 overflow-y-auto px-3 pb-3 pt-3">
        {tab === "chat" && <Chat />}
        {tab === "dashboard" && <Dashboard />}
        {tab === "memory" && <Memory />}
        {tab === "tasks" && <Tasks />}
        {tab === "devices" && <Devices />}
        {tab === "skills" && <Skills />}
      </main>
      <nav className="safe-bottom grid grid-cols-6 border-t border-[#1f2a37] bg-[#0d1219]">
        {TABS.map((t) => (
          <button
            key={t.id}
            onClick={() => setTab(t.id)}
            className={`flex flex-col items-center gap-0.5 py-2 text-[10px] ${
              tab === t.id ? "text-cyan-300" : "text-gray-500"
            }`}
          >
            <span className="text-base leading-none">{t.icon}</span>
            {t.label}
          </button>
        ))}
      </nav>
    </div>
  );
}
