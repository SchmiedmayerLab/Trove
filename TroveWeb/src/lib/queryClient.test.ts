// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it, vi } from "vitest";
import { ApiError } from "./api/client";
import { retryQuery } from "./queryClient";

vi.mock("@schmiedmayerlab/grove-design-system", () => ({ toast: {} }));
vi.mock("./env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

describe("query retries", () => {
  it("does not retry a refusal", () => {
    for (const status of [401, 403]) {
      expect(retryQuery(0, new ApiError({ title: "Refused", status }))).toBe(
        false,
      );
    }
  });
  it("retries other failures up to three times", () => {
    const error = new ApiError({ title: "Unavailable", status: 503 });
    expect(retryQuery(2, error)).toBe(true);
    expect(retryQuery(3, error)).toBe(false);
    expect(retryQuery(0, new Error("network"))).toBe(true);
  });
});
