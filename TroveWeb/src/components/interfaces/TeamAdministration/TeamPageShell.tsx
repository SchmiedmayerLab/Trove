//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Link, type LinkComponentProps } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { MinimalUserDropdown } from "@/components/interfaces/Header/MinimalUserDropdown";

interface TeamPageShellProps {
  title: ReactNode;
  description?: ReactNode;
  back: Pick<LinkComponentProps, "to" | "params"> & { label: string };
  children: ReactNode;
}

/** The frame of the team and platform administration pages, as on the team inference settings page. */
export const TeamPageShell = ({
  title,
  description,
  back: { label, ...link },
  children,
}: TeamPageShellProps) => (
  <div className="min-w-0">
    <header className="bg-bg-secondary border-border-secondary [&_button]:text-text! [&_button:hover]:bg-bg-secondary-hover! sticky top-0 z-10 flex min-h-(--header-height) items-center justify-between gap-2 border-b px-4">
      <Link
        {...link}
        preload={false}
        className="text-text hover:bg-layer rounded-md px-3 py-2 text-sm font-medium focus-visible:outline-2 focus-visible:outline-offset-2"
      >
        {label}
      </Link>
      <MinimalUserDropdown />
    </header>
    {/* Addresses and names can be long and without a space; they break anywhere instead of widening the page. */}
    <main className="mx-auto grid w-full max-w-3xl gap-6 px-4 py-8 wrap-anywhere sm:px-6">
      <div className="grid gap-1">
        <h1 className="text-text text-xl font-medium">{title}</h1>
        {description !== undefined && (
          <p className="text-text-tertiary text-sm text-pretty">
            {description}
          </p>
        )}
      </div>
      {children}
    </main>
  </div>
);
