//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Checkbox,
  Label,
  Skeleton,
} from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { useId, useState } from "react";
import { Card, CardHeader } from "@/components/ui/Card";
import type {
  StudyAccessGrant,
  StudyGrant,
  StudyListItem,
  TeamMember,
  TeamRole,
} from "@/lib/api/generated/types.gen";
import { studyListQueryOptions } from "@/lib/queries/study";
import {
  principalInvestigatorNeedsReview,
  studyAccessGrantsQueryOptions,
  studyGrantRequest,
  teamMembersQueryOptions,
  useGrantStudyAccessMutation,
  useRevokeStudyAccessMutation,
} from "@/lib/queries/team";
import {
  manageableStudyGrants,
  personDetail,
  personLabel,
  principalInvestigatorProblemMessage,
  studyGrantLabel,
  studyGrants,
  teamProblemMessage,
} from "@/lib/teamAdministration";
import { ConfirmActionDialog } from "./ConfirmActionDialog";

interface StudyAccessProps {
  groupId: string;
  teamRole: TeamRole;
}

/** The studies whose access the caller manages: every study for a team administrator, otherwise the caller's own as principal investigator. */
export const manageableStudies = (
  studies: readonly StudyListItem[],
  teamRole: TeamRole,
) =>
  studies.filter(
    (study) =>
      manageableStudyGrants({ teamRole, callerGrants: study.grants }).size > 0,
  );

/** Grants and revokes the study access of each team member, study by study. */
export const StudyAccess = ({ groupId, teamRole }: StudyAccessProps) => {
  const id = useId();
  const studies = useQuery(studyListQueryOptions({ groupId }));
  const [selected, setSelected] = useState<string>();

  if (studies.isPending) return <Skeleton className="h-24 w-full" />;
  if (studies.isError)
    return (
      <p role="alert" className="text-sm">
        {teamProblemMessage(studies.error, "The studies could not be loaded.")}
      </p>
    );
  const available = manageableStudies(studies.data, teamRole);
  if (available.length === 0)
    return (
      <p className="text-text-secondary text-sm">
        {teamRole === "admin" ?
          "The team has no studies yet."
        : "Team administrators and the principal investigator of a study manage its access."
        }
      </p>
    );
  const study = available.find((item) => item.id === selected) ?? available[0];

  return (
    <>
      <div className="grid gap-1.5">
        <Label htmlFor={`${id}-study`}>Study</Label>
        <select
          id={`${id}-study`}
          className="border-border bg-bg text-text w-full min-w-0 rounded-md border px-3 py-2 text-sm"
          value={study.id}
          onChange={(event) => setSelected(event.target.value)}
        >
          {available.map((item) => (
            <option key={item.id} value={item.id}>
              {item.title}
            </option>
          ))}
        </select>
      </div>
      <StudyGrantDescriptions />
      <StudyMemberGrants
        key={study.id}
        groupId={groupId}
        study={study}
        manageable={manageableStudyGrants({
          teamRole,
          callerGrants: study.grants,
        })}
      />
    </>
  );
};

const StudyGrantDescriptions = () => (
  <dl className="text-text-secondary grid gap-x-4 gap-y-1 text-sm sm:grid-cols-[auto_1fr]">
    {studyGrants.map((grant) => (
      <div key={grant.kind} className="contents">
        <dt className="text-text">{grant.label}</dt>
        <dd>{grant.description}</dd>
      </div>
    ))}
  </dl>
);

interface StudyMemberGrantsProps {
  groupId: string;
  study: StudyListItem;
  manageable: ReadonlySet<StudyGrant>;
}

interface Replacement {
  member: TeamMember;
  current: { member?: TeamMember; grant: StudyAccessGrant };
  stateTag: string;
}

