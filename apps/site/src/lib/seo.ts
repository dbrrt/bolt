export const product =
  "HTTP/1.1, HTTP/2, HTTP/3, and gRPC from one handler, in Zig. QUIC and TLS 1.3 included, with no OpenSSL and no dependencies.";

/** Absolute public URL for this page, without a query string or hash. */
export function absolutePage(site: URL, pathname: string): string {
  const path = pathname.endsWith("/") ? pathname : `${pathname}/`;
  return new URL(path, site).href;
}

export function homeUrl(site: URL): string {
  return new URL(import.meta.env.BASE_URL, site).href;
}

export function sitemapUrl(site: URL): string {
  return new URL(`${import.meta.env.BASE_URL}sitemap-index.xml`, site).href;
}

export function structuredData(input: {
  home: string;
  canonical: string;
  title: string;
  description: string;
}): string {
  const data = {
    "@context": "https://schema.org",
    "@graph": [
      {
        "@type": "WebSite",
        "@id": `${input.home}#website`,
        name: "bolt",
        url: input.home,
        description: product,
        inLanguage: "en",
      },
      {
        "@type": "SoftwareSourceCode",
        "@id": `${input.home}#software`,
        name: "bolt",
        description: product,
        url: input.home,
        codeRepository: "https://github.com/dbrrt/bolt",
        programmingLanguage: { "@type": "ComputerLanguage", name: "Zig" },
        license: "https://www.apache.org/licenses/LICENSE-2.0",
      },
      {
        "@type": "WebPage",
        "@id": `${input.canonical}#webpage`,
        url: input.canonical,
        name: input.title,
        description: input.description,
        isPartOf: { "@id": `${input.home}#website` },
        about: { "@id": `${input.home}#software` },
        inLanguage: "en",
      },
    ],
  };
  return JSON.stringify(data).replaceAll("<", "\\u003c");
}
