//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { NavigationBlocker as NavigationBlockerDialog } from "@schmiedmayerlab/grove-design-system";
import { useBlocker } from "@tanstack/react-router";

interface NavigationBlockerProps {
  shouldBlock: boolean;
}

/** Connects the design system's dialog, which knows no router, to the app's router. */
export const NavigationBlocker = ({ shouldBlock }: NavigationBlockerProps) => {
  const { proceed, reset, status } = useBlocker({
    shouldBlockFn: () => shouldBlock,
    withResolver: true,
    enableBeforeUnload: shouldBlock,
  });

  return (
    <NavigationBlockerDialog
      status={status}
      proceed={proceed}
      reset={reset}
      onOpenChange={reset}
    />
  );
};
