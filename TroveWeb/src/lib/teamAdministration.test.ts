// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it, vi } from "vitest";
import { ApiError } from "./api/client";
import {
  formatDateTime,
  invitationExpiry,
  invitationIdentityProblem,
  invitationMessage,
  isSignedInPerson,
  manageableStudyGrants,
  personDetail,
  personLabel,
  principalInvestigatorProblemMessage,
  teamProblemMessage,
} from "./teamAdministration";

vi.mock("./env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const emailPolicy = {
  identityKind: "email" as const,
  allowedDomains: ["example.com"],
  directory: false,
};

describe("study grants a caller manages", () => {
  it("lets a team administrator manage all five, including the principal investigator", () => {
    expect([
      ...manageableStudyGrants({ teamRole: "admin", callerGrants: [] }),
    ]).toEqual([
      "data-reader",
      "data-exporter",
      "audit-reader",
      "study-editor",
      "principal-investigator",
    ]);
  });

  it("lets a principal investigator grant within the study but not name a principal investigator", () => {
    const grants = manageableStudyGrants({
      teamRole: "researcher",
      callerGrants: ["principal-investigator"],
    });
    expect(grants.has("data-reader")).toBe(true);
    expect(grants.has("study-editor")).toBe(true);
    expect(grants.has("principal-investigator")).toBe(false);
  });

  it("gives a member with other grants nothing to manage", () => {
    expect(
      manageableStudyGrants({
        teamRole: "researcher",
        callerGrants: ["data-reader", "study-editor"],
      }).size,
    ).toBe(0);
    expect(
      manageableStudyGrants({ teamRole: undefined, callerGrants: [] }).size,
    ).toBe(0);
  });
});

describe("invitation identities", () => {
  it("accepts an address in an allowed domain, ignoring case and surrounding space", () => {
    expect(
      invitationIdentityProblem("  Jane@Example.com ", emailPolicy),
    ).toBeUndefined();
  });

  it("refuses an empty, non-ASCII or foreign-domain value before sending it", () => {
    expect(invitationIdentityProblem(" ", emailPolicy)).toBe(
      "Enter an email address.",
    );
    expect(invitationIdentityProblem("jäne@example.com", emailPolicy)).toBe(
      "Use ASCII characters without spaces.",
    );
    expect(invitationIdentityProblem("jane@other.org", emailPolicy)).toBe(
      "Invite an address in example.com.",
    );
    expect(invitationIdentityProblem("jane", emailPolicy)).toBe(
      "Enter an email address.",
    );
  });

  it("accepts account names and leaves a deployment without allowed domains to the server", () => {
    const accountPolicy = {
      identityKind: "account" as const,
      allowedDomains: [],
      directory: false,
    };
    expect(invitationIdentityProblem("jdoe", accountPolicy)).toBeUndefined();
    expect(invitationIdentityProblem("", accountPolicy)).toBe(
      "Enter an account name.",
    );
    expect(
      invitationIdentityProblem("jdoe@anywhere.org", accountPolicy),
    ).toBeUndefined();
  });

  it("shows an expiry with its time zone in the reader's locale", () => {
    expect(formatDateTime("2026-12-30T12:00:00Z", "en-US")).toMatch(
      /^Dec 30, 2026, \d{1,2}:00\s?[AP]M [A-Z]/,
    );
    expect(formatDateTime("not a date")).toBe("not a date");
  });

  it("leaves the default expiry to the server and keeps the longest one within its limit", () => {
    const now = new Date("2026-12-18T10:00:00.123Z");
    expect(invitationExpiry(14, now)).toBeUndefined();
    expect(invitationExpiry(7, now)).toBe("2026-12-25T10:00:00Z");
    // The server allows 30 days after its clock; an hour's margin covers a browser clock that is ahead.
    expect(invitationExpiry(30, now)).toBe("2027-01-17T09:00:00Z");
  });

  it("writes the text to pass on with the address, the identity, the team, the role and the date", () => {
    expect(
      invitationMessage({
        origin: "https://trove.example.com",
        identity: "jdoe",
        identityKind: "account",
        teamName: "Example Lab",
        role: "researcher",
        expiresAt: "2026-12-30T12:00:00Z",
        locale: "en-US",
      }),
    ).toBe(
      `Sign in at https://trove.example.com with the account jdoe before ${formatDateTime("2026-12-30T12:00:00Z", "en-US")} to join Example Lab as a member.`,
    );
    expect(
      invitationMessage({
        origin: "https://trove.example.com",
        identity: "jane@example.com",
        identityKind: "email",
        teamName: "Example Lab",
        role: "admin",
        expiresAt: "2026-12-30T12:00:00Z",
        locale: "en-US",
      }),
    ).toContain("to join Example Lab as an administrator.");
  });
});

