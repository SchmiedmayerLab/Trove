// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { SaveButton } from "@schmiedmayerlab/grove-design-system";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  Link,
  RouterProvider,
} from "@tanstack/react-router";
import type { ReactNode } from "react";
import { createRoot } from "react-dom/client";
import { useQuestionnaireForm } from "@/routes/~(dashboard)/~$group/~$study/~configuration/lib/useQuestionnaireForm";
import { ComponentPageShell } from "@/routes/~(dashboard)/~$group/~$study/~configuration/~components/components/ComponentPageShell";
import { QuestionnaireComponentForm } from "@/routes/~(dashboard)/~$group/~$study/~configuration/~components/components/QuestionnaireComponentForm";

const studyId = "41fb8aea-302b-4657-9cb2-200000000001";
const componentId = "41fb8aea-302b-4657-9cb2-200000000002";
const groupId = "41fb8aea-302b-4657-9cb2-200000000003";

const Layout = ({
  saveButton,
  children,
}: {
  saveButton: ReactNode;
  children: ReactNode;
}) => (
  <main>
    <Link to="/sign-in">Other page</Link>
    {saveButton}
    {children}
  </main>
);

/** The questionnaire page with the save wiring of the component route, in a plain layout. */
const QuestionnairePage = () => {
  const {
    form,
    onSubmit,
    componentData,
    savedRevision,
    visitRef,
    isSaving,
    hasConflict,
    mutation,
  } = useQuestionnaireForm({ studyId, componentId });
  const { isDirty } = form.formState;
  if (!componentData) return <p>Loading questionnaire</p>;
  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={onSubmit}
      layout={Layout}
      editableWhileSaving
      saveButton={
        <SaveButton
          key={`${isDirty}:${mutation.status}`}
          size="sm"
          onClick={onSubmit}
          disabled={isSaving || hasConflict || !isDirty}
          isPending={isSaving}
          isSuccess={mutation.isSuccess && !isSaving && !isDirty}
          isError={mutation.isError}
        />
      }
    >
      <QuestionnaireComponentForm
        form={form}
        onSubmit={onSubmit}
        visitRef={visitRef}
        saved={{
          studyId,
          componentId,
          revision: savedRevision,
          component: componentData,
          groupId,
        }}
      />
    </ComponentPageShell>
  );
};

const rootRoute = createRootRoute();
const router = createRouter({
  routeTree: rootRoute.addChildren([
    createRoute({
      getParentRoute: () => rootRoute,
      path: "/",
      component: QuestionnairePage,
    }),
    createRoute({
      getParentRoute: () => rootRoute,
      path: "/sign-in",
      component: () => <h1>Other page</h1>,
    }),
  ]),
  history: createMemoryHistory({ initialEntries: ["/"] }),
});
const queryClient = new QueryClient({
  defaultOptions: { queries: { retry: false } },
});

createRoot(document.body).render(
  <QueryClientProvider client={queryClient}>
    <RouterProvider router={router} />
  </QueryClientProvider>,
);
