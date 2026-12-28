import { NextResponse, type NextRequest } from "next/server";
import jwt from "jsonwebtoken";
import { isLang } from "@/lib/i18n/lang";
import {
  DEFAULT_LOCALE,
  localeForLang,
  localizePath,
  routerPath,
  splitLocale,
  type Locale,
} from "@/lib/i18n/locale";

// P7 + P6 + P9: the single Next 16 request interceptor.
//
// Two jobs, in order, on every request:
//
//   1. SESSION REFRESH (all routes) — the `session` access JWT lives only
//      ~15 min. RSC server renders (ContinueWatching, the Navbar login
//      state, subscribe buttons) fetch go-api server-side and have no way
//      to refresh on a 401 the way the client authFetch does, and Server
//      Components cannot set cookies. So when the access token is expired
//      but a long-lived `refreshToken` cookie is present, we refresh it
//      HERE — call go-api /api/auth/refresh, then hand the fresh cookies to
//      BOTH this request's RSC render (rewritten Cookie header) and the
//      browser (Set-Cookie). Without this, a logged-in user looks logged
//      out after 15 min on any navigation / language toggle.
//
//   2. AUTH GATE (/admin, /library, library-mode /player, /profile, /settings,
//      /watching) — verify the (now
//      possibly refreshed) session against JWT_SECRET and redirect to
//      /login?from=<path> if absent/expired/tampered, or if go-api says the
//      session it names has ended (sessionVerdict). /admin additionally
//      requires role "admin". Bare /player is a public local-file trial;
//      /player?seriesId=... stays gated because it opens a user's persisted
//      library. /profile (P11) is the user's own subscription list — auth-only,
//      and so is /watching (全部在追), its watching shows as 继续看 cards.
//
// Runtime: Next 16 renamed the deprecated `middleware` convention to this
// `proxy.ts`. Proxy runs on the Node.js runtime (the `runtime` config is
// not allowed here), which is what we need — jsonwebtoken depends on Node
// crypto, and fetch()/getSetCookie() are available.
//
// go-api signs the access JWT with the same secret next-app verifies
// against (shared JWT_SECRET), so the gate's jwt.verify accepts go-api
// sessions and the refreshed session alike.

interface SessionPayload {
  userId?: string;
  sid?: string;
  username?: string;
  role?: string;
}

// The cookies a signed-in browser carries, cleared together once go-api says
// the session behind them has ended.
const AUTH_COOKIES = ["session", "refreshToken", "auth_hint"] as const;

const GO_API_INTERNAL_URL =
  process.env.GO_API_INTERNAL_URL || "http://go-api:8080";

// Refresh slightly before the real expiry so a request that lands right on
// the boundary still renders logged-in.
const EXPIRY_SKEW_MS = 30_000;

export const config = {
  // Run site-wide so the refresh step covers every surface that renders
  // auth state, not just the gated routes. Excludes static assets + the
  // image optimizer so we don't fire on every .png/.css.
  matcher: [
    "/((?!_next/static|_next/image|favicon.ico|.*\\.(?:png|jpe?g|gif|svg|ico|webp|avif|css|js|woff2?)$).*)",
  ],
};

// Takes the path WITHOUT its locale prefix. Passing a raw pathname here is
// the bug this signature exists to prevent: "/en/library" starts with
// neither "/library" nor anything else in the list, so an English visitor
// would have walked straight past the gate.
function isGated(path: string, searchParams: URLSearchParams): boolean {
  return (
    path.startsWith("/admin") ||
    path.startsWith("/library") ||
    (path.startsWith("/player") && searchParams.has("seriesId")) ||
    path.startsWith("/profile") ||
    path.startsWith("/settings") ||
    // 全部在追: the reader's own watching list, auth-only like /profile.
    // Matched at the segment boundary, so a future /watching-something
    // is not swept in by accident.
    path === "/watching" ||
    path.startsWith("/watching/")
  );
}