describe("people", () => {
  it("names a person by display name, then identity, then email address", () => {
    expect(personLabel({ displayName: "Jane Doe", identity: "jdoe" })).toBe(
      "Jane Doe",
    );
    expect(personLabel({ email: "jane@example.com" })).toBe("jane@example.com");
    expect(personDetail({ displayName: "Jane Doe", identity: "jdoe" })).toBe(
      "jdoe",
    );
    expect(personDetail({ identity: "jdoe" })).toBeUndefined();
  });

  it("recognizes the signed-in person by identity or email address, ignoring case", () => {
    expect(
      isSignedInPerson({ identity: "jdoe" }, { identity: "JDoe", email: "" }),
    ).toBe(true);
    expect(
      isSignedInPerson(
        { email: "Jane@example.com" },
        { email: "jane@example.com" },
      ),
    ).toBe(true);
    expect(isSignedInPerson({ identity: "jdoe" }, { email: "" })).toBe(false);
    expect(isSignedInPerson({}, {})).toBe(false);
  });
});

describe("refusals", () => {
  it("shows the server's rule, such as the last-administrator rule", () => {
    expect(
      teamProblemMessage(
        new ApiError({
          title: "Conflict",
          status: 409,
          detail: "A team keeps at least one administrator",
        }),
        "fallback",
      ),
    ).toBe("A team keeps at least one administrator.");
  });

  it("tells a changed principal investigator from a removed membership", () => {
    expect(
      principalInvestigatorProblemMessage(
        new ApiError({ title: "Precondition Failed", status: 412 }),
      ),
    ).toBe("The principal investigator changed. Review the current access.");
    expect(
      principalInvestigatorProblemMessage(
        new ApiError({
          title: "Conflict",
          status: 409,
          detail: "The membership was removed",
        }),
      ),
    ).toBe("The membership was removed.");
  });

  it("explains a generic refusal and keeps a specific one", () => {
    expect(
      teamProblemMessage(
        new ApiError({
          title: "Forbidden",
          status: 403,
          detail: "Insufficient permissions",
        }),
        "fallback",
      ),
    ).toBe("You do not have permission to do this.");
    expect(
      teamProblemMessage(
        new ApiError({
          title: "Forbidden",
          status: 403,
          detail: "Another administrator invites you",
        }),
        "fallback",
      ),
    ).toBe("Another administrator invites you.");
    expect(
      teamProblemMessage(
        new ApiError({
          title: "Conflict",
          status: 409,
          detail: "Revoke it to invite again.",
        }),
        "fallback",
      ),
    ).toBe("Revoke it to invite again.");
  });

  it("leaves identifiers out of the server's detail", () => {
    expect(
      teamProblemMessage(
        new ApiError({
          title: "Conflict",
          status: 409,
          detail:
            "A pending invitation for this identity exists: 0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b. Revoke it to invite again.",
        }),
        "fallback",
      ),
    ).toBe(
      "A pending invitation for this identity exists. Revoke it to invite again.",
    );
  });

  it("falls back for unavailability and failures without a response", () => {
    expect(
      teamProblemMessage(
        new ApiError({
          title: "Unavailable",
          status: 503,
          detail: "Try again later",
        }),
        "fallback",
      ),
    ).toBe("The server is unavailable. Try again later.");
    expect(teamProblemMessage(new TypeError("offline"), "fallback")).toBe(
      "fallback",
    );
  });
});
