// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { createRoot } from "react-dom/client";
import { ParticipantStatusPanel } from "@/components/interfaces/StudyData/ParticipantStatusPanel";
import "@/lib/api/client";

const studyId = "51fb8aea-302b-4657-9cb2-200000000001";

createRoot(document.body).render(
  <QueryClientProvider client={new QueryClient()}>
    <ParticipantStatusPanel studyId={studyId} />
  </QueryClientProvider>,
);
