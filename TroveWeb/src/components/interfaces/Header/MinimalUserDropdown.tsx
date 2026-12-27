//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@schmiedmayerlab/grove-design-system";
import { Link } from "@tanstack/react-router";
import { ListTree, LogOut, Users } from "lucide-react";
import { UserAvatar } from "@/components/interfaces/Header/UserAvatar";
import { UserDropdownSkeleton } from "@/components/interfaces/Header/UserDropdownSkeleton";
import { useAuth } from "@/lib/auth/AuthProvider";

export const MinimalUserDropdown = () => {
  const { user, logout } = useAuth();

  if (!user) {
    return <UserDropdownSkeleton />;
  }

  return (
    <DropdownMenu modal={false}>
      <DropdownMenuTrigger asChild>
        <Button
          variant="ghost"
          size={null}
          className="size-10 rounded-md"
          aria-label="User menu"
        >
          <UserAvatar
            user={user}
            className="text-sm [--avatar-size:--spacing(8)]"
          />
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent
        className="max-w-[calc(100vw-2rem)] min-w-[min(--spacing(60),calc(100vw-2rem))]! rounded-lg wrap-anywhere"
        side="top"
        align="end"
        sideOffset={4}
      >
        <DropdownMenuLabel>
          <div className="flex items-center gap-4 font-normal">
            <UserAvatar
              user={user}
              className="text-sm [--avatar-size:--spacing(8)]"
            />
            <div className="min-w-0">
              <div className="text-sm">{user.name}</div>
              <div className="text-text-tertiary text-xs">{user.email}</div>
            </div>
          </div>
        </DropdownMenuLabel>
        <DropdownMenuSeparator />
        <DropdownMenuItem asChild>
          <Link to="/platform/teams">
            <Users aria-hidden="true" className="size-3.5 opacity-80" />
            Platform teams
          </Link>
        </DropdownMenuItem>
        <DropdownMenuItem asChild>
          <Link to="/platform/inference">
            <ListTree aria-hidden="true" className="size-3.5 opacity-80" />
            Platform inference routes
          </Link>
        </DropdownMenuItem>
        <DropdownMenuItem onClick={logout}>
          <LogOut className="size-3.5 opacity-80" />
          Sign out
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  );
};
