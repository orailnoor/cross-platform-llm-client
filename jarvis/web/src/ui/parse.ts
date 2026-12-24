import type { UIBlock } from "./registry";

export type Segment =
  | { kind: "text"; text: string }
  | { kind: "ui"; blocks: UIBlock[] }
  | { kind: "bad"; raw: string };

/** Zerlegt gestreamten Markdown-Text in Text- und ```ui```-JSON-Blöcke. */
export function parseSegments(content: string): Segment[] {
  const out: Segment[] = [];
  const re = /```ui\s*\n([\s\S]*?)(```|$)/g;
  let last = 0;
  let m: RegExpExecArray | null;
  while ((m = re.exec(content))) {
    if (m.index > last) out.push({ kind: "text", text: content.slice(last, m.index) });
    if (m[2] !== "```") {
      // noch nicht abgeschlossener Block (Streaming): als Text anzeigen
      out.push({ kind: "text", text: content.slice(m.index) });
      last = content.length;
      break;
    }
    try {
      const parsed = JSON.parse(m[1]);
      out.push({ kind: "ui", blocks: Array.isArray(parsed) ? parsed : [parsed] });
    } catch {
      out.push({ kind: "bad", raw: m[1] });
    }
    last = m.index + m[0].length;
  }
  if (last < content.length) out.push({ kind: "text", text: content.slice(last) });
  return out;
}
