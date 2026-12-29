export const MOBILE_BREAKPOINT_PX = 640;

export const DESKTOP_DANMAKU_FONT_SIZE = 24;
export const MOBILE_DANMAKU_FONT_SIZE = 16;

export const DESKTOP_SUBTITLE_OFFSET_PX = 60;
export const MOBILE_SUBTITLE_OFFSET_PX = 24;

export interface MobilePlayerGateInput {
  isMobileViewport: boolean;
  hasLibrarySeries: boolean;
  isFsaSupported: boolean;
}

export interface MobilePlayerDefaults {
  danmakuFontSize: number;
  subtitleOffsetPx: number;
}

/**
 * Blocks bare mobile /player only when the viewport is narrow, no matched
 * library series is being opened, and the browser lacks showDirectoryPicker.
 */
export function shouldBlockMobilePlayer({
  isMobileViewport,
  hasLibrarySeries,
  isFsaSupported,
}: MobilePlayerGateInput): boolean {
  if (!isMobileViewport) return false;
  if (hasLibrarySeries) return false;
  if (isFsaSupported) return false;
  return true;
}

export function getMobilePlayerDefaults(
  isCompactViewport: boolean,
): MobilePlayerDefaults {
  if (isCompactViewport) {
    return {
      danmakuFontSize: MOBILE_DANMAKU_FONT_SIZE,
      subtitleOffsetPx: MOBILE_SUBTITLE_OFFSET_PX,
    };
  }
  return {
    danmakuFontSize: DESKTOP_DANMAKU_FONT_SIZE,
    subtitleOffsetPx: DESKTOP_SUBTITLE_OFFSET_PX,
  };
}