const StudyMemberGrants = ({
  groupId,
  study,
  manageable,
}: StudyMemberGrantsProps) => {
  const members = useQuery(teamMembersQueryOptions({ groupId }));
  const grants = useQuery(studyAccessGrantsQueryOptions({ studyId: study.id }));
  const grant = useGrantStudyAccessMutation();
  const revoke = useRevokeStudyAccessMutation();
  const [busy, setBusy] = useState<string>();
  const [status, setStatus] = useState("");
  const [error, setError] = useState<string>();
  const [dialogError, setDialogError] = useState<string>();
  const [replacement, setReplacement] = useState<Replacement>();

  const grantTo = (member: TeamMember, kind: StudyGrant, stateTag?: string) => {
    if (kind === "principal-investigator" && !stateTag) {
      setReplacement(undefined);
      setError("Load the current principal investigator state first.");
      void grants.refetch();
      return;
    }
    setBusy(`${member.id}:${kind}`);
    setError(undefined);
    setStatus("");
    grant.mutate(studyGrantRequest(study.id, member.id, kind, stateTag), {
      onSuccess: () => {
        setReplacement(undefined);
        setStatus(
          `${personLabel(member.person)} is ${studyGrantLabel(kind).toLowerCase()} of ${study.title}.`,
        );
      },
      onError: (failure) => {
        if (
          kind === "principal-investigator" &&
          principalInvestigatorNeedsReview(failure)
        ) {
          setReplacement(undefined);
          setError(principalInvestigatorProblemMessage(failure));
          void grants.refetch();
          void members.refetch();
          return;
        }
        const message = teamProblemMessage(
          failure,
          "The access could not be granted.",
        );
        // A failed replacement of the principal investigator is shown in its dialog only.
        if (replacement) setDialogError(message);
        else setError(message);
      },
      onSettled: () => setBusy(undefined),
    });
  };

  const revokeFrom = (member: TeamMember, held: StudyAccessGrant) => {
    setBusy(`${member.id}:${held.kind}`);
    setError(undefined);
    setStatus("");
    revoke.mutate(
      { path: { studyId: study.id, accessGrantId: held.id } },
      {
        onSuccess: () =>
          setStatus(
            `${personLabel(member.person)} is no longer ${studyGrantLabel(held.kind).toLowerCase()} of ${study.title}.`,
          ),
        onError: (failure) =>
          setError(
            teamProblemMessage(failure, "The access could not be revoked."),
          ),
        onSettled: () => setBusy(undefined),
      },
    );
  };

  if (members.isPending || grants.isPending)
    return <Skeleton className="h-24 w-full" />;
  if (members.isError || grants.isError)
    return (
      <p role="alert" className="text-sm">
        {teamProblemMessage(
          members.error ?? grants.error,
          "The study access could not be loaded.",
        )}
      </p>
    );

  const held = (member: TeamMember, kind: StudyGrant) =>
    grants.data.grants.find(
      (item) => item.membershipId === member.id && item.kind === kind,
    );

  const toggle = (member: TeamMember, kind: StudyGrant, checked: boolean) => {
    const current = held(member, kind);
    if (!checked) {
      if (current) revokeFrom(member, current);
      return;
    }
    const principal = grants.data.grants.find(
      (item) => item.kind === "principal-investigator",
    );
    if (kind === "principal-investigator" && principal) {
      setDialogError(undefined);
      setReplacement({
        member,
        stateTag: grants.data.principalInvestigatorStateTag,
        current: {
          grant: principal,
          member: members.data.find(
            (item) => item.id === principal.membershipId,
          ),
        },
      });
      return;
    }
    grantTo(member, kind, grants.data.principalInvestigatorStateTag);
  };

  return (
    <Card>
      <CardHeader
        title={`Access to ${study.title}`}
        description="Changes apply at the member's next request."
      />
      <div className="grid gap-4 p-(--card-padding)">
        {!manageable.has("principal-investigator") && (
          <p className="text-text-tertiary text-sm">
            Only team administrators name the principal investigator.
          </p>
        )}
        {members.data.length === 0 ?
          <p className="text-text-secondary text-sm">
            The team has no members.
          </p>
        : <ul className="divide-border grid divide-y">
            {members.data.map((member) => (
              <MemberGrants
                key={member.id}
                member={member}
                manageable={manageable}
                busy={busy}
                held={(kind) => !!held(member, kind)}
                onToggle={(kind, checked) => toggle(member, kind, checked)}
              />
            ))}
          </ul>
        }
        {error && (
          <p role="alert" className="text-text-critical text-sm">
            {error}
          </p>
        )}
        <p role="status" className="text-text-secondary min-h-5 text-sm">
          {status}
        </p>
      </div>
      <ConfirmActionDialog
        open={!!replacement}
        onOpenChange={(open) => !open && setReplacement(undefined)}
        title="Name principal investigator"
        description={
          replacement &&
          `A study has one principal investigator. ${personLabel(replacement.member.person)} replaces ${
            replacement.current.member ?
              personLabel(replacement.current.member.person)
            : "the current principal investigator"
          } as principal investigator of ${study.title}.`
        }
        confirmLabel="Name principal investigator"
        isPending={grant.isPending}
        error={dialogError}
        onConfirm={() =>
          replacement &&
          grantTo(
            replacement.member,
            "principal-investigator",
            replacement.stateTag,
          )
        }
      />
    </Card>
  );
};

interface MemberGrantsProps {
  member: TeamMember;
  manageable: ReadonlySet<StudyGrant>;
  busy?: string;
  held: (kind: StudyGrant) => boolean;
  onToggle: (kind: StudyGrant, checked: boolean) => void;
}

const MemberGrants = ({
  member,
  manageable,
  busy,
  held,
  onToggle,
}: MemberGrantsProps) => {
  const id = useId();
  const detail = personDetail(member.person);
  return (
    <li className="py-3">
      <fieldset className="grid gap-2">
        <legend className="text-text pb-2 text-sm" dir="auto">
          {personLabel(member.person)}
          {detail && (
            <span className="text-text-tertiary" dir="auto">
              {" "}
              ({detail})
            </span>
          )}
        </legend>
        <div className="flex flex-wrap gap-x-5 gap-y-2">
          {studyGrants.map(({ kind, label }) => (
            <div key={kind} className="flex items-center gap-2">
              <Checkbox
                id={`${id}-${kind}`}
                checked={held(kind)}
                disabled={!manageable.has(kind)}
                // A pending change ignores input instead of disabling the control that has focus.
                aria-disabled={busy !== undefined || undefined}
                aria-busy={busy === `${member.id}:${kind}`}
                onCheckedChange={(checked) => {
                  if (busy === undefined) onToggle(kind, checked === true);
                }}
              />
              <Label htmlFor={`${id}-${kind}`} className="text-sm font-normal">
                {label}
              </Label>
            </div>
          ))}
        </div>
      </fieldset>
    </li>
  );
};