// Paths the locale step must not touch.
//
// The matcher above is intentionally left alone. It is broader than the
// locale step wants — it still catches /sitemap.xml, /robots.txt, the jassub
// .wasm bundles and /api/* — but narrowing it would also change which
// requests reach the refresh and auth steps, and this project has already
// had one production incident from moving that boundary (server-side refresh
// racing the client's authFetch across a two-slot refresh-token rotation,
// PR #45, reverted in #49). An i18n change is not the place to re-open it.
//
// So the guard lives here instead, and is about one thing: a request that is
// not a page must not be rewritten under a locale segment. Rewriting
// /sitemap.xml to /zh-Hans/sitemap.xml 404s the sitemap, which is the single
// URL this site most needs Google to keep fetching.
//
// The third branch is a list of file types, not "anything with a dot": a
// studio called J.C.STAFF and an email-shaped handle are pages, and the
// earlier `\.[a-z0-9]+$` sent both to the built-in 404 by skipping the
// rewrite a bare URL needs to reach /[lang]/. The list is every type this
// site serves as a file -- the sitemaps and robots.txt, the version stamp,
// public/ and jassub's assets -- and a type missing from it would be
// rewritten under a locale and 404, so the tests beside this enumerate
// the load-bearing ones.
const NON_PAGE_PATH =
  /^\/api\/|^\/_next\/|\.(?:xml|txt|json|ico|png|jpe?g|gif|svg|webp|avif|css|js|mjs|map|wasm|data|woff2?|ttf|otf|webmanifest|vtt|ass|srt|mp4|webm|mp3|m4a)$/i;

function shouldLocalize(pathname: string): boolean {
  return !NON_PAGE_PATH.test(pathname);
}

/**
 * A 301 off the legacy `?lang=en` URLs onto the real English tree.
 *
 * Those URLs were advertised to Google as the English alternate for two and
 * a half months while the server ignored the parameter and served Chinese
 * (see lib/seo/alternates.ts). Now that /en actually exists, they get a
 * permanent redirect to it rather than being left as duplicate Chinese
 * pages. The parameter is dropped: it never meant anything and keeping it
 * would produce a second URL for every English page.
 *
 * Built from the origin rather than nextUrl.clone(), which carries the old
 * query string along — the same trap that once leaked `?id=…` onto /login.
 */
function redirectLegacyLangParam(
  req: NextRequest,
  path: string,
  locale: Locale,
): NextResponse {
  const url = new URL(req.nextUrl.origin);
  url.pathname = localizePath(path, locale);
  for (const [key, value] of req.nextUrl.searchParams) {
    if (key !== "lang") url.searchParams.append(key, value);
  }
  return NextResponse.redirect(url, 301);
}

// True if the session cookie is missing, unparseable, or expired (with
// skew). Uses jwt.decode (no signature check) — the real verification is
// go-api's during refresh and the gate's jwt.verify below.
function needsRefresh(token: string | undefined): boolean {
  if (!token) return true;
  const decoded = jwt.decode(token) as { exp?: number } | null;
  if (!decoded?.exp) return true;
  return decoded.exp * 1000 <= Date.now() + EXPIRY_SKEW_MS;
}

// Pull a cookie value out of an array of Set-Cookie header strings.
function valueFromSetCookies(
  setCookies: string[],
  name: string,
): string | undefined {
  for (const c of setCookies) {
    const eq = c.indexOf("=");
    if (eq !== -1 && c.slice(0, eq) === name) {
      const semi = c.indexOf(";", eq);
      return c.slice(eq + 1, semi === -1 ? undefined : semi);
    }
  }
  return undefined;
}

