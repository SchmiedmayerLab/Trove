//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { ApiError } from "./api/client";
import type {
  Person,
  StudyGrant,
  TeamIdentityKind,
  TeamInvitationPolicy,
  TeamRole,
} from "./api/generated/types.gen";

export const roleLabels: Record<TeamRole, string> = {
  admin: "Administrator",
  researcher: "Member",
};

export const roleOptions = (["researcher", "admin"] as const).map((role) => ({
  value: role,
  label: roleLabels[role],
}));

export const studyGrants = [
  {
    kind: "data-reader",
    label: "Data reader",
    description: "Inspects the collected data.",
  },
  {
    kind: "data-exporter",
    label: "Data exporter",
    description: "Inspects, downloads and exports the collected data.",
  },
  {
    kind: "audit-reader",
    label: "Audit reader",
    description: "Reads the study's audit record.",
  },
  {
    kind: "study-editor",
    label: "Study editor",
    description: "Edits, validates and publishes the study.",
  },
  {
    kind: "principal-investigator",
    label: "Principal investigator",
    description:
      "Holds every other permission and grants them within the study. A study has one.",
  },
] as const satisfies ReadonlyArray<{
  kind: StudyGrant;
  label: string;
  description: string;
}>;

export const studyGrantLabel = (kind: StudyGrant) =>
  studyGrants.find((grant) => grant.kind === kind)?.label ?? kind;

/**
 * The study grants the caller may grant and revoke, as the server enforces them: an administrator of the study's
 * team manages all of them, the study's principal investigator every grant except naming a principal investigator.
 */
export const manageableStudyGrants = ({
  teamRole,
  callerGrants,
}: {
  teamRole: TeamRole | undefined;
  callerGrants: readonly StudyGrant[];
}): ReadonlySet<StudyGrant> => {
  if (teamRole === "admin")
    return new Set<StudyGrant>(studyGrants.map((grant) => grant.kind));
  if (callerGrants.includes("principal-investigator"))
    return new Set<StudyGrant>(
      studyGrants
        .map((grant) => grant.kind)
        .filter((kind) => kind !== "principal-investigator"),
    );
  return new Set<StudyGrant>();
};

/** A person's name for lists, falling back to the identity and the email address. */
export const personLabel = (person: Person) =>
  person.displayName ?? person.identity ?? person.email ?? "Unknown person";

/** The identity or email address shown under the name, when it adds anything. */
export const personDetail = (person: Person) => {
  const detail = person.identity ?? person.email;
  return detail && detail !== personLabel(person) ? detail : undefined;
};

/**
 * Whether the member is the signed-in person, matched by the identity that the server reported at acceptance or by
 * the email address of the session.
 */
export const isSignedInPerson = (
  person: Person,
  own: { identity?: string; email?: string },
) => {
  const values = [own.identity, own.email]
    .filter((value): value is string => !!value)
    .map((value) => value.toLowerCase());
  return [person.identity, person.email].some(
    (value) => !!value && values.includes(value.toLowerCase()),
  );
};

export const identityLabel = (kind: TeamIdentityKind | undefined) =>
  kind === "account" ? "Account name" : "Email address";

/**
 * Checks an invitation value as the server does before sending it: ASCII without surrounding white space, and a
 * value with `@` in one of the allowed domains. The server stays the authority; this only explains a refusal early.
 */
export const invitationIdentityProblem = (
  value: string,
  policy: TeamInvitationPolicy | undefined,
): string | undefined => {
  const identity = value.trim().toLowerCase();
  if (!identity)
    return `Enter ${policy?.identityKind === "account" ? "an account name" : "an email address"}.`;
  if (!/^[\x21-\x7e]+$/.test(identity))
    return "Use ASCII characters without spaces.";
  const at = identity.lastIndexOf("@");
  if (policy?.identityKind === "email" && at <= 0)
    return "Enter an email address.";
  if (at >= 0 && policy && policy.allowedDomains.length > 0) {
    const domain = identity.slice(at + 1);
    if (!policy.allowedDomains.includes(domain))
      return `Invite an address in ${listFormat(policy.allowedDomains)}.`;
  }
  return undefined;
};

const listFormat = (values: readonly string[]) =>
  new Intl.ListFormat("en", { type: "disjunction" }).format(values);

export const invitationExpiryOptions = [7, 14, 30] as const;

// The server limits the expiry to 30 days after its own clock, which may be behind the browser's.
const clockMargin = 60 * 60 * 1000;

/**
 * The expiry sent for an invitation that lasts the given number of days, in whole seconds. The server's default of
 * 14 days needs none; the longest choice ends an hour early so that a browser clock ahead of the server's stays
 * within the limit.
 */
export const invitationExpiry = (days: number, now = new Date()) => {
  if (days === 14) return undefined;
  const margin = days >= 30 ? clockMargin : 0;
  return new Date(now.getTime() + days * 24 * 60 * 60 * 1000 - margin)
    .toISOString()
    .replace(/\.\d{3}Z$/, "Z");
};

/** A date and time in the reader's locale, with the time zone, for expiry and grant times. */
export const formatDateTime = (value: string, locale?: string) => {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  // A date style cannot be combined with a time zone name, so the fields are named one by one.
  return new Intl.DateTimeFormat(locale, {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "numeric",
    minute: "2-digit",
    timeZoneName: "short",
  }).format(date);
};

/** The text an administrator passes on to the invited person. Invitations carry no secret. */
export const invitationMessage = ({
  origin,
  identity,
  identityKind,
  teamName,
  role,
  expiresAt,
  locale,
}: {
  origin: string;
  identity: string;
  identityKind: TeamIdentityKind;
  teamName: string;
  role: TeamRole;
  expiresAt: string;
  locale?: string;
}) => {
  const account =
    identityKind === "account" ?
      `the account ${identity}`
    : `the email address ${identity}`;
  // The time and zone keep the deadline exact for an invited person in another time zone.
  const before = formatDateTime(expiresAt, locale);
  const joining = role === "admin" ? "as an administrator" : "as a member";
  return `Sign in at ${origin} with ${account} before ${before} to join ${teamName} ${joining}.`;
};

// Identifiers in a server detail, such as the ID of an existing invitation, mean nothing on a page that lists
// invitations by identity.
const identifier =
  /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi;

const sentence = (detail: string) => {
  const text = detail.replace(identifier, "").replaceAll(": .", ".").trim();
  return /[.!?]$/.test(text) ? text : `${text}.`;
};

/**
 * The message for a refused team administration request. The server's detail names the rule, such as the
 * last-administrator rule; a refusal without one gets a message for its status.
 */
export const teamProblemMessage = (error: unknown, fallback: string) => {
  if (!(error instanceof ApiError)) return fallback;
  if (error.status === 403) {
    // The generic detail of a refusal adds nothing; a specific one, such as inviting oneself, does.
    if (error.detail && error.detail !== "Insufficient permissions")
      return sentence(error.detail);
    return "You do not have permission to do this.";
  }
  if (error.status === 404) return "This no longer exists. Reload the page.";
  if (error.status === 503)
    return "The server is unavailable. Try again later.";
  if (error.detail) return sentence(error.detail);
  return fallback;
};

/** A stale assignment (412) needs a new review. A removed membership (409) keeps the server's reason. */
export const principalInvestigatorProblemMessage = (error: unknown) =>
  error instanceof ApiError && error.status === 412 ?
    "The principal investigator changed. Review the current access."
  : teamProblemMessage(error, "The access could not be granted.");
