// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { ApiError, client } from "@/lib/api/client";
import {
  establishInferenceConnection,
  getGroupsByGroupId,
  getInferenceConnection,
  getInferenceConnectionCredentialSelection,
  listGroupInferenceRoutes,
  rotateInferenceConnectionCredential,
  selectInferenceConnectionCredential,
} from "@/lib/api/generated/sdk.gen";
import type {
  GroupInferenceCredentialAssignment,
  GroupInferenceRoute,
  InferenceConnectionFirstUseInput,
} from "@/lib/api/generated/types.gen";
import {
  zEstablishInferenceConnectionResponse,
  zGetGroupsByGroupIdResponse,
  zGetInferenceConnectionCredentialSelectionResponse,
  zGetInferenceConnectionResponse,
  zInferenceConnectionFirstUseInput,
  zListGroupInferenceRoutesResponse,
  zRotateInferenceConnectionCredentialResponse,
  zSelectInferenceConnectionCredentialResponse,
} from "@/lib/api/generated/zod.gen";
import type { GroupRole } from "@/lib/auth/groupMemberships";

const request = {
  cache: "no-store",
  throwOnError: true,
  meta: { teamInferenceStatusOnly: true },
} as const;

// Failure bodies can contain provider details. Retain only the HTTP status.
client.interceptors.response.use((response, req, options) => {
  const { meta } = options as { meta?: Record<string, unknown> };
  if (response.ok || meta?.teamInferenceStatusOnly !== true) return response;
  void response.body?.cancel().catch(() => undefined);
  req.signal.throwIfAborted();
  return new Response(null, { status: response.status });
});

export const isAccessDenied = (error: unknown) =>
  error instanceof ApiError && [401, 403].includes(error.status);

export const readTeamInferenceRoutes = async (
  groupId: string,
  memberships: Record<string, GroupRole>,
  signal: AbortSignal,
) => {
  signal.throwIfAborted();
  const { data: group } = await getGroupsByGroupId({
    ...request,
    path: { groupId },
    signal,
  });
  signal.throwIfAborted();
  const team = zGetGroupsByGroupIdResponse.parse(group);
  if (
    team.id.toLowerCase() !== groupId.toLowerCase() ||
    memberships[team.name] !== "admin"
  ) {
    return null;
  }

  try {
    const { data } = await listGroupInferenceRoutes({
      ...request,
      path: { groupId },
      signal,
    });
    signal.throwIfAborted();
    const routes = zListGroupInferenceRoutesResponse.parse(data);
    if (
      routes.some(
        ({ defaultGrant }) =>
          defaultGrant &&
          defaultGrant.groupId.toLowerCase() !== groupId.toLowerCase(),
      ) ||
      new Set(routes.map(({ routeId }) => routeId)).size !== routes.length
    ) {
      throw new Error("Invalid team inference routes");
    }
    return { teamName: team.name, routes };
  } catch {
    signal.throwIfAborted();
    return { teamName: team.name, routes: null };
  }
};

export type RouteEvidence = Pick<
  InferenceConnectionFirstUseInput,
  "routeId" | "routeGeneration" | "evidenceSHA256" | "defaultGrant"
>;

export const sameTeamRouteEvidence = (a: RouteEvidence, b: RouteEvidence) =>
  a.routeId === b.routeId &&
  a.routeGeneration === b.routeGeneration &&
  a.evidenceSHA256 === b.evidenceSHA256 &&
  a.defaultGrant?.groupId === b.defaultGrant?.groupId &&
  a.defaultGrant?.defaultRevision === b.defaultGrant?.defaultRevision &&
  a.defaultGrant?.grantSequence === b.defaultGrant?.grantSequence;

interface Establishment {
  connectionId: string;
  body: InferenceConnectionFirstUseInput;
}

const encoder = new TextEncoder();

// Foundation's whitespacesAndNewlines also includes U+200B.
const labelWhitespace = /[\p{White_Space}\u200B]/u;
const normalizedLabel = (label: string) => {
  let start = 0;
  let end = label.length;
  while (start < end && labelWhitespace.test(label.charAt(start))) start++;
  while (end > start && labelWhitespace.test(label.charAt(end - 1))) end--;
  return label.slice(start, end);
};

export const prepareTeamInferenceConnection = (
  {
    routeId,
    routeGeneration,
    evidenceSHA256,
    defaultGrant,
  }: GroupInferenceRoute,
  input: string,
): Establishment | undefined => {
  const label = normalizedLabel(input);
  if (encoder.encode(label).length > 120) return undefined;
  const result = zInferenceConnectionFirstUseInput.safeParse({
    routeId,
    routeGeneration,
    evidenceSHA256,
    label,
    ...(defaultGrant && { defaultGrant }),
  });
  if (result.success)
    return { connectionId: crypto.randomUUID(), body: result.data };
};

