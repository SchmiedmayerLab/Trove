//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Input } from "@schmiedmayerlab/grove-design-system";
import { type ComponentProps, useLayoutEffect, useRef, useState } from "react";
import { cn } from "@/utils/cn";

export interface TimeInputValue {
  hours: number;
  minutes: number;
}

export interface TimeInputProps extends Omit<
  ComponentProps<typeof Input>,
  "type" | "value" | "defaultValue" | "onChange" | "step" | "ref"
> {
  /** The time to show; `null` keeps what the field holds, such as a partly cleared time. */
  value?: TimeInputValue | null;
  onChange: (value: TimeInputValue | undefined) => void;
}

const pad = (value: number) => value.toString().padStart(2, "0");

/** Parses a native time input value, `HH:MM` or `HH:MM:SS`, to hours and minutes. */
export const parseTime = (text: string): TimeInputValue | undefined => {
  const match = /^(\d{2}):(\d{2})(?::\d{2}(?:\.\d+)?)?$/.exec(text);
  if (!match) return undefined;
  const hours = Number(match[1]);
  const minutes = Number(match[2]);
  return hours <= 23 && minutes <= 59 ? { hours, minutes } : undefined;
};

/**
 * A time of day at minute precision. The native time field combines hour and
 * minute segments, which the keyboard edits directly; it opens no popover.
 *
 * Writing an empty value back while a segment is cleared makes Firefox clear
 * the other segments, so the field is uncontrolled and only receives complete
 * times; the parent cannot clear it after mount. `aria-invalid` shows a
 * destructive border.
 */
export const TimeInput = ({
  value,
  onChange,
  className,
  ...props
}: TimeInputProps) => {
  const text = value ? `${pad(value.hours)}:${pad(value.minutes)}` : "";
  const [initialText] = useState(text);
  const ref = useRef<HTMLInputElement>(null);
  useLayoutEffect(() => {
    if (ref.current && text && ref.current.value !== text)
      ref.current.value = text;
  }, [text]);
  return (
    <Input
      ref={ref}
      type="time"
      step={60}
      className={cn("aria-invalid:border-destructive w-full", className)}
      defaultValue={initialText}
      onChange={(event) => onChange(parseTime(event.target.value))}
      {...props}
    />
  );
};
