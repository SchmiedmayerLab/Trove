//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import type { ComponentProps, ReactNode } from "react";
import { cn } from "@/utils/cn";

export const Card = ({ className, ...props }: ComponentProps<"div">) => {
  return (
    <div
      className={cn(
        "[--card-padding:--spacing(5)]",
        "bg-layer flex w-full flex-col rounded-xl border",
        "bg-clip-padding",
        "shadow-lg/3",
        className,
      )}
      {...props}
    />
  );
};

interface CardHeaderProps extends Omit<ComponentProps<"div">, "title"> {
  title: ReactNode;
  description: ReactNode;
}

export const CardHeader = ({
  title,
  description,
  className,
  children,
  ...props
}: CardHeaderProps) => {
  return (
    <div
      className={cn(
        "flex w-full flex-wrap items-center justify-between gap-x-4 gap-y-3 border-b p-(--card-padding)",
        className,
      )}
      {...props}
    >
      <div className="min-w-0 flex-1 basis-40">
        <h2 className="text-text">{title}</h2>
        <p className="text-text-tertiary text-sm">{description}</p>
      </div>
      <div className="empty:hidden">{children}</div>
    </div>
  );
};
