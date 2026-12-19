//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Button, Input, Label } from "@schmiedmayerlab/grove-design-system";
import { DynamicIcon, type IconName } from "lucide-react/dynamic";
import { type SubmitEvent, useId, useState } from "react";
import { Card, CardHeader } from "@/components/ui/Card";
import { IconPicker } from "@/components/ui/IconPicker";
import { ApiError } from "@/lib/api/client";
import type { Team } from "@/lib/api/generated/types.gen";
import { useUpdateTeamMutation } from "@/lib/queries/team";
import { teamProblemMessage } from "@/lib/teamAdministration";

interface TeamSettingsFormProps {
  team: Team;
  /** Only platform administrators rename teams. */
  canRename: boolean;
}

/** A team's name and icon. Saving sends only the fields that changed. */
export const TeamSettingsForm = ({
  team,
  canRename,
}: TeamSettingsFormProps) => {
  const id = useId();
  const update = useUpdateTeamMutation();
  const [name, setName] = useState(team.name);
  const [icon, setIcon] = useState(team.icon);
  const [problem, setProblem] = useState<{
    message: string;
    aboutName: boolean;
  }>();
  const [status, setStatus] = useState("");
  const body = {
    ...(canRename && name.trim() !== team.name && { name: name.trim() }),
    ...(icon !== team.icon && { icon }),
  };
  const changed = Object.keys(body).length > 0;

  const submit = (event: SubmitEvent<HTMLFormElement>) => {
    event.preventDefault();
    setProblem(undefined);
    setStatus("");
    if (canRename && !name.trim()) {
      setProblem({ message: "Enter a name.", aboutName: true });
      return;
    }
    if (!changed) return;
    update.mutate(
      { path: { groupId: team.id }, body },
      {
        onSuccess: (saved) => {
          setName(saved.name);
          setIcon(saved.icon);
          setStatus("Team settings saved.");
        },
        onError: (error) =>
          setProblem({
            message: teamProblemMessage(
              error,
              "The team settings could not be saved.",
            ),
            // A refused name is invalid or taken; other refusals do not concern the field.
            aboutName:
              "name" in body &&
              error instanceof ApiError &&
              [400, 409].includes(error.status),
          }),
      },
    );
  };

  return (
    <Card>
      <CardHeader
        title="Team settings"
        description="The name and icon identify the team in the dashboard."
      />
      <form
        onSubmit={submit}
        noValidate
        className="grid gap-5 p-(--card-padding)"
      >
        <div className="grid gap-1.5">
          <Label htmlFor={`${id}-name`}>Name</Label>
          <Input
            id={`${id}-name`}
            value={name}
            maxLength={100}
            readOnly={!canRename}
            dir="auto"
            aria-invalid={problem?.aboutName}
            aria-describedby={
              [
                canRename ? undefined : `${id}-name-note`,
                problem?.aboutName && `${id}-problem`,
              ]
                .filter(Boolean)
                .join(" ") || undefined
            }
            onChange={(event) => setName(event.target.value)}
          />
          {!canRename && (
            <p id={`${id}-name-note`} className="text-text-tertiary text-sm">
              Only platform administrators rename teams.
            </p>
          )}
        </div>
        <div className="grid justify-items-start gap-1.5">
          <span id={`${id}-icon`} className="text-sm">
            Icon
          </span>
          <IconPicker value={icon as IconName} onValueChange={setIcon}>
            <Button
              type="button"
              variant="outline"
              size="sm"
              aria-labelledby={`${id}-icon ${id}-icon-name`}
            >
              <DynamicIcon
                name={icon as IconName}
                aria-hidden="true"
                className="size-4 opacity-80"
              />
              <span id={`${id}-icon-name`}>{icon}</span>
            </Button>
          </IconPicker>
        </div>
        {problem && (
          <p
            id={`${id}-problem`}
            role="alert"
            className="text-text-critical text-sm"
          >
            {problem.message}
          </p>
        )}
        <div className="flex flex-wrap items-center gap-4">
          <Button
            type="submit"
            size="sm"
            disabled={!changed}
            isPending={update.isPending}
          >
            Save
          </Button>
          <p role="status" className="text-text-secondary min-h-5 text-sm">
            {status}
          </p>
        </div>
      </form>
    </Card>
  );
};
