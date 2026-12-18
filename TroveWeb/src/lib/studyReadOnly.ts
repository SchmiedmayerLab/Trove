// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { createContext, use } from "react";

/** True inside a study page shown to a caller without edit access, where save controls are hidden. */
export const StudyReadOnlyContext = createContext(false);

export const useStudyReadOnly = () => use(StudyReadOnlyContext);
