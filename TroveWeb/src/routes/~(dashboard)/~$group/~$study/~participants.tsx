//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createFileRoute } from "@tanstack/react-router";
import { StudyParticipants } from "@/components/interfaces/StudyData/StudyParticipants";

const ParticipantsRoute = () => {
  const params = Route.useParams();
  return <StudyParticipants groupId={params.group} studyId={params.study} />;
};

export const Route = createFileRoute("/(dashboard)/$group/$study/participants")(
  {
    component: ParticipantsRoute,
  },
);
