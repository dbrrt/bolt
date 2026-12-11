import sitemap from "@astrojs/sitemap";
import { defineConfig } from "astro/config";

export default defineConfig({
  site: "https://dbrrt.github.io",
  base: "/bolt",
  trailingSlash: "always",
  // Astro does not prefix redirect targets with `base`.
  redirects: {
    "/guide": "/bolt/docs/",
  },
  devToolbar: { enabled: false },
  integrations: [sitemap()],
});
