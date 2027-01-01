import { Configuration, ConfigurationConstant, common } from '@kit.AbilityKit'

/**
 * ThemePalette — runtime theme color system.
 *
 * All color tokens are stored as hex strings in AppStorage, keyed by
 * 'themeXxx'.  Components bind via @StorageLink('themeXxx') and use
 * the value directly — no $r() resource lookup needed.
 *
 * ── Background Level Convention ──────────────────────────
 *
 * Every scheme follows this surface hierarchy:
 *
 *   Light                          Dark
 *   ─────                          ─────
 *   L0  page       lightest        L0  page       darkest
 *   L1  panel                     L1  panel
 *   L2  card                      L2  card
 *   L3  dialog                    L3  dialog
 *   L4  input                     L4  input
 *   Hover  row hover              Hover  row hover
 *   Sel   row selected            Sel   row selected
 *   Div   divider                 Div   divider
 *
 * ── Semantic Color Convention ─────────────────────────────
 *
 * error / warning / success colors are SHARED across all schemes
 * (semantic, not brand).  Only brand/accent colors vary per scheme.
 */

// ─── Token Registry ────────────────────────────────────────────────────────

/** Color token keys — one AppStorage key per token. */
export const THEME_TOKENS: string[] = [
  'themeStartWindowBackground',
  'themePageBackground',
  'themeComponentBackground',
  'themeDialogBackground',
  'themeInputBackground',
  'themeButtonSecondaryBg',
  'themeAccentBackground',
  'themeAccentBackgroundLight',
  'themeWarningBackground',
  'themeErrorBackground',
  'themeDividerColor',
  'themeFontPrimary',
  'themeFontSecondary',
  'themeFontTertiary',
  'themeFontDisabled',
  'themeFontAccent',
  'themeFontError',
  'themeFontWarning',
  'themeFontSuccess',
  'themeBrandPrimary',
  'themeBrandFill',
  'themeBrandPrimaryDisabled',
  'themeIconSecondary',
  'themeHoverOverlay',
  'themeSidebarBackground',
  'themeRowHover',
  'themeRowSelected',
  'themeCardBackground',
  'themeFontOnBrand',
  'themeTransparent',
  'themeShadowColor',
  'themeShadowLight',
  'themeShadowMedium',
  'themeBrandShadow',
]

/** Light + dark pair for one color scheme. */
interface ColorSchemePair {
  light: Record<string, string>
  dark: Record<string, string>
}

// ─── Scheme A: Academic Blue (学术蓝) ──────────────────────────────────────

const SCHEME_A_LIGHT: Record<string, string> = {
  'themeStartWindowBackground': '#F6F7F9',
  'themePageBackground': '#F6F7F9',
  'themeComponentBackground': '#FFFFFF',
  'themeDialogBackground': '#FFFFFF',
  'themeInputBackground': '#F2F4F7',
  'themeButtonSecondaryBg': '#EEF1F5',
  'themeAccentBackground': '#EAF2FF',
  'themeAccentBackgroundLight': '#F3F7FF',
  'themeWarningBackground': '#FFF7E6',
  'themeErrorBackground': '#FCE8E6',
  'themeDividerColor': '#E2E6EC',
  'themeFontPrimary': '#172033',
  'themeFontSecondary': '#5C6675',
  'themeFontTertiary': '#7A8493',
  'themeFontDisabled': '#8A8A8A',
  'themeFontAccent': '#0A59F7',
  'themeFontError': '#C62828',
  'themeFontWarning': '#9A6700',
  'themeFontSuccess': '#237B3A',
  'themeBrandPrimary': '#0A59F7',
  'themeBrandFill': '#0A59F7',
  'themeBrandPrimaryDisabled': '#660A59F7',
  'themeIconSecondary': '#5C6675',
  'themeHoverOverlay': '#0D000000',
  'themeSidebarBackground': '#FFFFFF',
  'themeRowHover': '#F3F6FA',
  'themeRowSelected': '#E7F0FF',
  'themeCardBackground': '#F8F9FB',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#33000000',
  'themeShadowLight': '#1A000000',
  'themeShadowMedium': '#26000000',
  'themeBrandShadow': '#330A59F7',
}

