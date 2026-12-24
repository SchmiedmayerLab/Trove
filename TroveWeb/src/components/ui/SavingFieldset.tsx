//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useEffect, useRef, type ReactNode } from "react";
import { cn } from "@/utils/cn";
import { IsSavingContext } from "@/utils/isSaving";

interface SavingFieldsetProps {
  isSaving: boolean;
  className?: string;
  children: ReactNode;
}

/**
 * Disables a form while its save runs, because the save resets the form and would drop later input.
 * Disabling a control takes the focus from it, so the control gets the focus back afterwards.
 */
export const SavingFieldset = ({
  isSaving,
  className,
  children,
}: SavingFieldsetProps) => {
  const focusedRef = useRef<HTMLElement | null>(null);

  useEffect(() => {
    // Focus that moved elsewhere during the save stays there.
    if (!isSaving && document.activeElement === document.body) {
      focusedRef.current?.focus();
    }
  }, [isSaving]);

  return (
    <IsSavingContext value={isSaving}>
      <fieldset
        className={cn("min-w-0 disabled:pointer-events-none", className)}
        disabled={isSaving}
        onFocus={(event) => {
          focusedRef.current = event.target;
        }}
        onBlur={(event) => {
          if (!event.currentTarget.disabled) focusedRef.current = null;
        }}
      >
        {children}
      </fieldset>
    </IsSavingContext>
  );
};