// Rebuild the incoming Cookie header with refreshed values overwritten in
// place (preserving every other cookie, e.g. `lang`).
function rebuildCookieHeader(
  original: string,
  updates: Record<string, string>,
): string {
  const parts = original ? original.split(/;\s*/).filter(Boolean) : [];
  const applied = new Set<string>();
  const out = parts.map((p) => {
    const eq = p.indexOf("=");
    const key = eq === -1 ? p : p.slice(0, eq);
    if (key in updates) {
      applied.add(key);
      return `${key}=${updates[key]}`;
    }
    return p;
  });
  for (const [k, v] of Object.entries(updates)) {
    if (!applied.has(k)) out.push(`${k}=${v}`);
  }
  return out.join("; ");
}

// The reader's own address for go-api calls made on their behalf. go-api keys
// its per-IP rate limiter on X-Real-IP (auth.clientIP) and falls back to
// r.RemoteAddr, which for a server-side fetch is the next-app CONTAINER's
// address — so without these headers every such call on the site collapses
// into one shared bucket. When it drains, the calls fail and every reader is
// rendered as logged-out at once: a group-wide silent sign-out caused by
// traffic, not by anything wrong with their sessions. lib/api.ts:buildHeaders
// does the same.
function clientAddressHeaders(req: NextRequest): Record<string, string> {
  const headers: Record<string, string> = {};
  const realIp = req.headers.get("x-real-ip");
  if (realIp) headers["X-Real-IP"] = realIp;
  const forwardedFor = req.headers.get("x-forwarded-for");
  if (forwardedFor) headers["X-Forwarded-For"] = forwardedFor;
  return headers;
}

// Bounds the one go-api call a personal page waits on before it renders.
const SESSION_CHECK_TIMEOUT_MS = 2_000;

// Whether go-api still accepts an access token. The gate's jwt.verify only
// proves the token was signed and has not expired, and a device signed out
// from another device's settings page — or by logout, or a password change —
// holds a token that verifies for up to 15 more minutes; go-api refuses it
// (jwtx.WithSessionCheck). "refused" is not yet "signed out": the caller
// lets the refresh token decide (see the gate). "unknown" (unreachable,
// slow, 5xx, rate-limited) lets the page through, as the refresh step does:
// the page's own requests meet the same answer, and a hiccup must not sign
// anyone out.
async function accessVerdict(
  token: string,
  req: NextRequest,
): Promise<"accepted" | "refused" | "unknown"> {
  try {
    const r = await fetch(`${GO_API_INTERNAL_URL}/api/auth/me`, {
      headers: { Authorization: `Bearer ${token}`, ...clientAddressHeaders(req) },
      cache: "no-store",
      signal: AbortSignal.timeout(SESSION_CHECK_TIMEOUT_MS),
    });
    // Only the status is wanted; do not hold the connection for the body.
    void r.body?.cancel().catch(() => {});
    if (r.ok) return "accepted";
    return r.status === 401 ? "refused" : "unknown";
  } catch {
    return "unknown";
  }
}

type RefreshOutcome =
  | { kind: "refreshed"; setCookies: string[]; session: string | undefined }
  | { kind: "refused" } // 401: go-api will never refresh this token
  | { kind: "unavailable" }; // 5xx, network: says nothing about the token

function mayRefreshForRequest(req: NextRequest): boolean {
  if (req.method === "GET" || req.method === "HEAD") return true;
  try {
    const trusted = new URL(process.env.CLIENT_ORIGIN || req.nextUrl.origin).origin;
    const origin = req.headers.get("origin");
    if (origin !== null) return origin === trusted;
    const referer = req.headers.get("referer");
    return referer !== null && new URL(referer).origin === trusted;
  } catch {
    return false;
  }
}

