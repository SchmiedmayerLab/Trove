// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, expect, it, vi } from "vitest";
import {
  principalInvestigatorNeedsReview,
  studyGrantRequest,
} from "../queries/team";
import { ApiError, setAccessTokenProvider } from "./client";
import { grantStudyAccess, listStudyAccessGrants } from "./generated/sdk.gen";

vi.mock("../env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const studyId = "11111111-1111-4111-8111-111111111111";
const membershipId = "22222222-2222-4222-8222-222222222222";
const vacant = `"pi:${studyId}:vacant:${"a".repeat(64)}"`;
const later = `"pi:${studyId}:vacant:${"b".repeat(64)}"`;

afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it("sends precisely the reviewed PI tag even after a later vacancy is observed", async () => {
  setAccessTokenProvider(() => Promise.resolve("synthetic-test-session"));
  const requests: Request[] = [];
  let tag = vacant;
  vi.stubGlobal("fetch", (request: Request) => {
    requests.push(request);
    return Promise.resolve(
      request.method === "GET" ?
        Response.json({ grants: [], principalInvestigatorStateTag: tag })
      : Response.json({ title: "PI changed", status: 412 }, { status: 412 }),
    );
  });
  const reviewed = await listStudyAccessGrants({
    path: { studyId },
    throwOnError: true,
  });
  const command = studyGrantRequest(
    studyId,
    membershipId,
    "principal-investigator",
    reviewed.data.principalInvestigatorStateTag,
  );
  tag = later;
  const fresh = await listStudyAccessGrants({
    path: { studyId },
    throwOnError: true,
  });
  expect(fresh.data.principalInvestigatorStateTag).toBe(later);
  await expect(
    grantStudyAccess({ ...command, throwOnError: true }),
  ).rejects.toMatchObject({ status: 412 });
  expect(requests[2]?.headers.get("If-Match")).toBe(vacant);
  expect(await requests[2]?.json()).toEqual({
    membershipId,
    kind: "principal-investigator",
  });
});

it("requires PI review, but ordinary grants omit the state precondition", () => {
  expect(() =>
    studyGrantRequest(studyId, membershipId, "principal-investigator"),
  ).toThrow();
  expect(
    studyGrantRequest(studyId, membershipId, "data-reader", vacant),
  ).toEqual({
    path: { studyId },
    body: { membershipId, kind: "data-reader" },
  });
  expect(
    principalInvestigatorNeedsReview(
      new ApiError({ title: "Changed", status: 412 }),
    ),
  ).toBe(true);
  expect(
    principalInvestigatorNeedsReview(
      new ApiError({ title: "Conflict", status: 409 }),
    ),
  ).toBe(true);
  expect(
    principalInvestigatorNeedsReview(
      new ApiError({ title: "Unavailable", status: 503 }),
    ),
  ).toBe(false);
});

it("sends ordinary grants without If-Match through the generated client", async () => {
  setAccessTokenProvider(() => Promise.resolve("synthetic-test-session"));
  const requests: Request[] = [];
  const grant = {
    id: "33333333-3333-4333-8333-333333333333",
    studyId,
    membershipId,
    kind: "data-reader",
    grantedAt: "2026-12-20T10:00:00Z",
  };
  vi.stubGlobal("fetch", (request: Request) => {
    requests.push(request);
    return Promise.resolve(Response.json(grant, { status: 201 }));
  });
  const response = await grantStudyAccess({
    ...studyGrantRequest(studyId, membershipId, "data-reader", vacant),
    throwOnError: true,
  });
  expect(response.data).toEqual(grant);
  expect(requests[0]?.headers.has("If-Match")).toBe(false);
});
