// Wiederverwendbare UI-Bausteine im shadcn-Stil für dynamische Chat-Antworten.
// Der Agent liefert JSON-Blöcke (```ui ...```), die hier auf Komponenten gemappt werden.
import type { ReactNode } from "react";

export type UIBlock = { type: string; [key: string]: any };

function cx(...parts: (string | false | undefined)[]) {
  return parts.filter(Boolean).join(" ");
}

export function Badge({ children, tone = "default" }: { children: ReactNode; tone?: "default" | "success" | "warn" | "error" | "info" }) {
  const tones: Record<string, string> = {
    default: "bg-[#1f2a37] text-gray-300",
    success: "bg-emerald-900/40 text-emerald-300",
    warn: "bg-amber-900/40 text-amber-300",
    error: "bg-red-900/40 text-red-300",
    info: "bg-cyan-900/40 text-cyan-300",
  };
  return <span className={cx("inline-flex items-center rounded-full px-2 py-0.5 text-[10px] font-medium", tones[tone])}>{children}</span>;
}

function Card({ block }: { block: UIBlock }) {
  return (
    <div className="card overflow-hidden p-3">
      {(block.title || block.badge) && (
        <div className="mb-2 flex items-center gap-2">
          {block.title && <h3 className="min-w-0 flex-1 truncate text-sm font-semibold text-gray-100">{block.title}</h3>}
          {block.badge && <Badge tone={block.tone || "info"}>{block.badge}</Badge>}
        </div>
      )}
      {block.subtitle && <p className="mb-2 text-[11px] text-gray-500">{block.subtitle}</p>}
      {block.body && <p className="whitespace-pre-wrap text-[12px] text-gray-300">{block.body}</p>}
      {Array.isArray(block.items) && (
        <div className="mt-2 divide-y divide-[#1f2a37]">
          {block.items.map((it: any, i: number) => (
            <div key={i} className="flex items-center gap-2 py-1.5 text-[12px]">
              <span className="min-w-0 flex-1 truncate text-gray-400">{it.label}</span>
              <span className="text-gray-200">{it.value}</span>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

function Stats({ block }: { block: UIBlock }) {
  const items: any[] = block.items || [];
  return (
    <div className="grid grid-cols-2 gap-2">
      {items.map((it, i) => (
        <div key={i} className="card p-3">
          <div className="text-lg font-semibold text-cyan-300">{it.value}</div>
          <div className="text-[10px] text-gray-500">{it.label}</div>
          {it.hint && <div className="mt-0.5 text-[9px] text-gray-600">{it.hint}</div>}
        </div>
      ))}
    </div>
  );
}

function Progress({ block }: { block: UIBlock }) {
  const rows: any[] = block.items || [block];
  return (
    <div className="card space-y-2.5 p-3">
      {block.title && <h3 className="text-xs font-semibold text-gray-200">{block.title}</h3>}
      {rows.map((r, i) => {
        const v = Math.max(0, Math.min(100, Number(r.value) || 0));
        const color = v > 90 ? "bg-red-500" : v > 75 ? "bg-amber-500" : "bg-cyan-500";
        return (
          <div key={i}>
            <div className="mb-1 flex justify-between text-[11px] text-gray-400">
              <span>{r.label}</span>
              <span>{r.detail ?? `${v.toFixed(0)}%`}</span>
            </div>
            <div className="h-1.5 overflow-hidden rounded-full bg-[#1f2a37]">
              <div className={cx("h-full rounded-full", color)} style={{ width: `${v}%` }} />
            </div>
          </div>
        );
      })}
    </div>
  );
}

function Table({ block }: { block: UIBlock }) {
  const cols: string[] = block.columns || [];
  const rows: any[][] = block.rows || [];
  return (
    <div className="card overflow-hidden">
      {block.title && <h3 className="border-b border-[#1f2a37] px-3 py-2 text-xs font-semibold text-gray-200">{block.title}</h3>}
      <div className="overflow-x-auto">
        <table className="w-full text-left text-[11px]">
          <thead className="bg-[#0f151d] text-gray-500">
            <tr>{cols.map((c, i) => <th key={i} className="whitespace-nowrap px-3 py-2 font-medium">{c}</th>)}</tr>
          </thead>
          <tbody className="divide-y divide-[#1f2a37]">
            {rows.map((r, i) => (
              <tr key={i}>{r.map((cell, j) => <td key={j} className="whitespace-nowrap px-3 py-2 text-gray-300">{String(cell)}</td>)}</tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}

function List({ block }: { block: UIBlock }) {
  const items: any[] = block.items || [];
  return (
    <div className="card p-3">
      {block.title && <h3 className="mb-2 text-xs font-semibold text-gray-200">{block.title}</h3>}
      <div className="space-y-2">
        {items.map((it, i) => (
          <div key={i} className="flex items-start gap-2">
            <span className="mt-1 h-1.5 w-1.5 shrink-0 rounded-full bg-cyan-500" />
            <div className="min-w-0 flex-1">
              <div className="flex items-center gap-2 text-[12px] text-gray-200">
                <span className="min-w-0 flex-1 truncate">{it.title}</span>
                {it.status && <Badge tone={it.tone || "default"}>{it.status}</Badge>}
              </div>
              {it.subtitle && <p className="text-[10px] text-gray-500">{it.subtitle}</p>}
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}

function Chart({ block }: { block: UIBlock }) {
  const data: { label: string; value: number }[] = (block.data || []).map((d: any) => ({
    label: String(d.label ?? ""),
    value: Number(d.value) || 0,
  }));
  const max = Math.max(1, ...data.map((d) => d.value));
  const w = 300, h = 80, pad = 4;
  const bw = data.length ? (w - pad * (data.length + 1)) / data.length : w;
  return (
    <div className="card p-3">
      {block.title && <h3 className="mb-2 text-xs font-semibold text-gray-200">{block.title}</h3>}
      <svg viewBox={`0 0 ${w} ${h + 16}`} className="w-full">
        {data.map((d, i) => {
          const bh = (d.value / max) * h;
          const x = pad + i * (bw + pad);
          return (
            <g key={i}>
              <rect x={x} y={h - bh} width={bw} height={bh} rx={2} fill="#22d3ee" opacity={0.85} />
              <text x={x + bw / 2} y={h + 12} textAnchor="middle" fontSize={7} fill="#6b7280">{d.label.slice(0, 10)}</text>
            </g>
          );
        })}
      </svg>
    </div>
  );
}

function Actions({ block, onAction }: { block: UIBlock; onAction?: (prompt: string) => void }) {
  const items: any[] = block.items || [];
  return (
    <div className="flex flex-wrap gap-2">
      {items.map((it, i) => (
        <button
          key={i}
          onClick={() => onAction?.(it.prompt || it.label)}
          className="rounded-lg border border-[#1f2a37] bg-[#121821] px-3 py-1.5 text-[11px] text-cyan-300 active:bg-[#1a2330]"
        >
          {it.label}
        </button>
      ))}
    </div>
  );
}

const REGISTRY: Record<string, (p: { block: UIBlock; onAction?: (p: string) => void }) => ReactNode> = {
  card: ({ block }) => <Card block={block} />,
  stats: ({ block }) => <Stats block={block} />,
  progress: ({ block }) => <Progress block={block} />,
  table: ({ block }) => <Table block={block} />,
  list: ({ block }) => <List block={block} />,
  chart: ({ block }) => <Chart block={block} />,
  actions: ({ block, onAction }) => <Actions block={block} onAction={onAction} />,
};

export function UIRenderer({ blocks, onAction }: { blocks: UIBlock[]; onAction?: (prompt: string) => void }) {
  return (
    <div className="my-2 space-y-2">
      {blocks.map((b, i) => {
        const comp = REGISTRY[b.type];
        if (!comp) {
          return (
            <div key={i} className="card p-2 text-[10px] text-amber-300">
              Unbekannter UI-Baustein: {b.type}
            </div>
          );
        }
        return <div key={i}>{comp({ block: b, onAction })}</div>;
      })}
    </div>
  );
}
