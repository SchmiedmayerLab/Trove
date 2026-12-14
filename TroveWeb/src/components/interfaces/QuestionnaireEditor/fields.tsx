//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useId, type ComponentProps, type ReactNode } from "react";
import { cn } from "@/utils/cn";

export const controlClass =
  "border-border bg-fill-secondary text-text focus-visible:ring-border-focus w-full rounded-md border px-2 py-1.5 text-sm outline-hidden focus-visible:ring-2 disabled:opacity-60";

/** A labelled native control; the label stays next to its control for assistive technology. */
export const LabeledControl = ({
  label,
  hint,
  className,
  children,
}: {
  label: ReactNode;
  hint?: ReactNode;
  className?: string;
  children: (props: { id: string; "aria-describedby"?: string }) => ReactNode;
}) => {
  const id = useId();
  const hintId = useId();
  return (
    <div className={cn("grid gap-1 text-sm", className)}>
      <label htmlFor={id} className="font-medium">
        {label}
      </label>
      {children({ id, "aria-describedby": hint ? hintId : undefined })}
      {hint ?
        <p id={hintId} className="text-text-secondary text-xs">
          {hint}
        </p>
      : null}
    </div>
  );
};

export const NativeSelect = ({
  className,
  ...props
}: ComponentProps<"select">) => (
  <select className={cn(controlClass, className)} {...props} />
);

export const TextInput = ({ className, ...props }: ComponentProps<"input">) => (
  <input className={cn(controlClass, className)} {...props} />
);

/** Text in a language other than the interface's, with its own direction. */
export const LanguageText = ({
  language,
  direction,
  children,
  className,
}: {
  language?: string;
  direction: "ltr" | "rtl";
  children: ReactNode;
  className?: string;
}) => (
  <span lang={language} dir={direction} className={className}>
    {children}
  </span>
);