export const establishTeamInferenceConnection = async (
  groupId: string,
  { connectionId, body }: Establishment,
  signal: AbortSignal,
) => {
  signal.throwIfAborted();
  const { data, response } = await establishInferenceConnection({
    ...request,
    path: { groupId, connectionId },
    body,
    signal,
  });
  signal.throwIfAborted();
  const receipt = zEstablishInferenceConnectionResponse.parse(data);
  if (
    response.status !== 201 ||
    receipt.connectionId.toLowerCase() !== connectionId ||
    receipt.status !== "inactive" ||
    receipt.label !== normalizedLabel(body.label) ||
    receipt.routeId !== body.routeId ||
    receipt.routeGeneration !== body.routeGeneration ||
    receipt.evidenceSHA256 !== body.evidenceSHA256 ||
    receipt.credentialVersion !== undefined ||
    receipt.last4 !== undefined ||
    receipt.approval !== undefined
  )
    throw new Error("Invalid inference connection receipt");
};

const normalizeAssignment = ({
  id,
  versionId,
  label,
}: GroupInferenceCredentialAssignment) => ({
  id: id.toLowerCase(),
  versionId: versionId.toLowerCase(),
  label,
});

interface ConnectionPath {
  groupId: string;
  connectionId: string;
}

const readConnection = async (path: ConnectionPath, signal: AbortSignal) => {
  signal.throwIfAborted();
  const { data } = await getInferenceConnection({ ...request, path, signal });
  signal.throwIfAborted();
  const connection = zGetInferenceConnectionResponse.parse(data);
  if (connection.connectionId.toLowerCase() !== path.connectionId)
    throw new Error("Invalid connection identity");
  return connection;
};

const readCredentialSelectionPage = async (
  path: ConnectionPath,
  signal: AbortSignal,
  limit: number,
  afterId?: string,
) => {
  signal.throwIfAborted();
  const { data } = await getInferenceConnectionCredentialSelection({
    ...request,
    path,
    query: { limit, afterId },
    signal,
  });
  signal.throwIfAborted();
  return zGetInferenceConnectionCredentialSelectionResponse.parse(data);
};

export const readTeamInferenceSelection = async (
  groupId: string,
  connectionId: string,
  route: GroupInferenceRoute | undefined,
  signal: AbortSignal,
) => {
  const path = { groupId, connectionId };
  const connection = await readConnection(path, signal);
  const { label, status } = connection;
  if (status === "disabled")
    return { label, availability: "disabled" } as const;
  if (!route) return { label, availability: "route-unavailable" } as const;
  if (
    route.routeId !== connection.routeId ||
    route.routeGeneration !== connection.routeGeneration ||
    route.evidenceSHA256 !== connection.evidenceSHA256
  )
    return { label, availability: "route-changed" } as const;

  try {
    const selection = await readCredentialChoices(path, signal);
    // The metadata version can come from an assignment, and selection GET
    // omits a revoked pin. Recheck an opaque epoch around the metadata read.
    let teamKeyVersion =
      selection.selected ? undefined : (
        connection.credentialVersion?.toLowerCase()
      );
    if (teamKeyVersion && selection.epoch) {
      const current = await readConnection(path, signal);
      const latest = await readCredentialSelectionPage(path, signal, 1);
      if (
        current.status === "disabled" ||
        current.routeId !== route.routeId ||
        current.routeGeneration !== route.routeGeneration ||
        current.evidenceSHA256 !== route.evidenceSHA256 ||
        latest.credentialSelectionId?.toLowerCase() !== selection.epoch ||
        latest.supportsTeamOwnedCredential !==
          selection.supportsTeamOwnedCredential ||
        latest.selectedAssignment
      )
        throw new Error("Credential selection changed while reading metadata");
      teamKeyVersion = current.credentialVersion?.toLowerCase();
    }
    return {
      availability: "eligible",
      label,
      ...selection,
      teamKeyVersion,
    } as const;
  } catch {
    signal.throwIfAborted();
    return { label, availability: "choices-unavailable" } as const;
  }
};

