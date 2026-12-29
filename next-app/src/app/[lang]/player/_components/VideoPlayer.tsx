"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import Artplayer from "artplayer";
import type { Danmu } from "artplayer-plugin-danmuku";
import { applyHeatmapPath } from "@/lib/heatmapPath";
import { shiftVtt } from "@/lib/subtitles/vttShift";
import { createAssLayer } from "./jassubOverlay";
import { SubtitlePanel } from "./SubtitlePanel";
import type { UseSubtitleTracksResult } from "../_hooks/useSubtitleTracks";
import {
  MOBILE_BREAKPOINT_PX,
  getMobilePlayerDefaults,
} from "../_services/mobilePlayerPolicy";
import {
  canRenderAssWithoutTofu,
  containsCjk,
} from "../_services/assRenderPolicy";
import {
  DANMAKU_SPEED_STEPS,
  readDanmakuSpeed,
  writeDanmakuSpeed,
} from "@/lib/playerSettings";
import { useLang } from "@/lib/lang-client";
import type {
  WatchTick,
  WatchTickReason,
} from "../_hooks/watchProgressPolicy";

// Inline-style object — matches the SeriesCard pattern used elsewhere in
// the next-app port. Page chrome (background/colors) is owned by the
// shell; VideoPlayer just fills the dark <video> rectangle and overlays.
const s: Record<string, React.CSSProperties> = {
  wrapper: { width: "100%", position: "relative" },
  player: { width: "100%", aspectRatio: "16/9", background: "#000" },
};

const PROGRESS_TTL_MS = 30 * 24 * 60 * 60 * 1000; // 30 days
const SAVE_INTERVAL_MS = 5000;
const RESTORE_MIN_SECONDS = 5;
const RESTORE_TAIL_MARGIN = 10;

// Subtitle font size in px. The range the 字幕 panel's slider allows.
const SUBTITLE_SIZE_MIN = 14;
const SUBTITLE_SIZE_MAX = 48;
const SUBTITLE_SIZE_DEFAULT = 20;
const SUBTITLE_SIZE_KEY = "animego:subtitleFontSize";

// Distance from bottom of the video in px. Artplayer's progress bar + controls
// sit in the bottom ~50px, so the default lifts subtitles above them.
const SUBTITLE_OFFSET_MIN = 10;
const SUBTITLE_OFFSET_MAX = 200;
const SUBTITLE_OFFSET_KEY = "animego:subtitleOffset";

// Playback rate selector — selector mode renders a list, far better UX than slider for discrete steps.
const PLAYBACK_RATE_OPTIONS = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
const PLAYBACK_RATE_DEFAULT = 1.0;
const PLAYBACK_RATE_KEY = "animego:playbackRate";

// Danmaku visibility toggle — switch type, persisted across sessions.
const DANMAKU_VISIBLE_DEFAULT = true;
const DANMAKU_VISIBLE_KEY = "animego:danmakuVisible";

// ─── Video transfer correction ────────────────────────────────────────────
//
// Chrome composites <video> — and only <video> — through a transfer-function
// conversion that lifts the midtones. The picture arrives correct: reading the
// decoded frame back through `canvas.drawImage(video)` matches ffmpeg. It is
// the compositing step that shifts it, which is why this went unnoticed for so
// long — every way of inspecting the pixels from JS says they are fine.
//
// Measured against ffmpeg's decode with a 16-step greyscale wedge, on a file
// carrying no colour signalling at all (no `colr` atom, VUI unspecified —
// the normal shape of a Baha / ANi WEB-DL):
//
//     source   ffmpeg   Chrome        source   ffmpeg   Chrome
//        0        0        0            136      136      147
//       17       17       16            170      170      179
//       51       51       58            204      203      210
//      102      102      114            255      255      255
//
// Black and white are pinned, everything between is pushed up by as much as
// +12. That is exactly what "washed out / grey next to mpv" is: the ends are
// nailed down and the middle is flattened. mpv, IINA and VLC do not apply the
// conversion, so the same file looks more contrasty and more saturated there.
//
// TABLE, NOT GAMMA, AND MEASURED, NOT DERIVED. The analytic BT.709 → sRGB
// model predicts a large lift in the shadows that Chrome does not actually
// apply (it predicts 17 → 32; Chrome leaves it at 16). Fitting a single
// `type="gamma"` exponent to the midtones therefore over-darkens the bottom
// end — exponent 1.136 is the best power fit and it still crushed code 17
// down to 10. The table below is the inverse of the *measured* curve; put
// back through Chrome it returns the wedge to a mean absolute error of 0.31
// levels (vs 7.0 uncorrected, 1.44 for the best gamma) with the shadow step
// intact.
//
// `color-interpolation-filters="sRGB"` is load-bearing. The SVG default is
// linearRGB, which would apply the table in the wrong space and produce a
// different picture again.
//
// Scoped deliberately to the <video> element. The jassub subtitle canvas and
// the danmaku layer are drawn by us in sRGB and never went through Chrome's
// video path, so correcting them would introduce the very error this removes.
//
// Chrome-only by decision: Safari and Firefox handle the video transfer
// differently and were not measured, so this is not feature-detected. If the
// correction ever needs to be conditional, that is the assumption to revisit.
const VIDEO_TRANSFER_FILTER_ID = "animego-video-transfer";
const VIDEO_TRANSFER_TABLE =
  "0.0000 0.0664 0.1119 0.1640 0.2190 0.2727 0.3319 0.3910 0.4529 " +
  "0.5185 0.5819 0.6504 0.7177 0.7843 0.8540 0.9252 1.0000";

