// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { ApiError } from "@/lib/api/client";
import {
  DirectoryCheckStatus,
  TeamInvitationIdentityField,
  checkOf,
} from "./TeamInvitationIdentityField";

const answers = vi.hoisted(() => ({
  directory: false,
  enabled: [] as string[],
}));

// The API client reads the browser environment; the field needs only its error type.
vi.mock("@/lib/api/client", () => ({
  ApiError: class extends Error {
    readonly status: number;
    readonly detail?: string;
    constructor({
      title,
      status,
      detail,
    }: {
      title: string;
      status: number;
      detail?: string;
    }) {
      super(title);
      this.status = status;
      this.detail = detail;
    }
  },
}));
vi.mock("@schmiedmayerlab/grove-design-system", async (importOriginal) => ({
  ...(await importOriginal<
    typeof import("@schmiedmayerlab/grove-design-system")
  >()),
  Input: (props: Record<string, unknown>) => <input {...props} />,
}));
vi.mock("@tanstack/react-query", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-query")>()),
  useQuery: (options: { queryKey: [{ _id: string }]; enabled?: boolean }) => {
    const id = options.queryKey[0]._id;
    if (options.enabled !== false) answers.enabled.push(id);
    return id === "getTeamInvitationPolicy" ?
        {
          data: {
            identityKind: "account",
            allowedDomains: [],
            directory: answers.directory,
          },
        }
      : { data: undefined, isPending: true };
  },
}));

const field = () =>
  renderToStaticMarkup(
    <TeamInvitationIdentityField
      groupId="team"
      value="jdoe"
      onChange={() => undefined}
      aria-label="Account name"
    />,
  );

describe("the identity field of the invitation form", () => {
  beforeEach(() => {
    answers.directory = false;
    answers.enabled = [];
  });

  it("is a combobox whose suggestions stay closed until the administrator types", () => {
    const markup = field();
    expect(markup).toContain('role="combobox"');
    expect(markup).toContain('aria-autocomplete="list"');
    expect(markup).toContain('aria-expanded="false"');
    expect(markup).toContain('role="listbox"');
    expect(answers.enabled).not.toContain("listTeamInvitationCandidates");
  });

  it("checks nothing before an identity is entered, with or without a directory", () => {
    for (const directory of [false, true]) {
      answers.directory = directory;
      answers.enabled = [];
      const markup = field();
      expect(answers.enabled).not.toContain("lookUpTeamInvitationIdentity");
      expect(markup).not.toContain("directory");
      expect(markup).not.toContain("aria-describedby");
    }
  });
});

describe("the directory's answer next to the identity", () => {
  const status = (check: Parameters<typeof DirectoryCheckStatus>[0]["check"]) =>
    renderToStaticMarkup(<DirectoryCheckStatus id="status" check={check} />);

  it("marks an identity that the directory does not know", () => {
    const markup = status({ state: "unknown" });
    expect(markup).toContain("Not found in the directory");
    expect(markup).toContain("text-text-critical");
    expect(markup).toContain('aria-live="polite"');
  });

  it("names the person that the directory knows", () => {
    expect(
      status({ state: "known", person: { displayName: "Jane Doe" } }),
    ).toContain("Found in the directory: Jane Doe.");
  });

  it("says when the directory is being checked or could not be checked", () => {
    expect(status({ state: "checking" })).toContain("Checking the directory");
    expect(status({ state: "unavailable" })).toContain("could not be checked");
  });

  it("stays an empty region without an answer", () => {
    const markup = status(undefined);
    expect(markup).toContain("sr-only");
    expect(markup).not.toContain("directory");
  });
});

describe("the directory's answer for a committed identity", () => {
  const answer = (error: unknown) =>
    checkOf(true, { isPending: false, data: undefined, error });

  it("shows the server's reason for a refused check", () => {
    const refused = answer(
      new ApiError({
        title: "Bad Request",
        status: 400,
        detail: "The domain of the identity is not allowed",
      }),
    );
    expect(refused).toEqual({
      state: "refused",
      reason: "The domain of the identity is not allowed",
    });
    expect(
      renderToStaticMarkup(
        <DirectoryCheckStatus id="status" check={refused} />,
      ),
    ).toContain("text-text-critical");
  });

  it("says when the allowance is used up, and otherwise that the directory could not be checked", () => {
    expect(
      answer(new ApiError({ title: "Directory Rate Limited", status: 429 })),
    ).toEqual({
      state: "limited",
    });
    expect(
      answer(new ApiError({ title: "Directory Unavailable", status: 503 })),
    ).toEqual({
      state: "unavailable",
    });
    expect(answer(new TypeError("Failed to fetch"))).toEqual({
      state: "unavailable",
    });
  });

  it("shows nothing before an identity is committed", () => {
    expect(checkOf(false, { isPending: true, error: null })).toBeUndefined();
  });
});