const readCredentialChoices = async (
  path: ConnectionPath,
  signal: AbortSignal,
) => {
  const choices: GroupInferenceCredentialAssignment[] = [];
  const limit = 100;
  let afterId: string | undefined;
  let supportsTeamOwnedCredential = false;
  let epoch: string | undefined;
  let selected: GroupInferenceCredentialAssignment | undefined;
  do {
    const page = await readCredentialSelectionPage(
      path,
      signal,
      limit,
      afterId,
    );
    const pageEpoch = page.credentialSelectionId?.toLowerCase();
    const pinned =
      page.selectedAssignment && normalizeAssignment(page.selectedAssignment);
    if (
      page.choices.length > limit ||
      (afterId &&
        (page.supportsTeamOwnedCredential !== supportsTeamOwnedCredential ||
          pageEpoch !== epoch ||
          pinned?.id !== selected?.id ||
          pinned?.versionId !== selected?.versionId ||
          pinned?.label !== selected?.label))
    )
      throw new Error("Credential selection changed while reading choices");

    supportsTeamOwnedCredential = page.supportsTeamOwnedCredential;
    epoch = pageEpoch;
    selected = pinned;
    let lastId = afterId;
    for (const choice of page.choices.map(normalizeAssignment)) {
      if (lastId && choice.id <= lastId)
        throw new Error("Invalid credential choice cursor");
      choices.push(choice);
      lastId = choice.id;
    }
    afterId = page.choices.length === limit ? lastId : undefined;
  } while (afterId);

  return { supportsTeamOwnedCredential, epoch, selected, choices };
};

export const writeTeamInferenceSelection = async (
  groupId: string,
  connectionId: string,
  epoch: string | undefined,
  assignment: GroupInferenceCredentialAssignment | undefined,
  signal: AbortSignal,
) => {
  signal.throwIfAborted();
  const { data } = await selectInferenceConnectionCredential({
    ...request,
    path: { groupId, connectionId },
    body: {
      ...(epoch && { expectedSelectionId: epoch }),
      ...(assignment && {
        platformAssignmentId: assignment.id,
        platformVersionId: assignment.versionId,
      }),
    },
    signal,
  });
  signal.throwIfAborted();
  const result = zSelectInferenceConnectionCredentialResponse.parse(data);
  return result.credentialSelectionId?.toLowerCase();
};

export const writeTeamInferenceKey = async (
  groupId: string,
  connectionId: string,
  credential: string,
  requestId: string,
  signal: AbortSignal,
) => {
  signal.throwIfAborted();
  const { data } = await rotateInferenceConnectionCredential({
    ...request,
    path: { groupId, connectionId },
    headers: { "Idempotency-Key": requestId },
    body: { credential },
    signal,
  });
  signal.throwIfAborted();
  const receipt = zRotateInferenceConnectionCredentialResponse.parse(data);
  if (receipt.connectionId.toLowerCase() !== connectionId)
    throw new Error("Invalid inference credential receipt");
  return receipt.credentialVersion.toLowerCase();
};

export const teamKeyReceiptMessage = (
  receiptVersion: string,
  selection:
    Awaited<ReturnType<typeof readTeamInferenceSelection>> | null | undefined,
) => {
  if (
    selection?.availability !== "eligible" ||
    !selection.supportsTeamOwnedCredential
  )
    return "Key submission recorded. The latest connection check could not verify the team-owned key.";
  if (selection.teamKeyVersion === receiptVersion)
    return "Key submission recorded. The submitted version matched the team-owned key in the last connection check.";
  return "Key submission recorded. The last connection check did not show the submitted version as the team-owned key.";
};

export interface CredentialRetry {
  id: string;
  key: CryptoKey;
  signature: ArrayBuffer;
}

// Keep retry verifiers across connection lookups and team navigation. The
// operation can end with the page while its unconfirmed write remains replayable.
const rotationRetries = new WeakMap<
  AbortSignal,
  Map<string, Set<CredentialRetry>>
>();

export const teamInferenceRotationRetries = (apiSession: AbortSignal) => {
  apiSession.throwIfAborted();
  let retries = rotationRetries.get(apiSession);
  if (!retries) {
    const pending = new Map<string, Set<CredentialRetry>>();
    rotationRetries.set(apiSession, pending);
    apiSession.addEventListener("abort", () => pending.clear(), { once: true });
    retries = pending;
  }
  return retries;
};

export const bindCredentialRetry = async (
  scope: string,
  credential: string,
  previous?: CredentialRetry | ReadonlySet<CredentialRetry>,
): Promise<CredentialRetry> => {
  // Keep only an in-memory verifier while a retry is available. The key field
  // itself stays in the password input and the current submission.
  const algorithm: HmacKeyGenParams = { name: "HMAC", hash: "SHA-256" };
  const candidates =
    previous && ("id" in previous ? [previous] : [...previous]);
  const bytes = encoder.encode(JSON.stringify([scope, credential]));
  try {
    for (const candidate of candidates ?? []) {
      if (
        await crypto.subtle.verify(
          "HMAC",
          candidate.key,
          candidate.signature,
          bytes,
        )
      ) {
        return candidate;
      }
    }
    const key =
      candidates?.[0]?.key ??
      (await crypto.subtle.generateKey(algorithm, false, ["sign", "verify"]));
    const signature = await crypto.subtle.sign("HMAC", key, bytes);
    return { id: crypto.randomUUID(), key, signature };
  } finally {
    bytes.fill(0);
  }
};