const SCHEME_A_DARK: Record<string, string> = {
  'themeStartWindowBackground': '#141619',
  'themePageBackground': '#141619',
  'themeComponentBackground': '#1B1E23',
  'themeDialogBackground': '#22262C',
  'themeInputBackground': '#292E36',
  'themeButtonSecondaryBg': '#303640',
  'themeAccentBackground': '#112B4D',
  'themeAccentBackgroundLight': '#0E223D',
  'themeWarningBackground': '#332B1A',
  'themeErrorBackground': '#3D1A1A',
  'themeDividerColor': '#343A43',
  'themeFontPrimary': '#E8ECF2',
  'themeFontSecondary': '#AAB2BE',
  'themeFontTertiary': '#7F8998',
  'themeFontDisabled': '#666666',
  'themeFontAccent': '#7CB8FF',
  'themeFontError': '#EF5350',
  'themeFontWarning': '#FFB74D',
  'themeFontSuccess': '#66BB6A',
  'themeBrandPrimary': '#7CB8FF',
  'themeBrandFill': '#2876C7',
  'themeBrandPrimaryDisabled': '#667CB8FF',
  'themeIconSecondary': '#AAB2BE',
  'themeHoverOverlay': '#0DFFFFFF',
  'themeSidebarBackground': '#1B1E23',
  'themeRowHover': '#272C33',
  'themeRowSelected': '#112B4D',
  'themeCardBackground': '#20242A',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#4D000000',
  'themeShadowLight': '#33000000',
  'themeShadowMedium': '#40000000',
  'themeBrandShadow': '#337CB8FF',
}

// ─── Scheme B: Teal (青绿) ─────────────────────────────────────────────────

const SCHEME_B_LIGHT: Record<string, string> = {
  'themeStartWindowBackground': '#F4F8F7',
  'themePageBackground': '#F4F8F7',
  'themeComponentBackground': '#FFFFFF',
  'themeDialogBackground': '#FFFFFF',
  'themeInputBackground': '#EEF4F3',
  'themeButtonSecondaryBg': '#E8F0EF',
  'themeAccentBackground': '#E2F3F2',
  'themeAccentBackgroundLight': '#EFF9F8',
  'themeWarningBackground': '#FFF7E6',
  'themeErrorBackground': '#FCE8E6',
  'themeDividerColor': '#DCE7E5',
  'themeFontPrimary': '#172322',
  'themeFontSecondary': '#586967',
  'themeFontTertiary': '#72817F',
  'themeFontDisabled': '#8A8A8A',
  'themeFontAccent': '#087F8C',
  'themeFontError': '#C62828',
  'themeFontWarning': '#9A6700',
  'themeFontSuccess': '#237B3A',
  'themeBrandPrimary': '#087F8C',
  'themeBrandFill': '#087F8C',
  'themeBrandPrimaryDisabled': '#66087F8C',
  'themeIconSecondary': '#586967',
  'themeHoverOverlay': '#0D000000',
  'themeSidebarBackground': '#FFFFFF',
  'themeRowHover': '#F0F6F5',
  'themeRowSelected': '#DFF2F0',
  'themeCardBackground': '#F7FAF9',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#33000000',
  'themeShadowLight': '#1A000000',
  'themeShadowMedium': '#26000000',
  'themeBrandShadow': '#33087F8C',
}

const SCHEME_B_DARK: Record<string, string> = {
  'themeStartWindowBackground': '#121817',
  'themePageBackground': '#121817',
  'themeComponentBackground': '#18211F',
  'themeDialogBackground': '#202A28',
  'themeInputBackground': '#27312F',
  'themeButtonSecondaryBg': '#303A38',
  'themeAccentBackground': '#123633',
  'themeAccentBackgroundLight': '#102B29',
  'themeWarningBackground': '#332B1A',
  'themeErrorBackground': '#3D1A1A',
  'themeDividerColor': '#34423F',
  'themeFontPrimary': '#E7EFED',
  'themeFontSecondary': '#AAB9B6',
  'themeFontTertiary': '#7F918D',
  'themeFontDisabled': '#666666',
  'themeFontAccent': '#69D5CB',
  'themeFontError': '#EF5350',
  'themeFontWarning': '#FFB74D',
  'themeFontSuccess': '#66BB6A',
  'themeBrandPrimary': '#69D5CB',
  'themeBrandFill': '#0F766E',
  'themeBrandPrimaryDisabled': '#6669D5CB',
  'themeIconSecondary': '#AAB9B6',
  'themeHoverOverlay': '#0DFFFFFF',
  'themeSidebarBackground': '#18211F',
  'themeRowHover': '#26322F',
  'themeRowSelected': '#123633',
  'themeCardBackground': '#1D2725',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#4D000000',
  'themeShadowLight': '#33000000',
  'themeShadowMedium': '#40000000',
  'themeBrandShadow': '#3369D5CB',
}

