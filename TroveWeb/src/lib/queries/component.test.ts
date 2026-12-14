// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient } from "@tanstack/react-query";
import { beforeEach, expect, it, vi } from "vitest";
import {
  getStudiesByStudyId,
  getStudiesByStudyIdComponentsQuestionnaireByComponentId,
} from "../api/generated/sdk.gen";
import {
  questionnaireRetrieveQueryOptions,
  refreshQuestionnaireDraft,
} from "./component";

vi.mock("../api/client", async () => ({
  client: (await import("../api/generated/client.gen")).client,
}));
vi.mock("../api/generated/sdk.gen", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../api/generated/sdk.gen")>()),
  getStudiesByStudyId: vi.fn(),
  getStudiesByStudyIdComponentsQuestionnaireByComponentId: vi.fn(),
}));

const path = { studyId: "study", componentId: "abc" };
const questionnaire = {
  id: "ABC",
  name: "Questionnaire",
  data: {
    questionnaire: '{"resourceType":"Questionnaire","valueDecimal":1.2500}',
  },
  translationLanguages: [],
  administrationLanguages: ["en"],
  languageApprovals: [],
  sha256: "a".repeat(64),
  draftRevision: "3aeaaef8-8aef-48e8-9c50-faeeeaac05f3",
};
const client = () =>
  new QueryClient({ defaultOptions: { queries: { retry: false } } });

beforeEach(() => vi.resetAllMocks());

it("loads the exact questionnaire with the revision from the same response", async () => {
  vi.mocked(
    getStudiesByStudyIdComponentsQuestionnaireByComponentId,
  ).mockResolvedValue({
    data: questionnaire,
    request: new Request("https://api.example.test/"),
    response: new Response(),
  });
  await expect(
    client().query(questionnaireRetrieveQueryOptions(path)),
  ).resolves.toEqual(questionnaire);
  const [[request]] = vi.mocked(
    getStudiesByStudyIdComponentsQuestionnaireByComponentId,
  ).mock.calls;
  const signal = request.signal;
  expect(signal).toBeInstanceOf(AbortSignal);
  expect(
    getStudiesByStudyIdComponentsQuestionnaireByComponentId,
  ).toHaveBeenCalledWith({
    path,
    signal,
    cache: "no-store",
    throwOnError: true,
  });
  expect(getStudiesByStudyId).not.toHaveBeenCalled();
});

it("replaces an older in-flight GET with a fresh read of same-revision approvals", async () => {
  const cache = client();
  const options = questionnaireRetrieveQueryOptions(path);
  const approved = {
    id: "approval",
    componentId: questionnaire.id,
    sha256: questionnaire.sha256,
    language: "en",
    approvedAt: "2026-10-01T00:00:00Z",
  };
  const old = { ...questionnaire, languageApprovals: [approved] };
  const revoked = {
    ...old,
    languageApprovals: [{ ...approved, revokedAt: "2026-10-02T00:00:00Z" }],
  };
  const request = new Request("https://api.example.test/");
  const response = new Response();
  interface Read {
    data: typeof old;
    request: Request;
    response: Response;
  }
  let finishOlderRead!: (result: Read) => void;
  const deferred = new Promise<Read>((resolve) => {
    finishOlderRead = resolve;
  });
  const get = vi.mocked(
    getStudiesByStudyIdComponentsQuestionnaireByComponentId,
  );
  get
    .mockReturnValueOnce(deferred)
    .mockResolvedValueOnce({ data: revoked, request, response });
  cache.setQueryData(options.queryKey, old);
  const olderRead = cache.query(options).catch((error: unknown) => error);
  const oldSignal = get.mock.calls[0][0].signal;
  const visit = new AbortController();
  try {
    await expect(
      refreshQuestionnaireDraft(cache, path, visit.signal),
    ).resolves.toEqual(revoked);
    expect(oldSignal?.aborted).toBe(true);
    expect(get).toHaveBeenCalledTimes(2);
  } finally {
    finishOlderRead({ data: old, request, response });
  }
  await olderRead;
  await new Promise<void>((resolve) => setImmediate(resolve));
  expect(cache.getQueryData(options.queryKey)).toEqual(revoked);
});

it("cancels a held post-write GET when its visit ends and discards a late result", async () => {
  const cache = client();
  const { queryKey } = questionnaireRetrieveQueryOptions(path);
  const get = vi.mocked(
    getStudiesByStudyIdComponentsQuestionnaireByComponentId,
  );
  const late = {
    data: { ...questionnaire, name: "Late result" },
    request: new Request("https://api.example.test/"),
    response: new Response(),
  };
  let finishRead!: () => void;
  get.mockImplementation(
    () =>
      new Promise<typeof late>((resolve) => {
        finishRead = () => resolve(late);
      }),
  );
  cache.setQueryData(queryKey, questionnaire);
  const visit = new AbortController();
  const fresh = refreshQuestionnaireDraft(cache, path, visit.signal);
  const canceled = expect(fresh).rejects.toMatchObject({ name: "AbortError" });
  await vi.waitFor(() => expect(get).toHaveBeenCalledTimes(1));
  visit.abort();
  await canceled;
  expect(get.mock.calls[0][0].signal?.aborted).toBe(true);
  finishRead();
  await new Promise<void>((resolve) => setImmediate(resolve));
  expect(cache.getQueryData(queryKey)).toEqual(questionnaire);
});

it.each([{ draftRevision: undefined }, { id: "other" }])(
  "rejects a questionnaire response without a matching draft binding (%j)",
  async (overrides) => {
    vi.mocked(
      getStudiesByStudyIdComponentsQuestionnaireByComponentId,
    ).mockResolvedValue({
      data: { ...questionnaire, ...overrides },
      request: new Request("https://api.example.test/"),
      response: new Response(),
    });
    await expect(
      client().query(questionnaireRetrieveQueryOptions(path)),
    ).rejects.toThrow("The questionnaire response does not match this draft");
    expect(getStudiesByStudyId).not.toHaveBeenCalled();
  },
);
