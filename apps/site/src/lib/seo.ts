const product =
  "Pass an address, a port, and a handler. It runs for one HTTP request and answers 400 otherwise. HTTP/1.1 and HTTP/2 in the clear; a TLS handshake is closed.";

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
        version: "0.0.1",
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