// ─── Scheme C: Violet (紫罗兰) ─────────────────────────────────────────────

const SCHEME_C_LIGHT: Record<string, string> = {
  'themeStartWindowBackground': '#F7F6FA',
  'themePageBackground': '#F7F6FA',
  'themeComponentBackground': '#FFFFFF',
  'themeDialogBackground': '#FFFFFF',
  'themeInputBackground': '#F2F0F7',
  'themeButtonSecondaryBg': '#ECE9F3',
  'themeAccentBackground': '#EFE8FF',
  'themeAccentBackgroundLight': '#F7F3FF',
  'themeWarningBackground': '#FFF7E6',
  'themeErrorBackground': '#FCE8E6',
  'themeDividerColor': '#E4E0EA',
  'themeFontPrimary': '#211B2B',
  'themeFontSecondary': '#655D70',
  'themeFontTertiary': '#807889',
  'themeFontDisabled': '#8A8A8A',
  'themeFontAccent': '#6D28D9',
  'themeFontError': '#C62828',
  'themeFontWarning': '#9A6700',
  'themeFontSuccess': '#237B3A',
  'themeBrandPrimary': '#7C3AED',
  'themeBrandFill': '#7C3AED',
  'themeBrandPrimaryDisabled': '#667C3AED',
  'themeIconSecondary': '#655D70',
  'themeHoverOverlay': '#0D000000',
  'themeSidebarBackground': '#FFFFFF',
  'themeRowHover': '#F4F1F8',
  'themeRowSelected': '#ECE4FF',
  'themeCardBackground': '#FAF9FC',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#33000000',
  'themeShadowLight': '#1A000000',
  'themeShadowMedium': '#26000000',
  'themeBrandShadow': '#337C3AED',
}

const SCHEME_C_DARK: Record<string, string> = {
  'themeStartWindowBackground': '#151319',
  'themePageBackground': '#151319',
  'themeComponentBackground': '#1D1A22',
  'themeDialogBackground': '#25212B',
  'themeInputBackground': '#2D2834',
  'themeButtonSecondaryBg': '#37313F',
  'themeAccentBackground': '#30204A',
  'themeAccentBackgroundLight': '#261B38',
  'themeWarningBackground': '#332B1A',
  'themeErrorBackground': '#3D1A1A',
  'themeDividerColor': '#3C3545',
  'themeFontPrimary': '#EEEAF4',
  'themeFontSecondary': '#B8AFBF',
  'themeFontTertiary': '#8E8498',
  'themeFontDisabled': '#666666',
  'themeFontAccent': '#C4A7FF',
  'themeFontError': '#EF5350',
  'themeFontWarning': '#FFB74D',
  'themeFontSuccess': '#66BB6A',
  'themeBrandPrimary': '#C4A7FF',
  'themeBrandFill': '#7C3AED',
  'themeBrandPrimaryDisabled': '#66C4A7FF',
  'themeIconSecondary': '#B8AFBF',
  'themeHoverOverlay': '#0DFFFFFF',
  'themeSidebarBackground': '#1D1A22',
  'themeRowHover': '#2A2530',
  'themeRowSelected': '#30204A',
  'themeCardBackground': '#221E28',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#4D000000',
  'themeShadowLight': '#33000000',
  'themeShadowMedium': '#40000000',
  'themeBrandShadow': '#33C4A7FF',
}

// ─── Scheme D: Burgundy (勃艮第红) ─────────────────────────────────────────

