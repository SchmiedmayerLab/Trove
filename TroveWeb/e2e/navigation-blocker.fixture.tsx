// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Toaster } from "@schmiedmayerlab/grove-design-system";
import {
  QueryClient,
  QueryClientProvider,
  useQuery,
} from "@tanstack/react-query";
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
import { useForm } from "react-hook-form";
import {
  studyResponseQueryOptions,
  useUpdateStudyMutation,
} from "@/lib/queries/study";
import { ComponentPageShell } from "@/routes/~(dashboard)/~$group/~$study/~configuration/~components/components/ComponentPageShell";

const studyId = "41fb8aea-302b-4657-9cb2-200000000001";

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

/** A study form with the save wiring of the configuration pages, in a plain layout. */
const StudyPage = () => {
  useQuery(studyResponseQueryOptions({ studyId }));
  const mutation = useUpdateStudyMutation();
  const form = useForm({ defaultValues: { icon: "" } });
  const onSubmit = form.handleSubmit((data) =>
    mutation.mutate(
      { path: { studyId }, headers: { "If-Match": '"1"' }, body: data },
      { onSuccess: () => form.reset(data) },
    ),
  );
  return (
    <ComponentPageShell
      form={{ formState: { isDirty: form.formState.isDirty } }}
      mutation={mutation}
      onSubmit={() => void onSubmit()}
      layout={Layout}
    >
      <input aria-label="Icon" {...form.register("icon")} />
    </ComponentPageShell>
  );
};

const rootRoute = createRootRoute();
const router = createRouter({
  routeTree: rootRoute.addChildren([
    createRoute({
      getParentRoute: () => rootRoute,
      path: "/",
      component: StudyPage,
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
    <Toaster />
  </QueryClientProvider>,
);
