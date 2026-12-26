// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it } from "vitest";
import { isLanguageCode, languageName, regionName } from "./codes";

describe("criterion codes", () => {
  it("names region codes the server accepts", () => {
    expect(regionName("DE")).toBe("Germany");
    expect(regionName("US")).toBe("United States");
  });

  it.each([
    "",
    "us",
    "USA",
    "Germany",
    "US-CA",
    "419",
    "QQ",
    "UK",
    "SU",
    "EU",
    "UN",
    "ZZ",
    "XA",
  ])("refuses region %j", (code) => {
    expect(regionName(code)).toBeUndefined();
  });

  it("names language codes the server accepts", () => {
    expect(languageName("en")).toBe("English");
    expect(languageName("yue")).toBe("Cantonese");
  });

  it.each([
    "",
    "EN",
    "en-US",
    "German",
    "qqq",
    "eng",
    "deu",
    "iw",
    "cmn",
    "mul",
    "und",
    "zxx",
  ])("refuses language %j", (code) => {
    expect(languageName(code)).toBeUndefined();
    expect(isLanguageCode(code)).toBe(false);
  });

  it("accepts a standard language code without a name", () => {
    expect(isLanguageCode("apw")).toBe(true);
    expect(languageName("apw")).toBeUndefined();
  });
});
