"use client";

import { useEffect, useState } from "react";
import Link from "@/components/ui/LocaleLink";
import { type Lang } from "@/lib/i18n/lang";
import { DEFAULT_AVATAR_IMAGE } from "@/lib/cardDefaults";
import { isMaskedUsername } from "@/lib/publicUsername";
import FallbackImg from "@/components/ui/FallbackImg";
import type { WatchersResponse } from "@/lib/types";

interface WatchersAvatarListProps {
  anilistId: number;
  lang: Lang;
  labels: { watchers: string; watchersMore: string; maskedUser: string };
}

// The "+N more" tail after the avatar row. Chinese uses full-width brackets
// and its own counter word and needs no leading space; English needs the
// leading space and the trailing word. Different punctuation, different
// spacing — a Record of functions, not one template with a hole in it.
const OVERFLOW_SUFFIX: Record<Lang, (moreLabel: string, more: number) => string> = {
  zh: (moreLabel, more) => `（${moreLabel} ${more} 人）`,
  en: (moreLabel, more) => ` (${moreLabel}${more} more)`,
  "zh-Hant": (moreLabel, more) => `（${moreLabel} ${more} 人）`,
};

const AVATAR_LIMIT = 8;
const COLORS = [
  "#0a84ff",
  "#5ac8fa",
  "#30d158",
  "#ff9f0a",
  "#ff453a",
  "#bf5af2",
];

function avatarColor(username: string): string {
  return COLORS[username.charCodeAt(0) % COLORS.length];
}

const rowStyle = {
  display: "flex",
  alignItems: "center",
  gap: 8,
  marginTop: 10,
  marginBottom: 8,
} as const;

const avatarsStyle = {
  display: "flex",
} as const;

const avatarStyle = {
  width: 28,
  height: 28,
  borderRadius: "50%",
  border: "2px solid #000000",
  display: "flex",
  alignItems: "center",
  justifyContent: "center",
  fontSize: 11,
  fontWeight: 700,
  color: "#fff",
  textTransform: "uppercase" as const,
  flexShrink: 0,
  textDecoration: "none",
} as const;

const counterStyle = {
  fontSize: 12,
  color: "rgba(235,235,245,0.60)",
} as const;

const moreStyle = {
  color: "#0a84ff",
  marginLeft: 4,
} as const;

export default function WatchersAvatarList({
  anilistId,
  lang,
  labels,
}: WatchersAvatarListProps) {
  const [result, setResult] = useState<{ anilistId: number; response: WatchersResponse }>();

  useEffect(() => {
    const request = new AbortController();

    async function loadWatchers() {
      try {
        const response = await fetch(`/api/anime/${anilistId}/watchers?limit=${AVATAR_LIMIT}`, {
          cache: "no-store",
          credentials: "omit",
          signal: request.signal,
        });
        if (!response.ok) {
          if (!request.signal.aborted) setResult(undefined);
          return;
        }
        const data: WatchersResponse = await response.json();
        if (!request.signal.aborted) setResult({ anilistId, response: data });
      } catch {
        if (!request.signal.aborted) setResult(undefined);
      }
    }

    void loadWatchers();
    return () => request.abort();
  }, [anilistId]);

  const response = result?.anilistId === anilistId ? result.response : undefined;
  if (!response || !Array.isArray(response.data) || !response.data.length || response.total <= 0) {
    return null;
  }

  const { data: watchers, total } = response;
  const more = Math.max(0, total - watchers.length);

  return (
    <div style={rowStyle}>
      <div style={avatarsStyle}>
        {watchers.map((w, i) => {
          const overlap = i < watchers.length - 1 ? { marginRight: -8 } : {};
          const stack = { zIndex: watchers.length - i };
          const masked = isMaskedUsername(w.username);
          // The handle still identifies the row and still routes, so it stays
          // the visible label; the hover text is what explains it.
          const hoverText = masked ? `${w.username} — ${labels.maskedUser}` : w.username;
          return (
            <Link
              key={w.username}
              href={`/u/${encodeURIComponent(w.username)}`}
              title={hoverText}
              aria-label={hoverText}
              prefetch={false}
              style={{
                ...avatarStyle,
                ...overlap,
                ...stack,
                background: avatarColor(w.username),
                position: "relative",
                overflow: "hidden",
              }}
            >
              <FallbackImg
                src={w.avatarUrl ?? w.backdropCoverUrl ?? DEFAULT_AVATAR_IMAGE}
                fallback={DEFAULT_AVATAR_IMAGE}
                alt={w.username}
                style={{ width: "100%", height: "100%", objectFit: "cover" }}
              />
            </Link>
          );
        })}
      </div>
      <span style={counterStyle}>
        {`${total} ${labels.watchers}`}
        {more > 0 && (
          <span style={moreStyle}>
            {OVERFLOW_SUFFIX[lang](labels.watchersMore, more)}
          </span>
        )}
      </span>
    </div>
  );
}
