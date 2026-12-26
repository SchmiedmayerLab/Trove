//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { SaveButton } from "@schmiedmayerlab/grove-design-system";
import { createFileRoute } from "@tanstack/react-router";
import { useEffect } from "react";
import { useHotkeys } from "react-hotkeys-hook";
import { NavigationBlocker } from "@/components/interfaces/NavigationBlocker";
import { Card } from "@/components/ui/Card";
import { SavingFieldset } from "@/components/ui/SavingFieldset";
import type { ConsentContent } from "@/lib/api/generated/types.gen";
import { isLanguageTag } from "@/lib/languageTags";
import { useLocale } from "@/lib/locale";
import { useUpdateStudyMutation } from "@/lib/queries/study";
import { ConsentForm } from "./components/ConsentForm";
import { ConsentLayout } from "./components/ConsentLayout";
import { useConsentForm } from "./lib/useConsentForm";

const ConsentRouteComponent = () => {
  const params = Route.useParams();
  const { locale: requestedLocale } = Route.useSearch();
  const navigate = Route.useNavigate();
  const { locale, setLocale } = useLocale();
  // A link selects its document locale once the page has opened, so a refused
  // navigation keeps the locale and the unsaved text of the page it left.
  useEffect(() => {
    if (!requestedLocale) return;
    setLocale(requestedLocale);
    void navigate({
      search: {},
      hash: true,
      replace: true,
      ignoreBlocker: true,
    });
    requestAnimationFrame(() =>
      document.getElementById("consent-document")?.focus(),
    );
  }, [requestedLocale, setLocale, navigate]);
  const { form, getStudySnapshot, getDraftHeaders } = useConsentForm(locale);
  const updateStudy = useUpdateStudyMutation();

  const handleSubmit = form.handleSubmit((data) => {
    if (updateStudy.isPending) return;
    const localeContent: ConsentContent = {
      title: data.title,
      content: data.content,
    };

    updateStudy.mutate(
      {
        path: { studyId: params.study },
        headers: getDraftHeaders(),
        body: {
          consent: { ...getStudySnapshot().consent, [locale]: localeContent },
        },
      },
      {
        onSuccess: (response) => {
          const updated = response.consent[locale];
          form.reset({
            title: updated.title,
            content: updated.content,
          });
        },
      },
    );
  });

  useHotkeys(
    "meta+enter",
    () => void handleSubmit(),
    { enableOnFormTags: ["input", "textarea"] },
    [handleSubmit],
  );

  return (
    <ConsentLayout
      saveButton={
        <SaveButton
          size="sm"
          className="text-sm"
          onClick={handleSubmit}
          isPending={updateStudy.isPending}
          isSuccess={updateStudy.isSuccess}
          isError={updateStudy.isError}
        />
      }
    >
      <SavingFieldset
        className="flex max-w-7xl gap-8 p-6"
        isSaving={updateStudy.isPending}
      >
        <Card className="flex-1">
          <ConsentForm form={form} locale={locale} onSubmit={handleSubmit} />
        </Card>
      </SavingFieldset>
      <NavigationBlocker shouldBlock={form.formState.isDirty} />
    </ConsentLayout>
  );
};

export const Route = createFileRoute(
  "/(dashboard)/$group/$study/configuration/consent",
)({
  validateSearch: (search: Record<string, unknown>): { locale?: string } =>
    typeof search.locale === "string" && isLanguageTag(search.locale) ?
      { locale: search.locale }
    : {},
  component: ConsentRouteComponent,
});
