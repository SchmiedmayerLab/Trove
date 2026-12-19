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
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@schmiedmayerlab/grove-design-system";
import { Link } from "@tanstack/react-router";
import { Layers2, ListTree, LogOut, User, Users } from "lucide-react";
import { useAuth } from "@/lib/auth/AuthProvider";
import { notImplementedToast } from "@/utils/notImplementedToast";
import { UserAvatar } from "./UserAvatar";
import { UserDropdownSkeleton } from "./UserDropdownSkeleton";

export const UserDropdown = () => {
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
          className="size-8 rounded-md"
          aria-label="User menu"
        >
          <UserAvatar user={user} />
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent
        className="min-w-60! rounded-lg"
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
            <div>
              <div className="text-sm">{user.name}</div>
              <div className="text-text-tertiary text-xs">{user.email}</div>
            </div>
          </div>
        </DropdownMenuLabel>
        <DropdownMenuSeparator />
        <DropdownMenuGroup>
          <DropdownMenuItem
            onSelect={() => {
              notImplementedToast("Managing profile settings");
            }}
          >
            <User className="size-3.5 opacity-80" />
            Profile settings
          </DropdownMenuItem>
          <DropdownMenuItem
            onSelect={() => {
              notImplementedToast("Viewing keyboard shortcuts");
            }}
          >
            <Layers2 className="size-3.5 opacity-80" />
            Shortcuts
          </DropdownMenuItem>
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
        </DropdownMenuGroup>
        <DropdownMenuSeparator />
        <DropdownMenuItem onClick={logout}>
          <LogOut className="size-3.5 opacity-80" />
          Sign out
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  );
};