function clamp(n: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, n));
}

function readNumberPref(
  key: string,
  min: number,
  max: number,
  fallback: number,
): number {
  try {
    const stored = localStorage.getItem(key);
    if (stored === null) return fallback;
    const raw = Number(stored);
    if (!Number.isFinite(raw)) return fallback;
    return clamp(raw, min, max);
  } catch {
    return fallback;
  }
}

function writeNumberPref(key: string, value: number): void {
  try {
    localStorage.setItem(key, String(value));
  } catch {
    // storage full or disabled — ignore
  }
}

const readSubtitleSize = (): number =>
  readNumberPref(
    SUBTITLE_SIZE_KEY,
    SUBTITLE_SIZE_MIN,
    SUBTITLE_SIZE_MAX,
    SUBTITLE_SIZE_DEFAULT,
  );
const writeSubtitleSize = (v: number): void =>
  writeNumberPref(SUBTITLE_SIZE_KEY, v);
function isCompactWidth(): boolean {
  if (typeof window === "undefined") return false;
  return window.innerWidth <= MOBILE_BREAKPOINT_PX;
}

const readSubtitleOffset = (): number =>
  readNumberPref(
    SUBTITLE_OFFSET_KEY,
    SUBTITLE_OFFSET_MIN,
    SUBTITLE_OFFSET_MAX,
    getMobilePlayerDefaults(isCompactWidth()).subtitleOffsetPx,
  );
const writeSubtitleOffset = (v: number): void =>
  writeNumberPref(SUBTITLE_OFFSET_KEY, v);

function readPlaybackRate(): number {
  try {
    const raw = Number(localStorage.getItem(PLAYBACK_RATE_KEY));
    if (!Number.isFinite(raw) || raw === 0) return PLAYBACK_RATE_DEFAULT;
    // Snap to nearest known rate so an out-of-list value does not hang the UI.
    return PLAYBACK_RATE_OPTIONS.includes(raw) ? raw : PLAYBACK_RATE_DEFAULT;
  } catch {
    return PLAYBACK_RATE_DEFAULT;
  }
}

function writePlaybackRate(v: number): void {
  try {
    localStorage.setItem(PLAYBACK_RATE_KEY, String(v));
  } catch {
    // ignore
  }
}

function readDanmakuVisible(): boolean {
  try {
    const raw = localStorage.getItem(DANMAKU_VISIBLE_KEY);
    if (raw == null) return DANMAKU_VISIBLE_DEFAULT;
    return raw === "1";
  } catch {
    return DANMAKU_VISIBLE_DEFAULT;
  }
}

// Heatmap curve geometry. Plugin's hardcoded yMax=128 keeps peaks subtle, which
// is the look we want at this band size. HeatmapTuner can override via the
// 'animego.heatmapConfig' localStorage key.
const HEATMAP_DEFAULTS = {
  sampling: 7,
  smoothing: 0.35,
  flattening: 0.05,
  scale: 0.011,
  minHeight: 4,
};

function loadHeatmapConfig(): Record<string, number> | null {
  try {
    const raw = localStorage.getItem("animego.heatmapConfig");
    if (!raw) return null;
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" ? parsed : null;
  } catch {
    return null;
  }
}

function writeDanmakuVisible(v: boolean): void {
  try {
    localStorage.setItem(DANMAKU_VISIBLE_KEY, v ? "1" : "0");
  } catch {
    // ignore
  }
}

/** Show or hide artplayer's plaintext subtitle layer. */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
function setVttVisible(art: any, visible: boolean): void {
  try {
    if (art?.subtitle) art.subtitle.show = visible;
  } catch {
    // older artplayer versions may not expose the show setter — ignore
  }
}

function readProgress(key: string): number | null {
  try {
    const raw = localStorage.getItem(key);
    if (!raw) return null;
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed.t !== "number") return null;
    if (Date.now() - (parsed.savedAt || 0) > PROGRESS_TTL_MS) {
      localStorage.removeItem(key);
      return null;
    }
    return parsed.t;
  } catch {
    return null;
  }
}

function writeProgress(key: string, t: number): void {
  try {
    localStorage.setItem(key, JSON.stringify({ t, savedAt: Date.now() }));
  } catch {
    // storage full or disabled — ignore
  }
}

// Re-export the plugin's Danmu shape under our local name. The pipeline
// upstream (Subagent B's matching workers / useDanmaku hook) produces
// objects that conform to this shape — re-exporting keeps consumers
// importing from VideoPlayer instead of digging into the plugin's
// untyped surface.
export type DanmakuComment = Danmu;

