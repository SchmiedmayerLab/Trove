//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { notImplementedToast } from "@schmiedmayerlab/grove-design-system";
import {
  HelpCircle,
  MessageCircle,
  PanelLeft,
  type LucideIcon,
} from "lucide-react";
import {
  SidebarGroup,
  SidebarMenu,
  SidebarMenuButton,
  SidebarMenuItem,
  useSidebar,
} from "./Sidebar";

interface NavBarItem {
  id?: string;
  title: string;
  icon?: LucideIcon;
}

const navBarItems: NavBarItem[] = [
  {
    id: "feedback",
    title: "Feedback",
    icon: MessageCircle,
  },
  {
    id: "help",
    title: "Help",
    icon: HelpCircle,
  },
];

export const FooterNav = () => {
  const { toggleSidebar } = useSidebar();

  return (
    <SidebarGroup>
      <SidebarMenu>
        {navBarItems.map((item) => (
          <SidebarMenuItem
            key={item.id}
            onClick={() => {
              notImplementedToast(item.title);
            }}
          >
            <SidebarMenuButton tooltip={item.title}>
              {item.icon && <item.icon />}
              <span>{item.title}</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
        ))}
        <SidebarMenuItem>
          <SidebarMenuButton tooltip="Expand Sidebar" onClick={toggleSidebar}>
            <PanelLeft />
            <span>Collapse</span>
          </SidebarMenuButton>
        </SidebarMenuItem>
      </SidebarMenu>
    </SidebarGroup>
  );
};
