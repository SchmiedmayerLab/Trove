//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import type { Person } from "@/lib/api/generated/types.gen";

/**
 * The fewest characters the field searches for. The server accepts two; three keep ordinary typing well within the
 * directory's allowance of 60 requests per minute.
 */
export const minimumQueryLength = 3;

/** How long the field waits after the last keystroke before it searches. */
export const searchDelayMilliseconds = 500;

/**
 * The query the server searches for: trimmed and lowercase, or undefined while it is too short, too long or not ASCII.
 */
export const candidateQuery = (value: string) => {
  const query = value.trim().toLowerCase();
  // eslint-disable-next-line no-control-regex
  const ascii = /^[\x00-\x7F]*$/.test(query);
  return ascii && query.length >= minimumQueryLength && query.length <= 100 ?
      query
    : undefined;
};

/**
 * The identity as an invitation stores it: trimmed, lowercase, printable ASCII without spaces, or undefined when an
 * invitation could not name the value.
 */
export const invitationIdentity = (value: string) => {
  const identity = value.trim().toLowerCase();
  return /^[\x21-\x7E]{1,320}$/.test(identity) ? identity : undefined;
};

/** The directory's answer for an identity, as the form shows it. */
export type DirectoryCheck =
  | { state: "checking" }
  | { state: "known"; person?: Person }
  | { state: "unknown" }
  /** The server refused the check, with its reason, for example a domain that invitations may not name. */
  | { state: "refused"; reason: string }
  | { state: "limited" }
  | { state: "unavailable" };

/** The sentence that describes a directory check next to the identity field. */
export const directoryCheckMessage = (check: DirectoryCheck) => {
  switch (check.state) {
    case "checking":
      return "Checking the directory…";
    case "known": {
      const name = check.person?.displayName;
      return name === undefined ?
          "Found in the directory."
        : `Found in the directory: ${name}.`;
    }
    case "unknown":
      return "Not found in the directory. Check the spelling before you send the invitation.";
    case "refused":
      return check.reason;
    case "limited":
      return "Too many directory searches in the last minute. Check again in a minute.";
    case "unavailable":
      return "The directory could not be checked. You can still send the invitation.";
  }
};

/** A label for a suggested person that names every field it has, for assistive technology. */
export const candidateLabel = (person: Person) =>
  [person.displayName, person.identity, person.email]
    .filter((part, index, parts) => part && parts.indexOf(part) === index)
    .join(", ");

/**
 * The two lines of a suggested person: the name, or the identity without one, and the remaining distinct values. A
 * value that repeats, such as an identity that is the email address, appears once.
 */
export const suggestionLines = (person: Person) => {
  const parts = [person.displayName, person.identity, person.email].filter(
    (part, index, all): part is string => !!part && all.indexOf(part) === index,
  );
  return { primary: parts[0] ?? "", detail: parts.slice(1).join(", ") };
};

/** The option that a key moves the highlight to, wrapping at both ends, or undefined to leave it unchanged. */
export const highlightAfterKey = (
  key: string,
  current: number | undefined,
  count: number,
) => {
  if (count === 0) return undefined;
  switch (key) {
    case "ArrowDown":
      return current === undefined ? 0 : (current + 1) % count;
    case "ArrowUp":
      return current === undefined ? count - 1 : (current - 1 + count) % count;
    default:
      return undefined;
  }
};

/** The note for suggestions without the directory, or undefined while the directory answers. */
export const directorySearchNote = (
  state: "available" | "unavailable" | "limited" | undefined,
) => {
  switch (state) {
    case "limited":
      return "Too many directory searches in the last minute. The suggestions show only people who signed in before.";
    case "unavailable":
      return "The directory did not answer. The suggestions show only people who signed in before.";
    default:
      return undefined;
  }
};
