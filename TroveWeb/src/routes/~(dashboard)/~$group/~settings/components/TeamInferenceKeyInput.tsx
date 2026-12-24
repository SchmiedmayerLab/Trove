// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import { Input } from "@schmiedmayerlab/grove-design-system";
import { type RefObject, useCallback } from "react";

export const TeamInferenceKeyInput = ({
  id,
  inputRef,
  disabled,
}: {
  id: string;
  inputRef: RefObject<HTMLInputElement | null>;
  disabled: boolean;
}) => {
  const attach = useCallback(
    (input: HTMLInputElement | null) => {
      inputRef.current = input;
      if (!input) return;
      return () => {
        input.value = "";
        inputRef.current = null;
      };
    },
    [inputRef],
  );

  return (
    <Input
      id={id}
      ref={attach}
      type="password"
      autoComplete="off"
      spellCheck={false}
      autoCapitalize="none"
      dir="ltr"
      required
      maxLength={4096}
      pattern={"[\\x21-\\x7e]+"}
      disabled={disabled}
    />
  );
};
