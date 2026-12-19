// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it } from "vitest";
import {
  candidateLabel,
  candidateQuery,
  directoryCheckMessage,
  directorySearchNote,
  highlightAfterKey,
  invitationIdentity,
  suggestionLines,
} from "./invitationIdentity";

describe("the identity of a team invitation", () => {
  it("searches for three to one hundred ASCII characters", () => {
    expect(candidateQuery(" JDo ")).toBe("jdo");
    expect(candidateQuery("jd")).toBeUndefined();
    expect(candidateQuery("jö")).toBeUndefined();
    expect(candidateQuery("j".repeat(101))).toBeUndefined();
    expect(candidateQuery("jane doe")).toBe("jane doe");
  });

  it("checks only a value that an invitation could name", () => {
    expect(invitationIdentity(" JDoe ")).toBe("jdoe");
    expect(invitationIdentity("Jane@Example.edu")).toBe("jane@example.edu");
    expect(invitationIdentity("jane doe")).toBeUndefined();
    expect(invitationIdentity("")).toBeUndefined();
    expect(invitationIdentity("jöe")).toBeUndefined();
  });

  it("describes each directory answer in a sentence", () => {
    expect(
      directoryCheckMessage({
        state: "known",
        person: { displayName: "Jane Doe" },
      }),
    ).toBe("Found in the directory: Jane Doe.");
    expect(directoryCheckMessage({ state: "known" })).toBe(
      "Found in the directory.",
    );
    expect(directoryCheckMessage({ state: "unknown" })).toContain(
      "Not found in the directory",
    );
    expect(directoryCheckMessage({ state: "unavailable" })).toContain(
      "could not be checked",
    );
    expect(directoryCheckMessage({ state: "checking" })).toContain("Checking");
    expect(
      directoryCheckMessage({ state: "refused", reason: "Not allowed" }),
    ).toBe("Not allowed");
    expect(directoryCheckMessage({ state: "limited" })).toContain(
      "Too many directory searches",
    );
  });

  it("labels a suggestion with each field once", () => {
    expect(
      candidateLabel({
        displayName: "Jane Doe",
        identity: "jdoe",
        email: "jdoe@example.edu",
      }),
    ).toBe("Jane Doe, jdoe, jdoe@example.edu");
    expect(
      candidateLabel({
        identity: "jane@example.edu",
        email: "jane@example.edu",
      }),
    ).toBe("jane@example.edu");
  });

  it("moves the highlight with the arrow keys and wraps", () => {
    expect(highlightAfterKey("ArrowDown", undefined, 3)).toBe(0);
    expect(highlightAfterKey("ArrowDown", 2, 3)).toBe(0);
    expect(highlightAfterKey("ArrowUp", undefined, 3)).toBe(2);
    expect(highlightAfterKey("ArrowUp", 0, 3)).toBe(2);
    expect(highlightAfterKey("ArrowDown", undefined, 0)).toBeUndefined();
    expect(highlightAfterKey("a", 1, 3)).toBeUndefined();
  });
});

describe("the note on suggestions without the directory", () => {
  it("names why the directory is missing, and nothing while it answers", () => {
    expect(directorySearchNote("limited")).toContain(
      "Too many directory searches",
    );
    expect(directorySearchNote("unavailable")).toContain("did not answer");
    expect(directorySearchNote("available")).toBeUndefined();
    expect(directorySearchNote(undefined)).toBeUndefined();
  });
});

describe("the lines of a suggested person", () => {
  it("shows the name with the identity and the email address", () => {
    expect(
      suggestionLines({
        displayName: "Jane Doe",
        identity: "jdoe",
        email: "jane@example.com",
      }),
    ).toEqual({ primary: "Jane Doe", detail: "jdoe, jane@example.com" });
  });

  it("shows an address once when it is both the identity and the email address", () => {
    expect(
      suggestionLines({
        identity: "jane@example.com",
        email: "jane@example.com",
      }),
    ).toEqual({ primary: "jane@example.com", detail: "" });
    expect(suggestionLines({ displayName: "jdoe", identity: "jdoe" })).toEqual({
      primary: "jdoe",
      detail: "",
    });
  });
});
