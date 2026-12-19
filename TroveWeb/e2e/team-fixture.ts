// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { randomUUID } from "node:crypto";
import { z } from "zod";

// Setup through the API of the local stack, so each test works in a team of its own while the
// browser exercises only the pages under test.
const api = "http://127.0.0.1:8080/api/v0";
const tokenURL =
  "http://localhost:8180/realms/trove-researchers/protocol/openid-connect/token";

// Other specs sign in as leland@example.com and expect the seeded team, so these tests never add
// leland to a team or invite them. The platform administrator also serves as an ordinary member,
// as any person can hold a membership. Because it then belongs to teams, the start route opens one
// of them for it instead of the platform teams page; the platform spec opens that page from the menu.
export const platformAdministrator = "admin@example.com";
export const teamAdministrator = "jane@example.com";
export const member = platformAdministrator;

// Accounts without a team, one per browser project, so that only the acceptance test of that project
// accepts invitations for them while the projects run in parallel on one stack.
const invitees: Record<string, string> = {
  chromium: "kim@example.com",
  firefox: "lee@example.com",
  webkit: "max@example.com",
};
export const inviteeFor = (project: string) => {
  const invitee = invitees[project];
  if (!invitee) throw new Error(`No invitee account for project ${project}`);
  return invitee;
};

export const tokenFor = async (username: string) => {
  const password = process.env.KEYCLOAK_DEV_PASSWORD;
  if (!password) throw new Error("KEYCLOAK_DEV_PASSWORD is required");
  const response = await fetch(tokenURL, {
    method: "POST",
    redirect: "error",
    body: new URLSearchParams({
      grant_type: "password",
      client_id: "trove-dev-cli",
      username,
      password,
    }),
  });
  // The Compose realm is imported into Keycloak's volume once. A stack created before an account was added
  // to keycloak/researcher-realm.json lacks it until the stack is recreated with its volumes
  // (`docker compose down -v`).
  if (!response.ok)
    throw new Error(
      `Fixture authentication failed for ${username} (${response.status}); recreate the stack's volumes if the account was added to the realm since`,
    );
  return z
    .object({ access_token: z.string().min(1) })
    .parse(await response.json()).access_token;
};

const request = async <T>(
  token: string,
  method: string,
  path: string,
  schema: z.ZodType<T>,
  body?: unknown,
): Promise<T> => {
  const response = await fetch(`${api}${path}`, {
    method,
    redirect: "error",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!response.ok)
    throw new Error(`Fixture ${method} ${path} failed (${response.status})`);
  return schema.parse(await response.json());
};

const zTeam = z.object({ id: z.string(), name: z.string() });
const zIdentifier = z.object({ id: z.string() });

/** A name no other test or browser project uses on the shared stack. */
export const uniqueName = (prefix: string) =>
  `${prefix} ${randomUUID().slice(0, 8)}`;

export const createTeam = async (name: string) =>
  request(
    await tokenFor(platformAdministrator),
    "POST",
    "/platform/teams",
    zTeam,
    {
      name,
    },
  );

export const invite = async (
  inviter: string,
  groupId: string,
  identity: string,
  role: "admin" | "researcher",
) =>
  request(
    await tokenFor(inviter),
    "POST",
    `/groups/${groupId}/invitations`,
    zIdentifier,
    { identity, role },
  );

export const acceptInvitations = async (username: string) =>
  request(
    await tokenFor(username),
    "POST",
    "/team-invitations/accept",
    z.object({ accepted: z.array(z.object({ groupId: z.string() })) }),
  );

/**
 * A new team whose administrator is jane@example.com and whose member is admin@example.com, both
 * accepted through the API. Nobody invites themselves, which the server refuses.
 */
export const createTeamWithMembers = async (prefix: string) => {
  const team = await createTeam(uniqueName(prefix));
  await invite(platformAdministrator, team.id, teamAdministrator, "admin");
  await acceptInvitations(teamAdministrator);
  await invite(teamAdministrator, team.id, member, "researcher");
  await acceptInvitations(member);
  return team;
};

const zMembers = z.object({
  members: z.array(
    z.object({
      id: z.string(),
      person: z.object({ email: z.string().optional() }),
    }),
  ),
});

/**
 * Removes the account's membership as the platform administrator, who manages every team, so that the
 * account's team list does not grow with every run.
 */
export const removeMembership = async (groupId: string, account: string) => {
  const token = await tokenFor(platformAdministrator);
  const { members } = await request(
    token,
    "GET",
    `/groups/${groupId}/members?limit=100`,
    zMembers,
  );
  const membership = members.find(({ person }) => person.email === account);
  if (membership)
    await request(
      token,
      "POST",
      `/groups/${groupId}/members/${membership.id}/remove`,
      z.object({ id: z.string() }),
    );
};

/** Revokes the invitation unless it was accepted, which the server refuses with 409. */
export const revokeInvitation = async (
  groupId: string,
  invitationId: string,
) => {
  const response = await fetch(
    `${api}/groups/${groupId}/invitations/${invitationId}/revoke`,
    {
      method: "POST",
      redirect: "error",
      headers: {
        Authorization: `Bearer ${await tokenFor(platformAdministrator)}`,
      },
    },
  );
  if (!response.ok && response.status !== 409)
    throw new Error(`Fixture revocation failed (${response.status})`);
};

/**
 * Invites the account back as administrator and accepts for it, after it removed itself. A test that failed before
 * the removal leaves the account a member, which the server answers with 409; that is tolerated so that the
 * original failure stays the reported one.
 */
export const rejoinAsAdministrator = async (
  groupId: string,
  account: string,
) => {
  const response = await fetch(`${api}/groups/${groupId}/invitations`, {
    method: "POST",
    redirect: "error",
    headers: {
      Authorization: `Bearer ${await tokenFor(platformAdministrator)}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ identity: account, role: "admin" }),
  });
  if (response.status === 409) return;
  if (!response.ok)
    throw new Error(`Fixture invitation failed (${response.status})`);
  await acceptInvitations(account);
};

export const createStudy = async (groupId: string, title: string) =>
  request(
    await tokenFor(teamAdministrator),
    "POST",
    `/groups/${groupId}/studies`,
    zIdentifier,
    { title, sourceLanguage: "en-US", icon: "heart" },
  );