// Refresh the reader's session with go-api, as the reader's own browser
// would. Only a 401 is a verdict on the refresh token; everything else keeps
// the cookies for the next try.
async function refreshWithGoApi(req: NextRequest): Promise<RefreshOutcome> {
  const token = process.env.INTERNAL_REFRESH_TOKEN;
  if (!token || !mayRefreshForRequest(req)) return { kind: "unavailable" };

  try {
    // The real client IP (clientAddressHeaders): the auth limiter is a
    // 120-per-15-minutes bucket, about eight per minute for all users
    // combined if every SSR refresh shared the container's address.
    const headers: Record<string, string> = {
      authorization: `Bearer ${token}`,
      cookie: req.headers.get("cookie") ?? "",
      ...clientAddressHeaders(req),
    };
    // The browser's own User-Agent and Cloudflare's location headers: a
    // refresh rewrites the session's device columns (the settings page's
    // device list), and this fetch otherwise reaches go-api as Node's
    // "node" from nowhere, turning the reader's laptop into an unknown
    // device on every server-side refresh.
    for (const name of ["user-agent", "cf-ipcountry", "cf-ipcity"]) {
      const value = req.headers.get(name);
      if (value) headers[name] = value;
    }
    const r = await fetch(`${GO_API_INTERNAL_URL}/internal/auth/refresh`, {
      method: "POST",
      headers,
      redirect: "error",
    });
    if (r.status === 401) return { kind: "refused" };
    const cookies = r.ok ? r.headers.getSetCookie() : [];
    if (!cookies.length) return { kind: "unavailable" };
    return {
      kind: "refreshed",
      setCookies: cookies,
      session: valueFromSetCookies(cookies, "session"),
    };
  } catch {
    // Transient go-api hiccup — never block the page.
    return { kind: "unavailable" };
  }
}

// A router prefetch renders no reader data, and a page prefetches every gated
// link in view: asking go-api for each would spend the reader's own share of
// the per-IP API limit on links they never open. The navigation that follows
// is a real request and is checked. (A full prefetch — <Link prefetch={true}>
// — carries neither header in Next 16 and is checked like a navigation; src
// has none.) The headers are the client's to set, which is fine: this check
// decides which page shell is shown, while every read and write behind it is
// enforced by go-api.
function isPrefetch(req: NextRequest): boolean {
  return (
    req.headers.has("next-router-prefetch") ||
    req.headers.has("next-router-segment-prefetch")
  );
}

// What this request knows about the reader's session, replaced (never edited)
// as each go-api answer comes in.
interface AuthState {
  /** The access token this request renders with. */
  session: string | undefined;
  /** A refresh's Set-Cookie headers, forwarded to the browser. */
  setCookies: string[] | null;
  /** go-api refused the refresh token for good: the auth cookies are dead. */
  refused: boolean;
}

function afterRefresh(state: AuthState, outcome: RefreshOutcome): AuthState {
  switch (outcome.kind) {
    case "refreshed":
      return {
        session: outcome.session ?? state.session,
        setCookies: outcome.setCookies,
        refused: false,
      };
    case "refused":
      return { session: undefined, setCookies: null, refused: true };
    case "unavailable":
      // Fall through with the existing (stale) session. The gate bounces
      // gated routes to /login; other routes render as logged-out.
      return state;
  }
}

// res.cookies.* rewrites every Set-Cookie header it did not write itself, so
// never call this on a response that already carries forwarded go-api
// cookies (headers.append): a refused refresh and a successful one never
// meet on one response, and the emit step keeps it that way.
function clearAuthCookies(res: NextResponse): void {
  for (const name of AUTH_COOKIES) res.cookies.delete(name);
}

// Sign-in pages skip the form for a reader who already holds a valid-looking
// session; for those the token's session is checked too (see the gate).
function isSignInPage(path: string): boolean {
  return path === "/login" || path === "/register";
}

// The Cookie header without the named cookies, so the render of this request
// reads as signed out, as the browser will after it. (Next folds the
// response's deletions into cookies() as empty values, so a reader may still
// see the names — every reader here checks `.get(name)?.value`.)
function withoutCookies(original: string, names: readonly string[]): string {
  return original
    .split(/;\s*/)
    .filter((part) => {
      const eq = part.indexOf("=");
      const name = eq === -1 ? part : part.slice(0, eq);
      return part !== "" && !names.includes(name);
    })
    .join("; ");
}

