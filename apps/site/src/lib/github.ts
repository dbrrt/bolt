const repoUrl = "https://github.com/dbrrt/bolt";
const releasesUrl = "https://github.com/dbrrt/bolt/releases";
export const latestReleaseUrl = `${releasesUrl}/latest`;
export const latestReleaseApi = "https://api.github.com/repos/dbrrt/bolt/releases/latest";

export type GitHubMeta = {
  repoUrl: string;
  release?: { tag: string; href: string };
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

/** Latest release tag. Cached for ten minutes so a docs preview does not burn the GitHub rate limit. */
export async function githubMeta(): Promise<GitHubMeta> {
  if (cached && Date.now() - cached.at < 10 * 60 * 1000) return cached.meta;

  const token = process.env.GITHUB_TOKEN || process.env.GH_TOKEN;
  const auth: Record<string, string> = { Accept: "application/vnd.github+json" };
  if (token) auth.Authorization = `Bearer ${token}`;

  const [latest, shieldRelease] = await Promise.all([
    getJson(latestReleaseApi, auth),
    getJson("https://img.shields.io/github/v/release/dbrrt/bolt.json"),
  ]);

  let release: GitHubMeta["release"];
  if (latest?.tag_name) {
    release = { tag: latest.tag_name, href: latestReleaseUrl };
  } else if (typeof shieldRelease?.value === "string" && shieldRelease.value) {
    const tag = shieldRelease.value.startsWith("v") ? shieldRelease.value : `v${shieldRelease.value}`;
    release = { tag, href: latestReleaseUrl };
  }

  const meta: GitHubMeta = { repoUrl, release };
  cached = { at: Date.now(), meta };
  return meta;
}
