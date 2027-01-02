//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  Dialog,
  DialogClose,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@schmiedmayerlab/grove-design-system";
import { type ReactNode, type RefObject, useRef } from "react";

interface ConfirmActionDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description: ReactNode;
  confirmLabel: string;
  destructive?: boolean;
  isPending?: boolean;
  /** The server's refusal, shown in the dialog and announced. */
  error?: string;
  onConfirm: () => void;
  /** Receives focus when the control that opened the dialog is gone, such as the row of a removed member. */
  fallbackFocusRef?: RefObject<HTMLElement | null>;
}

/**
 * Asks before a change that takes access away. The dialog traps focus while open and returns it to the control
 * that opened it.
 */
export const ConfirmActionDialog = ({
  open,
  onOpenChange,
  title,
  description,
  confirmLabel,
  destructive = false,
  isPending = false,
  error,
  onConfirm,
  fallbackFocusRef,
}: ConfirmActionDialogProps) => {
  // The dialog opens from state, not from a trigger, so it returns focus to the control that opened it itself.
  const openerRef = useRef<HTMLElement | null>(null);
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent
        className="max-h-[calc(100dvh-2rem)] max-w-md overflow-y-auto wrap-anywhere"
        onOpenAutoFocus={() => {
          // Focus has not moved into the dialog yet.
          if (document.activeElement instanceof HTMLElement)
            openerRef.current = document.activeElement;
        }}
        onCloseAutoFocus={(event) => {
          const target = openerRef.current;
          openerRef.current = null;
          // Where a click does not focus buttons, the opener is the page itself.
          const opened = target?.isConnected && target !== document.body;
          const focus = opened ? target : fallbackFocusRef?.current;
          if (focus) {
            event.preventDefault();
            focus.focus();
          }
        }}
      >
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{description}</DialogDescription>
        </DialogHeader>
        {error && (
          <p role="alert" className="text-text-critical pt-4 text-sm">
            {error}
          </p>
        )}
        <DialogFooter>
          <DialogClose asChild>
            <Button variant="outline" size="sm">
              Cancel
            </Button>
          </DialogClose>
          <Button
            variant={destructive ? "destructive" : "default"}
            size="sm"
            isPending={isPending}
            onClick={onConfirm}
          >
            {confirmLabel}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
};
