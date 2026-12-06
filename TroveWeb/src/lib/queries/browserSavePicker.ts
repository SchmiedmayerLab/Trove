// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

type SavePicker = (options: {
  suggestedName: string;
  types: Array<{ description: string; accept: Record<string, string[]> }>;
}) => Promise<FileSystemFileHandle>;

export const browserSavePicker = (): SavePicker | undefined =>
  typeof window === "undefined" ? undefined : (
    (window as Window & { showSaveFilePicker?: SavePicker }).showSaveFilePicker
  );
