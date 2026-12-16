//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import type { ReactNode } from "react";
import { Header } from "../interfaces/Header/Header";
import { AppSidebar } from "../interfaces/Sidebar/AppSidebar";
import { SidebarInset, SidebarProvider } from "../interfaces/Sidebar/Sidebar";

interface DashboardLayoutProps {
  children: ReactNode;
}

export const DashboardLayout = ({ children }: DashboardLayoutProps) => {
  return (
    <SidebarProvider className="flex min-h-[calc(100svh-var(--development-preview-height,0px))] flex-col">
      <Header />
      <div className="flex flex-1">
        <AppSidebar className="top-(--header-height) !h-[calc(100svh-var(--header-height)-var(--development-preview-height,0px))]" />
        <SidebarInset className="isolate pt-(--header-height)">
          {children}
        </SidebarInset>
      </div>
    </SidebarProvider>
  );
};
