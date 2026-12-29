const CJK_REGEX =
  /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/;

export interface AssRenderPolicyInput {
  hasLocalFontsApi: boolean;
  embeddedFontCount: number;
  hasCjkContent: boolean;
}

export function containsCjk(text: string): boolean {
  if (!text) return false;
  return CJK_REGEX.test(text);
}

/**
 * Determines whether libass (jassub) can render an ASS track without turning
 * CJK glyphs into missing-glyph tofu boxes.
 */
export function canRenderAssWithoutTofu({
  hasLocalFontsApi,
  embeddedFontCount,
  hasCjkContent,
}: AssRenderPolicyInput): boolean {
  if (hasLocalFontsApi) return true;
  if (embeddedFontCount > 0) return true;
  if (!hasCjkContent) return true;
  return false;
}
