//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import type { ReactNode } from "react";
import { useHotkeys } from "react-hotkeys-hook";
import { NavigationBlocker } from "@/components/interfaces/NavigationBlocker";
import { Card } from "@/components/ui/Card";
import { SaveButton } from "@/components/ui/SaveButton";
import { useStudyReadOnly } from "@/lib/studyReadOnly";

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
  children: ReactNode;
}

export const ComponentPageShell = ({
  form,
  mutation,
  onSubmit,
  layout: Layout,
  saveButton,
  blockOnlyWhileIdle = false,
  children,
}: ComponentPageShellProps) => {
  const readOnly = useStudyReadOnly();
  useHotkeys(
    "meta+enter",
    () => {
      onSubmit();
    },
    { enableOnFormTags: ["input", "textarea"], enabled: !readOnly },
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
      <div className="flex max-w-4xl p-6">
        <Card>{children}</Card>
      </div>
      <NavigationBlocker shouldBlock={shouldBlock} />
    </Layout>
  );
};
