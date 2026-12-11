const repoUrl = "https://github.com/dbrrt/bolt";
const releasesUrl = "https://github.com/dbrrt/bolt/releases";

export type GitHubMeta = {
  repoUrl: string;
  release?: { tag: string; href: string };
  stars?: number;
};

let cached: { at: number; meta: GitHubMeta } | undefined;

async function getJson(url: string, headers: Record<string, string> = {}) {
  try {
    const res = await fetch(url, { headers, signal: AbortSignal.timeout(4000) });
    if (!res.ok) return undefined;
    return await res.json();
  } catch {
    return undefined;
  }
}

function parseCount(data: { value?: string; message?: string } | undefined) {
  if (!data) return undefined;
  for (const raw of [data.value, data.message]) {
    if (raw == null) continue;
    const text = String(raw).replace(/,/g, "").trim();
    if (/^\d+$/.test(text)) return Number(text);
    const thousands = text.match(/^(\d+(?:\.\d+)?)k$/i);
    if (thousands) return Math.round(Number(thousands[1]) * 1000);
  }
  return undefined;
}

/** Release tag and star count. Cached for ten minutes so a docs preview does not burn the GitHub rate limit. */
export async function githubMeta(): Promise<GitHubMeta> {
  if (cached && Date.now() - cached.at < 10 * 60 * 1000) return cached.meta;

  const token = process.env.GITHUB_TOKEN || process.env.GH_TOKEN;
  const auth: Record<string, string> = { Accept: "application/vnd.github+json" };
  if (token) auth.Authorization = `Bearer ${token}`;

  const [latest, repo, shieldStars, shieldRelease] = await Promise.all([
    getJson("https://api.github.com/repos/dbrrt/bolt/releases/latest", auth),
    getJson("https://api.github.com/repos/dbrrt/bolt", auth),
    getJson("https://img.shields.io/github/stars/dbrrt/bolt.json"),
    getJson("https://img.shields.io/github/v/release/dbrrt/bolt.json"),
  ]);

  const stars = typeof repo?.stargazers_count === "number" ? repo.stargazers_count : parseCount(shieldStars);

  let release: GitHubMeta["release"];
  if (latest?.tag_name) {
    release = { tag: latest.tag_name, href: latest.html_url ?? releasesUrl };
  } else if (typeof shieldRelease?.value === "string" && shieldRelease.value) {
    const tag = shieldRelease.value.startsWith("v") ? shieldRelease.value : `v${shieldRelease.value}`;
    release = { tag, href: `${releasesUrl}/tag/${tag}` };
  }

  const meta: GitHubMeta = { repoUrl, release, stars };
  cached = { at: Date.now(), meta };
  return meta;
}

export function formatStars(stars: number) {
  if (stars < 1000) return String(stars);
  const digits = stars >= 10000 ? 0 : 1;
  return `${(stars / 1000).toFixed(digits).replace(/\.0$/, "")}k`;
}
