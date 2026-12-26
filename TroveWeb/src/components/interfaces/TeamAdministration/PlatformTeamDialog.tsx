//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  Dialog,
  DialogClose,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
  Input,
  Label,
} from "@schmiedmayerlab/grove-design-system";
import { useNavigate } from "@tanstack/react-router";
import { type SubmitEvent, useId, useState } from "react";
import { useCreateTeamMutation } from "@/lib/queries/team";
import { teamProblemMessage } from "@/lib/teamAdministration";

/** Creates a team without members and opens it, so the platform administrator can invite its first administrator. */
export const PlatformTeamDialog = () => {
  const [open, setOpen] = useState(false);
  return (
    <Dialog open={open} onOpenChange={setOpen}>
      <DialogTrigger asChild>
        <Button size="sm" variant="outline">
          Create team
        </Button>
      </DialogTrigger>
      <DialogContent className="max-h-[calc(100dvh-2rem)] max-w-md overflow-y-auto wrap-anywhere">
        {open && <CreateTeamForm />}
      </DialogContent>
    </Dialog>
  );
};

const CreateTeamForm = () => {
  const id = useId();
  const navigate = useNavigate();
  const create = useCreateTeamMutation();
  const [name, setName] = useState("");
  const [problem, setProblem] = useState<string>();

  const submit = (event: SubmitEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!name.trim()) {
      setProblem("Enter a name.");
      return;
    }
    setProblem(undefined);
    create.mutate(
      { body: { name: name.trim() } },
      {
        onSuccess: (team) =>
          void navigate({
            to: "/platform/teams/$team",
            params: { team: team.id },
          }),
        onError: (error) =>
          setProblem(
            teamProblemMessage(error, "The team could not be created."),
          ),
      },
    );
  };

  return (
    <form onSubmit={submit} noValidate>
      <DialogHeader>
        <DialogTitle>Create team</DialogTitle>
        <DialogDescription>
          Team names are unique. You can change the icon and invite members
          after creating the team.
        </DialogDescription>
      </DialogHeader>
      <div className="grid gap-1.5 pt-4">
        <Label htmlFor={`${id}-name`}>Name</Label>
        <Input
          id={`${id}-name`}
          value={name}
          maxLength={100}
          dir="auto"
          required
          aria-invalid={!!problem}
          aria-describedby={problem ? `${id}-problem` : undefined}
          onChange={(event) => setName(event.target.value)}
        />
        {problem && (
          <p
            id={`${id}-problem`}
            role="alert"
            className="text-text-critical text-sm"
          >
            {problem}
          </p>
        )}
      </div>
      <DialogFooter>
        <DialogClose asChild>
          <Button variant="outline" size="sm">
            Cancel
          </Button>
        </DialogClose>
        <Button type="submit" size="sm" isPending={create.isPending}>
          Create team
        </Button>
      </DialogFooter>
    </form>
  );
};
