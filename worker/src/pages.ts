import type { SharedRevision } from "./db";

const styles = `
  :root { color-scheme: dark; --bg: #0d0f12; --panel: #16191e; --line: #262a31; --fg: #eef0f3; --muted: #9aa1ac; --accent: #7aa2ff; }
  * { box-sizing: border-box; }
  body { margin: 0; min-height: 100vh; background: var(--bg); color: var(--fg);
    font: 15px/1.5 ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
    display: flex; flex-direction: column; align-items: center; }
  header { width: 100%; max-width: 1040px; padding: 20px 24px; display: flex; align-items: center; gap: 10px; }
  .mark { width: 22px; height: 22px; border-radius: 6px; background: linear-gradient(135deg, var(--accent), #b08cff); }
  .brand { font-weight: 600; letter-spacing: 0.01em; }
  main { width: 100%; max-width: 1040px; padding: 0 24px 48px; }
  video { display: block; width: 100%; aspect-ratio: 16 / 9; background: #000; border-radius: 12px; border: 1px solid var(--line); }
  h1 { font-size: 22px; font-weight: 600; margin: 20px 0 4px; }
  p { margin: 0; color: var(--muted); }
`;

const htmlSpecial = /[&<>"']/g;

// Tagged template that escapes every interpolated value as HTML text.
function html(strings: TemplateStringsArray, ...values: string[]): string {
  let out = strings[0] ?? "";
  values.forEach((value, i) => {
    out += value.replace(htmlSpecial, (c) => `&#${c.charCodeAt(0)};`) + (strings[i + 1] ?? "");
  });
  return out;
}

function page(title: string, body: string): string {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
${html`<title>${title} · Lucid</title>`}
<style>${styles}</style>
</head>
<body>
<header><span class="mark" aria-hidden="true"></span><span class="brand">Lucid</span></header>
<main>${body}</main>
</body>
</html>`;
}

export function playerPage(token: string, share: SharedRevision): string {
  const src = `/s/${encodeURIComponent(token)}/video.mp4`;
  return page(
    share.title,
    html`<video controls playsinline preload="metadata" src="${src}"></video>
<h1>${share.title}</h1>
<p>${share.description}</p>`,
  );
}

export const notFoundPage = page(
  "Not found",
  "<h1>This link is not available</h1><p>It may have been revoked. Ask the person who shared it for a new link.</p>",
);
