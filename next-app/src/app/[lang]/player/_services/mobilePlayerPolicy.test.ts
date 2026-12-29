import { describe, expect, test } from "bun:test";
import {
  DESKTOP_DANMAKU_FONT_SIZE,
  DESKTOP_SUBTITLE_OFFSET_PX,
  MOBILE_BREAKPOINT_PX,
  MOBILE_DANMAKU_FONT_SIZE,
  MOBILE_SUBTITLE_OFFSET_PX,
  getMobilePlayerDefaults,
  shouldBlockMobilePlayer,
} from "./mobilePlayerPolicy";

describe("mobilePlayerPolicy", () => {
  test("exports expected breakpoint and default constants", () => {
    expect(MOBILE_BREAKPOINT_PX).toBe(640);
    expect(DESKTOP_DANMAKU_FONT_SIZE).toBe(24);
    expect(MOBILE_DANMAKU_FONT_SIZE).toBe(16);
    expect(DESKTOP_SUBTITLE_OFFSET_PX).toBe(60);
    expect(MOBILE_SUBTITLE_OFFSET_PX).toBe(24);
  });

  test("blocks mobile player only when viewport is mobile, no library series, and FSA unsupported", () => {
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: false,
        hasLibrarySeries: false,
        isFsaSupported: false,
      }),
    ).toBe(false);
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: false,
        hasLibrarySeries: true,
        isFsaSupported: false,
      }),
    ).toBe(false);
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: false,
        hasLibrarySeries: false,
        isFsaSupported: true,
      }),
    ).toBe(false);
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: false,
        hasLibrarySeries: true,
        isFsaSupported: true,
      }),
    ).toBe(false);

    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: true,
        hasLibrarySeries: true,
        isFsaSupported: false,
      }),
    ).toBe(false);
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: true,
        hasLibrarySeries: false,
        isFsaSupported: true,
      }),
    ).toBe(false);
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: true,
        hasLibrarySeries: true,
        isFsaSupported: true,
      }),
    ).toBe(false);
    expect(
      shouldBlockMobilePlayer({
        isMobileViewport: true,
        hasLibrarySeries: false,
        isFsaSupported: false,
      }),
    ).toBe(true);
  });

  test("returns compact defaults on mobile and standard defaults on desktop", () => {
    expect(getMobilePlayerDefaults(true)).toEqual({
      danmakuFontSize: MOBILE_DANMAKU_FONT_SIZE,
      subtitleOffsetPx: MOBILE_SUBTITLE_OFFSET_PX,
    });
    expect(getMobilePlayerDefaults(false)).toEqual({
      danmakuFontSize: DESKTOP_DANMAKU_FONT_SIZE,
      subtitleOffsetPx: DESKTOP_SUBTITLE_OFFSET_PX,
    });
  });
});
