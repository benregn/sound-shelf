export type BackendOriginParse =
  | { readonly kind: "invalid" }
  | { readonly kind: "missing" }
  | { readonly kind: "origin"; readonly origin: string };

const DECEPTIVE_CHARACTER = /[\s?#*]/u;

// A hostname is only an IPv4 loopback when the URL parser canonicalized it
// to a dotted-decimal IPv4 address in 127/8; a DNS name merely beginning
// with "127." has no loopback guarantee.
const DOTTED_IPV4 = /^[0-9]{1,3}(?:\.[0-9]{1,3}){3}$/u;

const ipv4Octets = (hostname: string): number[] | null => {
  if (!DOTTED_IPV4.test(hostname)) {
    return null;
  }
  const octets = hostname.split(".").map(Number);
  return octets.every((octet) => octet <= 255) ? octets : null;
};

const isLoopbackHostname = (hostname: string): boolean => {
  if (hostname === "localhost") {
    return true;
  }
  const octets = ipv4Octets(hostname);
  if (octets !== null) {
    return octets[0] === 127;
  }
  // ".localhost" itself is not a real name; only subdomains with a nonempty
  // preceding label share the loopback convention.
  return (
    hostname.endsWith(".localhost") && hostname.length > ".localhost".length
  );
};

// Chrome host permissions and DNS both require non-empty labels of valid
// characters; WHATWG accepts names that satisfy neither (empty, leading-,
// consecutive-, or trailing-dot labels, or characters outside DNS labels).
// Internationalized names reach this point already punycoded.
const DNS_LABEL = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/u;

const isDnsHostname = (hostname: string): boolean =>
  hostname
    .split(".")
    .every((label) => label.length <= 63 && DNS_LABEL.test(label));

/**
 * Parses a configured backend origin. Only a bare HTTP(S) origin is accepted:
 * no userinfo, a path other than `/`, query, fragment, wildcard, or non-HTTP
 * scheme. Plain HTTP is limited to loopback development hosts; IPv6 literals
 * are rejected because Chrome host permissions cannot express them. The
 * returned origin is canonical: host and scheme lowercased, default ports
 * removed, configured ports retained.
 */
export const parseBackendOrigin = (
  raw: string | null | undefined
): BackendOriginParse => {
  const trimmed = raw?.trim() ?? "";
  if (trimmed === "") {
    return { kind: "missing" };
  }
  if (DECEPTIVE_CHARACTER.test(trimmed)) {
    return { kind: "invalid" };
  }
  let url: URL;
  try {
    url = new URL(trimmed);
  } catch {
    return { kind: "invalid" };
  }
  if (
    (url.protocol !== "https:" && url.protocol !== "http:") ||
    url.hostname === "" ||
    url.hostname.startsWith("[") ||
    url.username !== "" ||
    url.password !== "" ||
    url.pathname !== "/"
  ) {
    return { kind: "invalid" };
  }
  // The hostname must be a canonical IPv4 address or a valid DNS name;
  // otherwise the derived host permission is a match pattern Chrome cannot
  // install and the origin could never resolve.
  if (ipv4Octets(url.hostname) === null && !isDnsHostname(url.hostname)) {
    return { kind: "invalid" };
  }
  if (url.protocol === "http:" && !isLoopbackHostname(url.hostname)) {
    return { kind: "invalid" };
  }
  return { kind: "origin", origin: url.origin };
};

/**
 * Derives the one host permission matching the configured origin. Chrome
 * match patterns cannot express a port, so the permission covers every port
 * on the configured scheme and hostname; requests and links still use the
 * exact configured origin including its port.
 */
export const backendHostPermission = (origin: string): string => {
  const url = new URL(origin);
  return `${url.protocol}//${url.hostname}/*`;
};

export const backendApiEndpoint = (origin: string): string =>
  new URL("/api/audiobooks", origin).href;

export const backendLibraryUrl = (origin: string): string =>
  new URL("/audiobooks", origin).href;

/**
 * Reads the build-time configured origin. This is only meaningful inside the
 * extension runtime or WXT config evaluation; tests stub the environment.
 */
export const configuredBackendOrigin = (): BackendOriginParse =>
  parseBackendOrigin(import.meta.env.WXT_SOUND_SHELF_BACKEND_ORIGIN);
