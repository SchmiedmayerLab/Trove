// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  DirectoryCheckStatus,
  TeamInvitationIdentityField,
} from "./TeamInvitationIdentityField";

const answers = vi.hoisted(() => ({
  directory: false,
  enabled: [] as string[],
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
