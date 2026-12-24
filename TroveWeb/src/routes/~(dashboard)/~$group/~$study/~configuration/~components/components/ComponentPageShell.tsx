//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { SaveButton } from "@schmiedmayerlab/grove-design-system";
import type { ReactNode } from "react";
import { useHotkeys } from "react-hotkeys-hook";
import { NavigationBlocker } from "@/components/interfaces/NavigationBlocker";
import { Card } from "@/components/ui/Card";
import { SavingFieldset } from "@/components/ui/SavingFieldset";

interface ComponentPageShellProps {
  form: { formState: { isDirty: boolean } };
  mutation: {
    isPending: boolean;
    isSuccess: boolean;
    isError: boolean;
    isIdle?: boolean;
  };
  onSubmit: () => void;
  layout: (props: { saveButton: ReactNode; children: ReactNode }) => ReactNode;
  saveButton?: ReactNode;
  /**
   * When true, blocks navigation only if the mutation hasn't started yet.
   * Useful for create pages where success navigates away.
   */
  blockOnlyWhileIdle?: boolean;
  /** Set by a form that carries edits made during a save over to the saved draft. */
  editableWhileSaving?: boolean;
  children: ReactNode;
}

export const ComponentPageShell = ({
  form,
  mutation,
  onSubmit,
  layout: Layout,
  saveButton,
  blockOnlyWhileIdle = false,
  editableWhileSaving = false,
  children,
}: ComponentPageShellProps) => {
  // A successful save resets the form, so input during the save would be lost.
  const isLocked = mutation.isPending && !editableWhileSaving;

  useHotkeys(
    "meta+enter",
    () => {
      if (!isLocked) onSubmit();
    },
    { enableOnFormTags: ["input", "textarea"] },
    [isLocked, onSubmit],
  );

  const shouldBlock =
    form.formState.isDirty &&
    (!blockOnlyWhileIdle || (mutation.isIdle ?? true));

  return (
    <Layout
      saveButton={
        saveButton ?? (
          <SaveButton
            size="sm"
            className="text-sm"
            onClick={onSubmit}
            isPending={mutation.isPending}
            isSuccess={mutation.isSuccess}
            isError={mutation.isError}
          />
        )
      }
    >
      <SavingFieldset className="flex max-w-4xl p-6" isSaving={isLocked}>
        <Card>{children}</Card>
      </SavingFieldset>
      <NavigationBlocker shouldBlock={shouldBlock} />
    </Layout>
  );
};