const SCHEME_D_LIGHT: Record<string, string> = {
  'themeStartWindowBackground': '#F8F6F5',
  'themePageBackground': '#F8F6F5',
  'themeComponentBackground': '#FFFFFF',
  'themeDialogBackground': '#FFFFFF',
  'themeInputBackground': '#F4F0EE',
  'themeButtonSecondaryBg': '#EFE8E5',
  'themeAccentBackground': '#FBEAEC',
  'themeAccentBackgroundLight': '#FFF3F4',
  'themeWarningBackground': '#FFF7E6',
  'themeErrorBackground': '#FCE8E6',
  'themeDividerColor': '#E8DEDA',
  'themeFontPrimary': '#2B1D20',
  'themeFontSecondary': '#6F5B60',
  'themeFontTertiary': '#89747A',
  'themeFontDisabled': '#8A8A8A',
  'themeFontAccent': '#9F1239',
  'themeFontError': '#C62828',
  'themeFontWarning': '#9A6700',
  'themeFontSuccess': '#237B3A',
  'themeBrandPrimary': '#9F1239',
  'themeBrandFill': '#9F1239',
  'themeBrandPrimaryDisabled': '#669F1239',
  'themeIconSecondary': '#6F5B60',
  'themeHoverOverlay': '#0D000000',
  'themeSidebarBackground': '#FFFFFF',
  'themeRowHover': '#F7F1EF',
  'themeRowSelected': '#F9E6EA',
  'themeCardBackground': '#FBF9F8',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#33000000',
  'themeShadowLight': '#1A000000',
  'themeShadowMedium': '#26000000',
  'themeBrandShadow': '#339F1239',
}

const SCHEME_D_DARK: Record<string, string> = {
  'themeStartWindowBackground': '#181314',
  'themePageBackground': '#181314',
  'themeComponentBackground': '#21191B',
  'themeDialogBackground': '#2A2022',
  'themeInputBackground': '#33272A',
  'themeButtonSecondaryBg': '#3D2F32',
  'themeAccentBackground': '#4A1F2C',
  'themeAccentBackgroundLight': '#381923',
  'themeWarningBackground': '#332B1A',
  'themeErrorBackground': '#3D1A1A',
  'themeDividerColor': '#49383C',
  'themeFontPrimary': '#F0E9EB',
  'themeFontSecondary': '#BEADB2',
  'themeFontTertiary': '#927F85',
  'themeFontDisabled': '#666666',
  'themeFontAccent': '#F28AA8',
  'themeFontError': '#EF5350',
  'themeFontWarning': '#FFB74D',
  'themeFontSuccess': '#66BB6A',
  'themeBrandPrimary': '#F28AA8',
  'themeBrandFill': '#9F1239',
  'themeBrandPrimaryDisabled': '#66F28AA8',
  'themeIconSecondary': '#BEADB2',
  'themeHoverOverlay': '#0DFFFFFF',
  'themeSidebarBackground': '#21191B',
  'themeRowHover': '#302528',
  'themeRowSelected': '#4A1F2C',
  'themeCardBackground': '#261D1F',
  'themeFontOnBrand': '#FFFFFF',
  'themeTransparent': '#00000000',
  'themeShadowColor': '#4D000000',
  'themeShadowLight': '#33000000',
  'themeShadowMedium': '#40000000',
  'themeBrandShadow': '#33F28AA8',
}

// ─── Registry ──────────────────────────────────────────────────────────────

// Keep neutral surfaces, status colors and dark mode behavior in sync with
// the default palette. Never write the new accents back into its token map.
function accentPalette(dark: boolean, accent: string, fill: string, tint: string,
  faint: string): Record<string, string> {
  const base = dark ? SCHEME_A_DARK : SCHEME_A_LIGHT
  const palette: Record<string, string> = {}
  for (const key of THEME_TOKENS) palette[key] = base[key]
  palette['themeFontAccent'] = accent
  palette['themeBrandPrimary'] = accent
  palette['themeBrandFill'] = fill
  palette['themeBrandPrimaryDisabled'] = '#66' + accent.substring(1)
  palette['themeBrandShadow'] = '#33' + accent.substring(1)
  palette['themeAccentBackground'] = tint
  palette['themeAccentBackgroundLight'] = faint
  palette['themeRowSelected'] = tint
  palette['themeRowHover'] = faint
  return palette
}

