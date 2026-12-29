import { describe, expect, test } from "bun:test";
import { canRenderAssWithoutTofu, containsCjk } from "./assRenderPolicy";

describe("assRenderPolicy", () => {
  describe("containsCjk", () => {
    test("returns false for empty or Latin-only text", () => {
      expect(containsCjk("")).toBe(false);
      expect(containsCjk("Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Hello world!")).toBe(false);
      expect(containsCjk("123456 !@#$%")).toBe(false);
    });

    test("detects Hanzi/Kanji, Hiragana, Katakana, and Hangul", () => {
      expect(containsCjk("葬送的芙莉莲")).toBe(true);
      expect(containsCjk("おはようございます")).toBe(true);
      expect(containsCjk("フリーレン")).toBe(true);
      expect(containsCjk("안녕하세요")).toBe(true);
    });
  });

  describe("canRenderAssWithoutTofu", () => {
    test("allows ASS on desktop with queryLocalFonts API", () => {
      expect(
        canRenderAssWithoutTofu({
          hasLocalFontsApi: true,
          embeddedFontCount: 0,
          hasCjkContent: true,
        }),
      ).toBe(true);
    });

    test("allows ASS on Android when MKV embedded fonts are present", () => {
      expect(
        canRenderAssWithoutTofu({
          hasLocalFontsApi: false,
          embeddedFontCount: 2,
          hasCjkContent: true,
        }),
      ).toBe(true);
    });

    test("allows Latin-only ASS on Android without embedded fonts", () => {
      expect(
        canRenderAssWithoutTofu({
          hasLocalFontsApi: false,
          embeddedFontCount: 0,
          hasCjkContent: false,
        }),
      ).toBe(true);
    });

    test("falls back from ASS when no local fonts API, no embedded fonts, and CJK content exists", () => {
      expect(
        canRenderAssWithoutTofu({
          hasLocalFontsApi: false,
          embeddedFontCount: 0,
          hasCjkContent: true,
        }),
      ).toBe(false);
    });
  });
});