/** Closed-captions glyph for the 字幕 control. */
const SUBTITLE_ICON =
  '<svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">' +
  '<rect x="3" y="5" width="18" height="14" rx="2.5"/>' +
  '<path d="M10.5 10.2a2.2 2.2 0 1 0 0 3.6M16.5 10.2a2.2 2.2 0 1 0 0 3.6" stroke-linecap="round"/></svg>';

const EMPTY_VTT = "WEBVTT\n\n";

export interface PlaybackErrorInfo {
  kind: "decode" | "unknown";
  code: number | undefined;
  message: string;
}

export interface VideoPlayerProps {
  videoUrl: string | null | undefined;
  danmakuList?: DanmakuComment[] | null;
  /**
   * The episode's subtitle tracks and the reader's choice among them
   * (usePlaybackSession → useSubtitleTracks). VideoPlayer shows the active
   * one — plaintext VTT always, libass on top when it is ASS — and renders
   * the 字幕 panel that changes it.
   */
  subtitles?: UseSubtitleTracksResult | null;
  onEnded?: () => void;
  onPlaybackError?: (info: PlaybackErrorInfo) => void;
  progressKey?: string | null;
  resumeAt?: number | null;
  onProgressTick?: (t: number) => void;
  /**
   * Raw playback state for the Dexie progress writer (library entry path).
   *
   * Deliberately unthrottled and deliberately dumber than `onProgressTick`:
   * this component is the only place `art.duration` and `art.playing` are
   * readable, and the consumer needs both to decide anything. Throttling,
   * completion and the write itself all live in `useWatchProgress` —
   * VideoPlayer just reports.
   */
  onWatchTick?: (tick: WatchTick) => void;
}