const SCHEME_MAP: Record<string, ColorSchemePair> = {
  'A': { light: SCHEME_A_LIGHT, dark: SCHEME_A_DARK },
  'B': { light: SCHEME_B_LIGHT, dark: SCHEME_B_DARK },
  'C': { light: SCHEME_C_LIGHT, dark: SCHEME_C_DARK },
  'D': { light: SCHEME_D_LIGHT, dark: SCHEME_D_DARK },
  'ocean': {
    light: accentPalette(false, '#126879', '#126879', '#DBF2F8', '#F0FAFC'),
    dark: accentPalette(true, '#7DD6E9', '#126879', '#133C47', '#112C35')
  },
  'amber': {
    light: accentPalette(false, '#A34A0C', '#A34A0C', '#FFEBD7', '#FFF6EC'),
    dark: accentPalette(true, '#FFB982', '#A34A0C', '#4D2B13', '#372315')
  },
}

export const SCHEME_IDS: string[] = ['A', 'ocean', 'B', 'amber', 'D', 'C']

export const SCHEME_LABELS: Record<string, string> = {
  'A': '学术蓝',
  'B': '青绿',
  'C': '紫罗兰',
  'D': '勃艮第红',
  'ocean': '海洋蓝',
  'amber': '琥珀橙',
}

/** Brand color for each scheme — light mode primary. */
export const SCHEME_BRAND_COLORS: Record<string, string> = {
  'A': '#007DFF',
  'B': '#00897B',
  'C': '#8B5CF6',
  'D': '#9B1B3C',
  'ocean': '#126879',
  'amber': '#D6772D',
}

/** Brand color for each scheme — dark mode primary. */
export const SCHEME_BRAND_COLORS_DARK: Record<string, string> = {
  'A': '#4DA6FF',
  'B': '#26A69A',
  'C': '#A78BFA',
  'D': '#C8506A',
  'ocean': '#7DD6E9',
  'amber': '#FFB982',
}

/** Icon background color for each scheme — light mode. */
export const SCHEME_ICON_BG_LIGHT: Record<string, string> = {
  'A': '#E3F2FD',
  'B': '#E0F2F1',
  'C': '#F3E8FF',
  'D': '#F9E0E6',
  'ocean': '#DBF2F8',
  'amber': '#FFEBD7',
}

/** Icon background color for each scheme — dark mode. */
export const SCHEME_ICON_BG_DARK: Record<string, string> = {
  'A': '#1A3A5C',
  'B': '#0A3331',
  'C': '#3D1A4A',
  'D': '#3D1A2A',
  'ocean': '#133C47',
  'amber': '#4D2B13',
}

/** Default scheme id. */
export const DEFAULT_SCHEME_ID: string = 'A'

/**
 * Write all theme tokens into AppStorage for the given scheme + mode.
 * @param schemeId An entry in SCHEME_IDS.
 * @param isDark   true for dark mode, false for light mode
 */
export function applyThemeToAppStorage(schemeId: string, isDark: boolean): void {
  const pair: ColorSchemePair | undefined = SCHEME_MAP[schemeId]
  if (!pair) {
    return
  }
  const palette: Record<string, string> = isDark ? pair.dark : pair.light
  AppStorage.setOrCreate<boolean>('themeIsDark', isDark)
  for (let i = 0; i < THEME_TOKENS.length; i++) {
    const key: string = THEME_TOKENS[i]
    const value: string | undefined = palette[key]
    if (value !== undefined) {
      AppStorage.setOrCreate<string>(key, value)
    }
  }
}

/**
 * Resolve whether the app should use dark palette tokens.
 *
 * mode: 0=dark, 1=light, 2=auto (follow system)
 * - For mode 0 (dark):  always returns true
 * - For mode 1 (light): always returns false
 * - For mode 2 (auto):  queries the current system/app configuration
 *   to determine whether the resolved effective color mode is dark.
 */
export function resolveIsDark(mode: number): boolean {
  if (mode === 0) {
    return true
  }
  if (mode === 1) {
    return false
  }
  // mode === 2 (auto / follow system) — resolve from actual config
  const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
  if (context !== undefined) {
    const config: Configuration = context.config
    return config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
  }
  // Fallback: if we cannot determine, assume light
  return false
}
