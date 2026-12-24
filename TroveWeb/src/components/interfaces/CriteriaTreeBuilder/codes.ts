// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  zIsFromRegionCriterion,
  zSpeaksLanguageCriterion,
} from "@/lib/api/generated/zod.gen";

const regionNames = new Intl.DisplayNames(["en"], {
  type: "region",
  fallback: "none",
});
const languageNames = new Intl.DisplayNames(["en"], {
  type: "language",
  fallback: "none",
});

/** Groupings, pseudo-regions and the unknown region, which `Intl` also names. */
const nonTerritories = ["EU", "EZ", "QO", "UN", "XA", "XB", "ZZ"];
/** Special codes that name no single language. */
const nonLanguages = ["mis", "mul", "und", "zxx"];

/**
 * The name of a region code that the server accepts. `Intl` also names aliases and retired codes, such as UK for GB,
 * which `Intl.Locale` replaces.
 */
export const regionName = (code: string): string | undefined =>
  (
    zIsFromRegionCriterion.shape.region.safeParse(code).success &&
    !nonTerritories.includes(code) &&
    new Intl.Locale(`und-${code}`).region === code
  ) ?
    regionNames.of(code)
  : undefined;

/** Whether `code` is a language code in the API's format and no alias, special or private-use code. */
export const isLanguageCode = (code: string): boolean =>
  zSpeaksLanguageCriterion.shape.language.safeParse(code).success &&
  !nonLanguages.includes(code) &&
  !/^q[a-t][a-z]$/.test(code) &&
  new Intl.Locale(code).language === code;

/**
 * The name of a language code, if the browser knows one. The browser's languages differ from the server's in both
 * directions. The server refuses some that have a name here, such as Atikamekw (atj). It accepts some without a name,
 * such as Western Apache (apw), and a few that count as aliases here, such as tw for ak.
 */
export const languageName = (code: string): string | undefined =>
  isLanguageCode(code) ? languageNames.of(code) : undefined;