export function VideoPlayer({
  videoUrl,
  danmakuList,
  subtitles = null,
  onEnded,
  onPlaybackError,
  progressKey,
  resumeAt = null,
  onProgressTick,
  onWatchTick,
}: VideoPlayerProps) {
  const { t } = useLang();
  const containerRef = useRef<HTMLDivElement | null>(null);
  // artplayer & jassub instances are typed loosely — both libraries have
  // dynamic shapes the player code reads/writes directly. `any` is
  // intentional here (parity-port; reining in upstream types would mean
  // a refactor).
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const artRef = useRef<any>(null);
  // One libass layer per artplayer instance (see createAssLayer).
  const assLayerRef = useRef<ReturnType<typeof createAssLayer> | null>(null);
  // The blob url of the VTT artplayer is showing; revoked when replaced.
  const vttUrlRef = useRef<string | null>(null);
  // Flips to true once the async artplayer init completes. Effects that need
  // art.video (jassub mount, etc.) gate on this so they don't run before
  // artRef.current is populated.
  const [playerReady, setPlayerReady] = useState(false);
  // artplayer's own player element: the portal target for the 字幕 panel,
  // so the panel goes fullscreen with the video.
  const [playerEl, setPlayerEl] = useState<HTMLElement | null>(null);
  const [panelOpen, setPanelOpen] = useState(false);
  const [isCompactViewport, setIsCompactViewport] = useState<boolean>(isCompactWidth);
  const [isFullscreen, setIsFullscreen] = useState(false);
  useEffect(() => {
    const onResize = () => setIsCompactViewport(isCompactWidth());
    const onFsChange = () => setIsFullscreen(Boolean(document.fullscreenElement));
    window.addEventListener("resize", onResize);
    document.addEventListener("fullscreenchange", onFsChange);
    return () => {
      window.removeEventListener("resize", onResize);
      document.removeEventListener("fullscreenchange", onFsChange);
    };
  }, []);
  // Timing correction for the track on screen, in seconds (positive: later).
  // Belongs to the episode it was set on: the next file may be timed
  // correctly, and an offset carried over silently would mistime it. Kept
  // across track switches within the episode. Keyed by the video url rather
  // than reset in an effect, so the new episode never renders one frame with
  // the old offset.
  const [delayFor, setDelayFor] = useState<{ url: string | null | undefined; sec: number }>({
    url: videoUrl,
    sec: 0,
  });
  const subtitleDelay = delayFor.url === videoUrl ? delayFor.sec : 0;
  const setSubtitleDelay = useCallback(
    (sec: number) => setDelayFor({ url: videoUrl, sec }),
    [videoUrl],
  );
  const [subtitleSize, setSubtitleSize] = useState(readSubtitleSize);
  const [subtitlePosition, setSubtitlePosition] = useState(readSubtitleOffset);
  // True while libass is drawing the active track; the VTT layer hides then.
  const [assShowing, setAssShowing] = useState(false);
  const progressKeyRef = useRef(progressKey);
  const danmakuListRef = useRef(danmakuList);
  const subtitleSizeRef = useRef(subtitleSize);
  const subtitleOffsetRef = useRef(subtitlePosition);
  const playbackRateRef = useRef(readPlaybackRate());
  const danmakuVisibleRef = useRef(readDanmakuVisible());
  const danmakuSpeedRef = useRef(readDanmakuSpeed());
  // P2 in-memory resume — used only when progressKey is absent (unmatched files).
  const resumeAtRef = useRef(resumeAt);
  const onProgressTickRef = useRef(onProgressTick);
  const onWatchTickRef = useRef(onWatchTick);
  const onPlaybackErrorRef = useRef(onPlaybackError);

  // Keep refs in sync so async init / event handlers always see the latest values.
  useEffect(() => {
    progressKeyRef.current = progressKey;
  }, [progressKey]);
  useEffect(() => {
    danmakuListRef.current = danmakuList;
  }, [danmakuList]);
  useEffect(() => {
    resumeAtRef.current = resumeAt;
  }, [resumeAt]);
  useEffect(() => {
    onProgressTickRef.current = onProgressTick;
  }, [onProgressTick]);
  useEffect(() => {
    onWatchTickRef.current = onWatchTick;
  }, [onWatchTick]);
  useEffect(() => {
    onPlaybackErrorRef.current = onPlaybackError;
  }, [onPlaybackError]);

  useEffect(() => {
    if (!containerRef.current || !videoUrl) return;

    // Race guard: cleanup must not await but the artplayer init does. Without
    // this flag, a teardown that fires before the dynamic import resolves
    // would leak an Artplayer instance.
    let cancelled = false;
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    let art: any = null;
    // Assigned once the player exists; called from cleanup. The document /
    // window flush listeners are registered inside the async init, so the
    // synchronous teardown below needs a handle on them.
    let detachFlushListeners: (() => void) | null = null;

    const initialSize = subtitleSizeRef.current;
    const initialOffset = subtitleOffsetRef.current;
    const initialRate = playbackRateRef.current;
    const initialDanmakuVisible = danmakuVisibleRef.current;
    const initialDanmakuSpeed = danmakuSpeedRef.current;
    // The VTT plaintext layer is always wired as the resilient base layer;
    // the subtitle effects below give it a track once the player exists.
    // When libass draws on top, the VTT div is hidden so the two don't
    // double. If libass fails to load, VTT stays visible — the reader always
    // sees *something*.
    const subtitleConfig = {
      style: {
        color: "#fff",
        fontSize: `${initialSize}px`,
        bottom: `${initialOffset}px`,
      },
    };

    (async () => {
      // Dynamic import keeps artplayer-plugin-danmuku out of the entry chunk.
      // The plugin is only fetched the first time a player mounts.
      const { default: artplayerPluginDanmuku } = await import(
        "artplayer-plugin-danmuku"
      );
      if (cancelled) return;

      const mobileDefaults = getMobilePlayerDefaults(isCompactWidth());

      art = new Artplayer({
        container: containerRef.current!,
        url: videoUrl,
        autoSize: true,
        fullscreen: true,
        playsInline: true,
        fastForward: true,
        lock: true,
        autoplay: true,
        theme: "#0a84ff",
        volume: 0.8,
        // playbackRate option is a boolean flag in artplayer 5.x — it gates
        // the built-in rate controls. The actual rate is set on the instance
        // after construction (see below). Keeping our custom selector means
        // we don't need artplayer's default rate UI.
        playbackRate: false,
        subtitle: subtitleConfig,
        setting: true,
        settings: [
          {
            html: t("player.playbackSpeed"),
            tooltip: `${initialRate}x`,
            selector: PLAYBACK_RATE_OPTIONS.map((rate) => ({
              html: `${rate}x`,
              value: rate,
              default: rate === initialRate,
            })),
            // eslint-disable-next-line @typescript-eslint/no-explicit-any
            onSelect(item: any) {
              const v = Number(item.value);
              playbackRateRef.current = v;
              writePlaybackRate(v);
              art.playbackRate = v;
              return `${v}x`;
            },
          },
          {
            html: t("player.danmakuToggle"),
            tooltip: initialDanmakuVisible ? t("player.danmakuOn") : t("player.danmakuOff"),
            switch: initialDanmakuVisible,
            // eslint-disable-next-line @typescript-eslint/no-explicit-any
            onSwitch(item: any) {
              const next = !item.switch;
              danmakuVisibleRef.current = next;
              writeDanmakuVisible(next);
              const danmuku = art.plugins?.artplayerPluginDanmuku;
              if (next) danmuku?.show?.();
              else danmuku?.hide?.();
              return next;
            },
          },
        ],
        controls: [
          {
            name: "subtitle-panel",
            position: "right",
            index: 25,
            html: SUBTITLE_ICON,
            tooltip: t("player.subs.button"),
            click: () => setPanelOpen((open) => !open),
          },
        ],
        plugins: [
          artplayerPluginDanmuku({
            danmuku: danmakuList || [],
            // The plugin ships a five-stop ladder (10 / 7.5 / 5 / 2.5 / 1) with
            // only three of them labelled and 5 as the middle. Replaced with
            // three stops that all sit at the slow end, defaulting to the
            // slowest the plugin will render — the ladder, the ceiling that
            // caps it and the reasoning are in lib/playerSettings.ts.
            speed: initialDanmakuSpeed,
            SPEED: {
              min: 0,
              max: DANMAKU_SPEED_STEPS.length - 1,
              // Spread so the plugin cannot see our frozen array. It writes
              // `...this.option.SPEED` over its own defaults and reads `steps`
              // back out on every slider move.
              steps: DANMAKU_SPEED_STEPS.map((s) => ({ ...s })),
            },
            opacity: 0.8,
            fontSize: mobileDefaults.danmakuFontSize,
            antiOverlap: true,
            // maxLength caps simultaneously-rendered danmaku so 1k+ comment
            // streams do not stall the compositor.
            maxLength: 60,
            // Disable seek-time backfill: Artplayer's synchronousPlayback batches
            // queued comments on seek which jank-spikes when the queue is large.
            synchronousPlayback: false,
            emitter: false,
            heatmap: {
              ...HEATMAP_DEFAULTS,
              ...(loadHeatmapConfig() || {}),
              opacity: 0.4,
            },
          }),
        ],
      });

      // Apply initial danmaku visibility (plugin defaults to visible).
      if (!initialDanmakuVisible) {
        art.plugins?.artplayerPluginDanmuku?.hide?.();
      }

      // Remember where the user left the speed slider.
      //
      // The plugin owns that control — it is inside its own config panel, not
      // in artplayer's settings menu where the other preferences live — so
      // there is no onChange of ours to hang this on. `…:config` is the only
      // signal, and it fires for every config change the plugin makes,
      // including the comment list we hand it on each episode switch. Hence
      // the ref: it keeps the whole thing to one storage write per actual
      // change instead of one per episode, and `writeDanmakuSpeed` refuses
      // anything outside the ladder anyway.
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      art.on("artplayerPluginDanmuku:config", (opt: any) => {
        const next = opt?.speed;
        if (typeof next !== "number" || next === danmakuSpeedRef.current) return;
        danmakuSpeedRef.current = next;
        writeDanmakuSpeed(next);
      });

      // Chrome auto-exposes embedded MKV subtitle tracks as video.textTracks
      // and renders cue.text as plaintext — for ASS payloads it prints raw
      // block bytes ("x?341?6?..."). Force-disable so jassub (or our VTT
      // fallback) is the only renderer.
      //
      // BUT: artplayer adds its own <track> element for the VTT URL we feed
      // it. Disabling that track sets track.cues to null, and artplayer's
      // $newTrack.onload reads Array.from(track.cues) → TypeError. So we
      // must skip artplayer's <track>-backed tracks and only disable the
      // embedded-from-container ones.
      const disableNativeTextTracks = () => {
        const tracks = art.video?.textTracks;
        if (!tracks) return;
        const explicitTrackEls = art.video.querySelectorAll("track");
        const explicit = new Set();
        for (const node of explicitTrackEls) {
          if (node.track) explicit.add(node.track);
        }
        for (const t of tracks) {
          if (!explicit.has(t)) t.mode = "disabled";
        }
      };

      // Apply initial playback rate + disable native textTracks together so
      // a single 'video:loadedmetadata' listener owns both.
      art.on("video:loadedmetadata", () => {
        if (art.playbackRate !== initialRate) art.playbackRate = initialRate;
        disableNativeTextTracks();
        // Chrome populates textTracks lazily for MKV-embedded ASS — the
        // track often appears AFTER loadedmetadata, as the demuxer reaches
        // the subtitle stream. Listen for addtrack so we catch and disable
        // those too. Otherwise the late-arriving embedded track renders
        // raw block bytes as garbage plaintext.
        const tracks = art.video?.textTracks;
        if (tracks?.addEventListener) {
          tracks.addEventListener("addtrack", disableNativeTextTracks);
        }
      });

      // ─── Dexie watch-progress feed (library entry path) ───
      // Reports raw state; `useWatchProgress` owns the 30s throttle, the
      // completion rule and the write. Wrapped because a consumer throwing
      // inside an ArtPlayer callback would take the player's event loop with
      // it — and this is a progress bookkeeping feed, not playback.
      const emitWatchTick = (reason: WatchTickReason) => {
        const cb = onWatchTickRef.current;
        if (!cb || !art) return;
        try {
          cb({
            positionSec: art.currentTime,
            durationSec: art.duration,
            // The "is it actually playing" guard Animeko has: a paused player
            // sitting past the threshold must not mark the episode watched.
            isPlaying: Boolean(art.playing),
            reason,
          });
        } catch (err) {
          // eslint-disable-next-line no-console
          console.warn("[VideoPlayer] watch tick handler threw:", err);
        }
      };

      // The three forced flush points (§3.1.1). They are what makes a 30-second
      // throttle safe: the position lands the moment the user stops or leaves,
      // so the stored resume point is more accurate than a fixed interval, not
      // less.
      art.on("video:pause", () => emitWatchTick("pause"));
      art.on("video:ended", () => emitWatchTick("ended"));
      const onVisibilityChange = () => {
        // Only on the way out. `visible` fires on tab-return, where there is
        // nothing new to persist.
        if (document.visibilityState === "hidden") emitWatchTick("visibility");
      };
      const onBeforeUnload = () => emitWatchTick("unload");
      document.addEventListener("visibilitychange", onVisibilityChange);
      window.addEventListener("beforeunload", onBeforeUnload);
      detachFlushListeners = () => {
        document.removeEventListener("visibilitychange", onVisibilityChange);
        window.removeEventListener("beforeunload", onBeforeUnload);
        // Episode switch / unmount is itself a flush point.
        emitWatchTick("teardown");
      };

      if (onEnded) art.on("video:ended", onEnded);

      // Surface MediaElement errors with structured detail + stop the retry
      // storm. Two failure modes look similar in the raw console but mean
      // different things:
      //   code=3 PIPELINE_ERROR_DECODE / DEMUXER_ERROR_*
      //     → codec or stream Chrome refuses (e.g. HE-AAC in MKV from ViuTV WEB-DL
      //       where the first audio packet is rejected). File is fine on disk;
      //       remuxing or transcoding is the user's path. Tell them.
      //   code=4 networkState=3 readyState=0 + ERR_FILE_NOT_FOUND on the blob
      //     → either FSA handle went stale, OR Chrome released its blob
      //       handle after a prior fatal pipeline error and artplayer is
      //       retrying into the void. Either way, retrying is useless;
      //       removeAttribute('src') + load() halts the storm.
      // erroredOnce gate prevents the first decode failure from spawning 10x
      // duplicate toasts as artplayer auto-retries.
      let erroredOnce = false;
      art.on("video:error", () => {
        const v = art.video;
        if (!v) return;
        const code = v.error?.code;
        const message = v.error?.message || "(none)";
        if (erroredOnce) {
          // Suppress cascade: after the first fatal error Chrome keeps
          // emitting `error` events as queued range requests reject. We've
          // already surfaced the real reason to the user; quiet the console.
          return;
        }
        erroredOnce = true;
        // eslint-disable-next-line no-console
        console.warn(
          "[VideoPlayer] <video> error",
          "code=",
          code,
          "message=",
          message,
          "networkState=",
          v.networkState,
          "readyState=",
          v.readyState,
          "src=",
          v.currentSrc?.slice(0, 80),
        );
        // Halt artplayer's implicit retry loop. Two-step:
        //   1. Drop the artplayer-managed url so it stops re-applying it to
        //      the <video> after we strip the attribute.
        //   2. removeAttribute + load() to abort in-flight range requests.
        try {
          if (art.option) art.option.url = "";
          v.pause();
          v.removeAttribute("src");
          v.load();
        } catch {
          /* element may already be torn down */
        }
        const isDecode =
          code === 3 || /PIPELINE_ERROR_DECODE|DEMUXER_ERROR/i.test(message);
        // Hand the categorized failure up to the page so it can toast with
        // i18n + the existing react-hot-toast UX, rather than relying on
        // artplayer's in-player notice (gets clobbered by danmaku layer).
        const cb = onPlaybackErrorRef.current;
        if (cb)
          cb({ kind: isDecode ? "decode" : "unknown", code, message });
      });

      // Progress memory: restore on canplay, throttle-save on timeupdate
      let restored = false;
      let lastSaveAt = 0;
      art.on("video:canplay", () => {
        if (restored) return;
        restored = true;
        const key = progressKeyRef.current;
        // localStorage path (matched files) takes precedence — richer signal,
        // survives reload. Fall back to in-memory resumeAt only when no key.
        if (key) {
          const saved = readProgress(key);
          if (
            saved != null &&
            saved > RESTORE_MIN_SECONDS &&
            saved < art.duration - RESTORE_TAIL_MARGIN
          ) {
            art.currentTime = saved;
          }
          return;
        }
        const ra = resumeAtRef.current;
        if (
          typeof ra === "number" &&
          ra > RESTORE_MIN_SECONDS &&
          ra < art.duration - RESTORE_TAIL_MARGIN
        ) {
          art.currentTime = ra;
        }
      });
      art.on("video:timeupdate", () => {
        // Before the 5-second gate below: the Dexie path runs its own (much
        // longer) throttle, but it also has to notice the completion threshold
        // being crossed, and that check has to see every tick.
        emitWatchTick("timeupdate");

        const now = Date.now();
        if (now - lastSaveAt < SAVE_INTERVAL_MS) return;
        lastSaveAt = now;
        const key = progressKeyRef.current;
        if (key && art.currentTime > RESTORE_MIN_SECONDS)
          writeProgress(key, art.currentTime);
        // P2: also notify the hook so unmatched files can resume across episode switches.
        const tick = onProgressTickRef.current;
        if (tick && art.currentTime > RESTORE_MIN_SECONDS)
          tick(art.currentTime);
      });

      // Heatmap is always visible (design tuning) — set the attribute so the
      // CSS [data-heatmap-always="1"] rule keeps opacity:1 regardless of hover.
      const playerEl = art.template?.$player;
      if (playerEl) playerEl.setAttribute("data-heatmap-always", "1");

      // Per-episode dynamic yMax override. Plugin's hardcoded yMax=128 squashes
      // peaks to ~8% of band height (max bucket count is typically ~10), so
      // most of the band is empty above the curve. applyHeatmapPath rescales
      // yMax to the actual max so peaks fill the band. setTimeout 0 lets
      // plugin innerHTML resolve before we read svg.viewBox.
      const heatmapOpts = {
        ...HEATMAP_DEFAULTS,
        ...(loadHeatmapConfig() || {}),
      };
      const scheduleHeatmapPathOverride = () => {
        setTimeout(() => applyHeatmapPath(art, heatmapOpts), 0);
      };
      art.on("ready", scheduleHeatmapPathOverride);
      art.on("resize", scheduleHeatmapPathOverride);
      art.on("artplayerPluginDanmuku:loaded", scheduleHeatmapPathOverride);
      art.on("artplayerPluginDanmuku:points", scheduleHeatmapPathOverride);
      art.on("fullscreen", (state: boolean) => setIsFullscreen(Boolean(state)));

      if (cancelled) {
        art.destroy(false);
        return;
      }
      artRef.current = art;
      assLayerRef.current = createAssLayer(art.video, {
        onShowing: (showing: boolean) => setAssShowing(showing),
      });
      setPlayerEl(art.template?.$player ?? null);
      setPlayerReady(true);

      // Expose for HeatmapTuner — dev-only, gated. Next 16 doesn't have
      // import.meta.env.DEV; use process.env.NODE_ENV which webpack inlines
      // at build time.
      if (
        process.env.NODE_ENV !== "production" ||
        (typeof localStorage !== "undefined" &&
          localStorage.getItem("animego.heatmapTuner") === "1")
      ) {
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        (window as any).__artInstance = art;
      }

      // The [danmakuList] effect below fires synchronously on render, before
      // this async init resolves — at that point artRef.current is still null
      // so its config/load calls are no-ops. Replay the current list now.
      const danmuku = art.plugins?.artplayerPluginDanmuku;
      danmuku?.config?.({ danmuku: danmakuListRef.current || [] });
      danmuku?.load?.();
    })();

    return () => {
      cancelled = true;
      // Runs before destroy() so the final `teardown` tick still reads a live
      // currentTime / duration off the instance.
      detachFlushListeners?.();
      detachFlushListeners = null;
      const inst = artRef.current || art;
      // Tear down libass before artplayer so its ResizeObserver / RVFC
      // hooks don't fire against a destroyed video element.
      assLayerRef.current?.destroy();
      assLayerRef.current = null;
      setAssShowing(false);
      if (!inst) return;
      // Save final position before teardown (episode switch or unmount)
      const key = progressKeyRef.current;
      if (
        key &&
        inst.currentTime > RESTORE_MIN_SECONDS &&
        inst.currentTime < inst.duration - RESTORE_TAIL_MARGIN
      ) {
        writeProgress(key, inst.currentTime);
      }
      // P2: also flush in-memory tick so the next play() can resume.
      const tick = onProgressTickRef.current;
      if (
        tick &&
        inst.currentTime > RESTORE_MIN_SECONDS &&
        inst.currentTime < inst.duration - RESTORE_TAIL_MARGIN
      ) {
        tick(inst.currentTime);
      }
      inst.destroy(false);
      artRef.current = null;
      setPlayerReady(false);
      setPlayerEl(null);
      if (vttUrlRef.current) {
        URL.revokeObjectURL(vttUrlRef.current);
        vttUrlRef.current = null;
      }
      if (
        typeof window !== "undefined" &&
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        (window as any).__artInstance === inst
      ) {
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        (window as any).__artInstance = null;
      }
    };
  }, [videoUrl]); // eslint-disable-line react-hooks/exhaustive-deps

  const active = subtitles?.active ?? null;
  const activeVtt = active?.supported ? active.vtt : null;
  const activeAss = active?.supported && active.format === "ass" ? active.assContent : null;
  const subtitleFonts = subtitles?.state.fonts;

  // The plaintext layer: the active track's VTT, moved by the reader's
  // timing correction, as a blob artplayer can load. Re-made when either
  // changes; the url it replaces is revoked once the switch has happened.
  //
  // `playerReady` is in the deps because `artRef.current` is a ref, and a ref
  // going from null to an instance does NOT re-run an effect. Subtitles
  // resolve asynchronously (a sidecar read, an MKV scan), so the track can
  // land before the player exists; without the flag it would never be shown.
  useEffect(() => {
    const art = artRef.current;
    if (!art || !playerReady) return;
    const text = activeVtt ? shiftVtt(activeVtt, subtitleDelay) : EMPTY_VTT;
    const url = URL.createObjectURL(new Blob([text], { type: "text/vtt" }));
    const previous = vttUrlRef.current;
    vttUrlRef.current = url;
    Promise.resolve(
      art.subtitle.switch(url, {
        type: "vtt",
        encoding: "utf-8",
        style: {
          color: "#fff",
          fontSize: `${subtitleSizeRef.current}px`,
          bottom: `${subtitleOffsetRef.current}px`,
        },
      }),
    )
      .catch(() => {})
      .finally(() => {
        if (previous) URL.revokeObjectURL(previous);
      });
  }, [activeVtt, subtitleDelay, playerReady]);

  // Plaintext shows when there is a track and libass is not drawing it.
  useEffect(() => {
    if (!playerReady) return;
    setVttVisible(artRef.current, Boolean(activeVtt) && !assShowing);
  }, [activeVtt, assShowing, playerReady]);

  // The libass layer: same instance for the life of this artplayer, track,
  // fonts and timing changed in place (createAssLayer).
  const hasLocalFontsApi =
    typeof window !== "undefined" &&
    typeof (window as unknown as { queryLocalFonts?: unknown }).queryLocalFonts ===
      "function";
  const allowAss =
    Boolean(activeAss) &&
    canRenderAssWithoutTofu({
      hasLocalFontsApi,
      embeddedFontCount: subtitleFonts?.length ?? 0,
      hasCjkContent: activeAss ? containsCjk(activeAss) : false,
    });

  useEffect(() => {
    if (!playerReady) return;
    assLayerRef.current?.setContent(allowAss ? activeAss : null);
  }, [allowAss, activeAss, playerReady]);

  useEffect(() => {
    if (!playerReady) return;
    assLayerRef.current?.setFonts(subtitleFonts ?? []);
  }, [subtitleFonts, playerReady]);

  useEffect(() => {
    if (!playerReady) return;
    assLayerRef.current?.setDelay(subtitleDelay);
  }, [subtitleDelay, playerReady]);

  const handleSizeChange = useCallback((px: number) => {
    subtitleSizeRef.current = px;
    writeSubtitleSize(px);
    setSubtitleSize(px);
    artRef.current?.subtitle?.style({ fontSize: `${px}px` });
  }, []);

  const handlePositionChange = useCallback((px: number) => {
    subtitleOffsetRef.current = px;
    writeSubtitleOffset(px);
    setSubtitlePosition(px);
    artRef.current?.subtitle?.style({ bottom: `${px}px` });
  }, []);

  const closePanel = useCallback(() => setPanelOpen(false), []);

  // The control reads as "on" while a track is showing.
  useEffect(() => {
    const el = playerEl?.querySelector(".art-control-subtitle-panel") as HTMLElement | null;
    if (!el) return;
    el.style.color = subtitles?.state.activeId ? "oklch(78% 0.15 200)" : "";
  }, [playerEl, subtitles?.state.activeId]);

  useEffect(() => {
    const danmuku = artRef.current?.plugins?.artplayerPluginDanmuku;
    if (!danmuku) return;
    // load(list) skips the reset branch (plugin only clears when called with no args).
    // config + load() ensures old danmaku are cleared before the new list is queued.
    danmuku.config({ danmuku: danmakuList || [] });
    danmuku.load();
  }, [danmakuList]);

  return (
    <div style={s.wrapper}>
      {/* Transfer correction applied to art.video by the `.art-video-player
          video` rule in globals.css. It lives here, in the only component that
          constructs an Artplayer, so the definition and its one consumer mount
          and unmount together — a `filter: url(#id)` whose target is missing
          renders the element uncorrected rather than failing loudly, so the
          two must not be able to drift apart. `videoTransferFilter.test.ts`
          pins the id and the table against globals.css. */}
      <svg
        aria-hidden="true"
        focusable="false"
        width="0"
        height="0"
        style={{ position: "absolute" }}
      >
        <filter
          id={VIDEO_TRANSFER_FILTER_ID}
          colorInterpolationFilters="sRGB"
        >
          <feComponentTransfer>
            <feFuncR type="table" tableValues={VIDEO_TRANSFER_TABLE} />
            <feFuncG type="table" tableValues={VIDEO_TRANSFER_TABLE} />
            <feFuncB type="table" tableValues={VIDEO_TRANSFER_TABLE} />
          </feComponentTransfer>
        </filter>
      </svg>
      <div ref={containerRef} style={s.player} />
      {playerEl &&
        subtitles &&
        createPortal(
          <SubtitlePanel
            open={panelOpen}
            onClose={closePanel}
            state={subtitles.state}
            onSelect={subtitles.select}
            onLoadFile={subtitles.addFile}
            delay={subtitleDelay}
            onDelayChange={setSubtitleDelay}
            size={subtitleSize}
            onSizeChange={handleSizeChange}
            position={subtitlePosition}
            onPositionChange={handlePositionChange}
            variant={isCompactViewport && !isFullscreen ? "sheet" : "popover"}
            isStyledActive={assShowing}
          />,
          isCompactViewport && !isFullscreen ? document.body : playerEl,
        )}
    </div>
  );
}

export default VideoPlayer;
