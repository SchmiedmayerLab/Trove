//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createContext } from "react";

/** Whether the enclosing form is being saved; a disabled fieldset does not reach contenteditable editors. */
export const IsSavingContext = createContext(false);