export async function proxy(req: NextRequest) {
  // --- 0. Resolve the locale. No side effects: this only decides which
  // locale the request addresses and what the path is inside it. The rewrite
  // that acts on it happens last, so the ORDER OF EFFECTS below is still
  // refresh-then-gate. Reversing those two logs out every user whose access
  // JWT has expired but whose refresh token is still good. ---
  const pathname = req.nextUrl.pathname;
  const localize = shouldLocalize(pathname);
  const { locale, path } = localize
    ? splitLocale(pathname)
    : { locale: DEFAULT_LOCALE as Locale, path: pathname };

  // Legacy ?lang= URLs move to the real locale tree, permanently.
  const legacyLang = localize ? req.nextUrl.searchParams.get("lang") : null;
  if (legacyLang && isLang(legacyLang)) {
    return redirectLegacyLangParam(req, path, localeForLang(legacyLang));
  }

  const session = req.cookies.get("session")?.value;
  const refreshToken = req.cookies.get("refreshToken")?.value;

  // A refused refresh (401: no session, ended, replayed) leaves the
  // browser's auth cookies dead; they are cleared below, where left in place
  // they were retried on every request for 30 days.
  let auth: AuthState = { session, setCookies: null, refused: false };

  // --- 1. Refresh step (all routes) ---
  if (needsRefresh(session) && refreshToken) {
    auth = afterRefresh(auth, await refreshWithGoApi(req));
  }

  // --- 2. Auth gate (gated routes), and the session check sign-in pages
  // need so that a device signed out elsewhere can reach the form ---
  const gated = localize && isGated(path, req.nextUrl.searchParams);
  const signIn = localize && isSignInPage(path);
  const secret = process.env.JWT_SECRET;
  if (gated && !secret) {
    // Misconfig: fail closed. (Sign-in pages fail open: the login form is
    // the only way out of a misconfigured deploy — see login/page.tsx.)
    return new NextResponse(
      "Server misconfiguration: JWT_SECRET missing",
      { status: 500 },
    );
  }

  if ((gated || signIn) && secret) {
    let decoded: SessionPayload | null = null;
    if (auth.session) {
      try {
        decoded = jwt.verify(auth.session, secret) as SessionPayload;
      } catch {
        decoded = null;
      }
    }

    if (gated && !decoded) {
      // Expired/tampered and not refreshable — clear and bounce so the
      // browser stops replaying the bad cookie.
      const res = redirectToLogin(req, path, locale);
      if (auth.refused) clearAuthCookies(res);
      else res.cookies.delete("session");
      return res;
    }

    // A token that names its session is asked about, unless it was minted
    // by the refresh above a moment ago or this is a prefetch. Tokens from
    // before access tokens named their session cannot be, and run out within
    // 15 minutes.
    //
    // go-api refusing the access token is not yet a sign-out: the refresh
    // token decides, exactly as the reader's own browser would (authFetch).
    // A session that has ended refuses both. An access token go-api merely
    // cannot verify — a JWT_SECRET rotation, the two services briefly
    // disagreeing mid-deploy — refreshes fine, and deleting a live 30-day
    // refresh cookie over it would sign every reader of a personal page out.
    if (decoded?.sid && !auth.setCookies && auth.session && !isPrefetch(req)) {
      if ((await accessVerdict(auth.session, req)) === "refused") {
        auth = afterRefresh(
          auth,
          refreshToken ? await refreshWithGoApi(req) : { kind: "refused" },
        );
        if (auth.refused && gated) {
          const res = redirectToLogin(req, path, locale);
          clearAuthCookies(res);
          return res;
        }
        // A sign-in page falls through: auth.refused strips the cookies
        // below, so the page sees no session and shows the form.
      }
    }

    if (gated && decoded && path.startsWith("/admin") && decoded.role !== "admin") {
      const res = new NextResponse("Forbidden", { status: 403 });
      // A refresh above rotated the token. Dropping the new cookies here left
      // the browser on the old one, which go-api reads as replay 30 seconds
      // later and ends the session.
      for (const c of auth.setCookies ?? []) res.headers.append("set-cookie", c);
      return res;
    }
  }

  // --- 3. Emit, rewriting into the router's locale segment.
  //
  // A REWRITE, never a redirect. Every indexed URL on this site is a bare
  // path; redirecting them under /zh-Hans/ would 301 the entire existing
  // index at once and hand Google a migration it did not ask for. It would
  // also break the Cloudflare cache rule, which matches on
  // starts_with(uri.path, "/anime/") and is not in this repository.
  //
  // The visitor keeps their URL. The router sees /[lang]/…, and Next keys
  // the ISR cache on the rewritten pathname — so /anime/21 and the
  // prerendered /zh-Hans/anime/21 are the same cache entry.
  //
  // Note what this does to an unknown first segment: splitLocale leaves it
  // in `path`, so /fr/anime/21 rewrites to /zh-Hans/fr/anime/21, which
  // matches no route and genuinely 404s. Same for /zh-Hans/anime/21 typed
  // directly — the default locale is not a public prefix, so it becomes
  // /zh-Hans/zh-Hans/anime/21. That is how a `[lang]` segment is stopped
  // from swallowing every junk URL into a soft 404, and it also makes the
  // double-prefix guard fall out for free rather than needing its own check.
  const reqHeaders = new Headers(req.headers);

  if (auth.refused) {
    reqHeaders.set(
      "cookie",
      withoutCookies(req.headers.get("cookie") ?? "", AUTH_COOKIES),
    );
  }

  if (auth.setCookies) {
    const updates: Record<string, string> = {};
    const newSession = valueFromSetCookies(auth.setCookies, "session");
    const newRefresh = valueFromSetCookies(auth.setCookies, "refreshToken");
    if (newSession) updates.session = newSession;
    if (newRefresh) updates.refreshToken = newRefresh;

    reqHeaders.set(
      "cookie",
      rebuildCookieHeader(req.headers.get("cookie") ?? "", updates),
    );
  }

  const target = localize ? routerPath(path, locale) : null;
  const res =
    target && target !== pathname
      ? NextResponse.rewrite(rewriteUrl(req, target), {
          request: { headers: reqHeaders },
        })
      : NextResponse.next({ request: { headers: reqHeaders } });

  if (auth.refused) clearAuthCookies(res);
  else if (auth.setCookies) {
    for (const c of auth.setCookies) res.headers.append("set-cookie", c);
  }
  return res;
}

/**
 * The rewrite target, built from the origin so no part of the incoming URL
 * comes along uninspected. The query string is copied deliberately —
 * /search?q=x has to stay /search?q=x for the page to see its params.
 */
function rewriteUrl(req: NextRequest, pathname: string): URL {
  const url = new URL(req.nextUrl.origin);
  url.pathname = pathname;
  url.search = req.nextUrl.search;
  return url;
}

function redirectToLogin(req: NextRequest, path: string, locale: Locale) {
  // Build /login from scratch so the source query string doesn't leak onto
  // the top-level /login URL; the original path+query rides in `from`.
  //
  // Both halves are localized. An English visitor bounced to a bare /login
  // would land in Simplified Chinese, and a `from` without the prefix would
  // then drop them back into Simplified after a successful sign-in — the
  // locale would be lost at exactly the moment the visitor is least able to
  // tell why.
  const url = new URL(req.nextUrl.origin);
  url.pathname = localizePath("/login", locale);
  url.searchParams.set("from", localizePath(path, locale) + req.nextUrl.search);
  return NextResponse.redirect(url);
}
