import sitemap from "@astrojs/sitemap";
import { defineConfig } from "astro/config";

export default defineConfig({
  site: "https://dbrrt.github.io",
  base: "/bolt",
  trailingSlash: "always",
  // OpenMint builds /docs from the docs folder. See .github/workflows/pages.yml.
  // Astro does not prefix redirect targets with `base`.
  redirects: {
    "/guide": "/bolt/docs/",
    "/reference": "/bolt/docs/reference/server/",
  },
  devToolbar: { enabled: false },
  integrations: [sitemap()],
});
