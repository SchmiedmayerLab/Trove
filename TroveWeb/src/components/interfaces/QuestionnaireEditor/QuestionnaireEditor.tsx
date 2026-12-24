//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  createEditorStore,
  itemAtPath,
  itemPathOf,
} from "@schmiedmayerlab/anvil-core";
import { AnvilEditor, type ExternalIssues } from "@schmiedmayerlab/anvil-react";
import "@schmiedmayerlab/anvil-react/styles.css";
import {
  Button,
  Input,
  Tabs,
  TabsContent,
  TabsList,
  TabsTrigger,
} from "@schmiedmayerlab/grove-design-system";
import { useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type { ValidationDiagnostic } from "@/lib/api/generated/types.gen";
import {
  isLanguageTag,
  languageLabel,
  languageTagHint,
} from "@/lib/languageTags";
import { questionnaireChanges } from "@/lib/questionnaire/changes";
import type { ItemPosition } from "@/lib/questionnaire/items";
import {
  isJsonObject,
  parseJson,
  replaceJsonDocument,
  withMember,
  type JsonObject,
} from "@/lib/questionnaire/json";
import {
  resourceLanguages,
  sameLanguage,
} from "@/lib/questionnaire/translations";
import { LabeledControl, NativeSelect } from "./fields";
import { TranslationTable } from "./TranslationTable";

/** The parsed resource, or why the visual editor cannot show it. */
export const readQuestionnaire = (
  text: string,
): { root: JsonObject } | { problem: string } => {
  if (text.trim() === "") return { problem: "empty" };
  let value;
  try {
    value = parseJson(text, { rejectDuplicateKeys: true });
  } catch {
    return { problem: "The JSON cannot be read. Fix it in the JSON view." };
  }
  if (!isJsonObject(value) || value.resourceType !== "Questionnaire") {
    return {
      problem: "The JSON is not a FHIR Questionnaire. Fix it in the JSON view.",
    };
  }
  return { root: value };
};

const emptyQuestionnaire = (language: string) =>
  `${JSON.stringify({ resourceType: "Questionnaire", language, status: "draft" }, null, 2)}\n`;

const LanguageBar = ({
  languages,
  sourceLanguage,
  language,
  onSelect,
  onSetSource,
}: {
  languages: string[];
  sourceLanguage: string | undefined;
  language: string;
  onSelect: (language: string) => void;
  onSetSource: (language: string) => void;
}) => {
  const [newLanguage, setNewLanguage] = useState("");
  const valid = isLanguageTag(newLanguage);
  const known = languages.some((tag) => sameLanguage(tag, newLanguage));
  let hint;
  if (newLanguage !== "" && !valid) hint = languageTagHint;
  else if (known) hint = "The questionnaire already has this language.";
  return (
    <div className="flex flex-wrap items-end gap-3">
      {languages.length > 0 && (
        <LabeledControl label="Editing language" className="w-56">
          {(props) => (
            <NativeSelect
              {...props}
              value={language}
              onChange={(event) => onSelect(event.target.value)}
            >
              {languages.map((tag) => (
                <option key={tag} value={tag}>
                  {tag === sourceLanguage ?
                    `${languageLabel(tag)}, source`
                  : languageLabel(tag)}
                </option>
              ))}
            </NativeSelect>
          )}
        </LabeledControl>
      )}
      <div className="flex items-end gap-2">
        <LabeledControl
          label={
            sourceLanguage === undefined ? "Source language" : (
              "Add a translation language"
            )
          }
          hint={hint}
          className="w-56"
        >
          {(props) => (
            <Input
              {...props}
              value={newLanguage}
              placeholder="e.g. de, zh-Hant, pt-BR"
              aria-invalid={newLanguage !== "" && !valid}
              onChange={(event) => setNewLanguage(event.target.value.trim())}
            />
          )}
        </LabeledControl>
        <Button
          type="button"
          size="sm"
          variant="outlineBg"
          disabled={!valid}
          onClick={() => {
            if (sourceLanguage === undefined) onSetSource(newLanguage);
            else
              onSelect(
                languages.find((tag) => sameLanguage(tag, newLanguage)) ??
                  newLanguage,
              );
            setNewLanguage("");
          }}
        >
          {sourceLanguage === undefined ? "Set" : "Add"}
        </Button>
      </div>
    </div>
  );
};

interface QuestionnaireEditorProps {
  text: string;
  savedText?: string;
  onChange: (text: string) => void;
  jsonView: ReactNode;
  reveal?: { position?: ItemPosition; nonce: number; range?: [number, number] };
  findings?: readonly ValidationDiagnostic[];
}

const editorFor = (text: string) => {
  try {
    return { text, store: createEditorStore(text) };
  } catch {
    return { text, store: undefined };
  }
};

/** Anvil edits the resource while Trove retains the form value and saved revision. */
export const QuestionnaireEditor = ({
  text,
  savedText,
  onChange,
  jsonView,
  reveal,
  findings,
}: QuestionnaireEditorProps) => {
  const [editor, setEditor] = useState(() => editorFor(text));
  const [tab, setTab] = useState("items");
  const [seenReveal, setSeenReveal] = useState<number>();
  const [addedLanguages, setAddedLanguages] = useState<string[]>([]);
  const [chosenLanguage, setChosenLanguage] = useState<string>();
  const { store } = editor;

  if (editor.text !== text) {
    // The form echoes Anvil's exact text. Keep the store and history for that echo.
    setEditor(store?.text() === text ? { text, store } : editorFor(text));
  }
  const itemsRef = useRef<HTMLDivElement>(null);
  const jsonRef = useRef<HTMLDivElement>(null);
  const revealInItems = Boolean(
    store &&
    reveal?.position &&
    itemAtPath(store.getState().document, reveal.position),
  );
  if (reveal && reveal.nonce !== seenReveal) {
    setSeenReveal(reveal.nonce);
    setTab(revealInItems ? "items" : "json");
  }
  useEffect(() => {
    if (!reveal) return;
    if (revealInItems && store && reveal.position)
      store.selectPath(reveal.position);
    let frame = requestAnimationFrame(() => {
      if (!revealInItems) {
        const textarea = jsonRef.current?.querySelector("textarea");
        textarea?.focus();
        if (reveal.range) textarea?.setSelectionRange(...reveal.range);
        return;
      }
      // The outline expands a selected item's ancestors on the next render.
      frame = requestAnimationFrame(() => {
        itemsRef.current
          ?.querySelector<HTMLElement>(
            '[role="treeitem"][aria-selected="true"]',
          )
          ?.focus();
      });
    });
    return () => cancelAnimationFrame(frame);
  }, [store, reveal, revealInItems]);

  const read = useMemo(() => readQuestionnaire(text), [text]);
  const root = "root" in read ? read.root : undefined;
  const sourceLanguage =
    typeof root?.language === "string" ? root.language : undefined;
  const languages = useMemo(() => {
    const found = root ? resourceLanguages(root) : [];
    for (const tag of addedLanguages) {
      if (!found.some((existing) => sameLanguage(existing, tag)))
        found.push(tag);
    }
    return found;
  }, [root, addedLanguages]);
  const language =
    (chosenLanguage &&
      languages.find((tag) => sameLanguage(tag, chosenLanguage))) ??
    sourceLanguage ??
    languages.at(0) ??
    "";
  const changes = useMemo(() => {
    if (!root || savedText === undefined || savedText === text)
      return undefined;
    const saved = readQuestionnaire(savedText);
    return "root" in saved ? questionnaireChanges(saved.root, root) : undefined;
  }, [root, savedText, text]);

  const externalIssues = useMemo<ExternalIssues | undefined>(() => {
    if (!store || !findings || text !== savedText || store.text() !== text)
      return undefined;
    return {
      store,
      revision: store.getState().revision,
      issues: findings.map((finding) => {
        const position = itemPathOf(finding.path);
        return {
          severity:
            finding.severity === "information" ? "info" : finding.severity,
          source: finding.source,
          code: finding.rule,
          path: finding.path,
          message: finding.message,
          itemPath: position ? [...position] : undefined,
        };
      }),
    };
  }, [store, findings, text, savedText]);

  const write = (next: JsonObject) => {
    const exact = replaceJsonDocument(text, next);
    onChange(exact);
  };
  const selectLanguage = (tag: string) => {
    if (!languages.some((existing) => sameLanguage(existing, tag))) {
      setAddedLanguages((current) => [...current, tag]);
    }
    setChosenLanguage(tag);
    setTab("translations");
  };

  return (
    <div className="grid gap-4">
      {(root !== undefined || text.trim() === "") && (
        <LanguageBar
          languages={languages}
          sourceLanguage={sourceLanguage}
          language={language}
          onSelect={selectLanguage}
          onSetSource={(tag) =>
            root ?
              write(withMember(root, "language", tag, "resourceType"))
            : onChange(emptyQuestionnaire(tag))
          }
        />
      )}
      {changes &&
        (changes.wording.length > 0 || changes.structure.length > 0) && (
          <section
            aria-label="Unsaved changes"
            className="grid gap-2 text-sm sm:grid-cols-2"
          >
            <div>
              <h3 className="font-medium">Unsaved wording changes</h3>
              {changes.wording.length > 0 ?
                <ul className="list-disc ps-5">
                  {changes.wording.map((line) => (
                    <li key={line}>{line}</li>
                  ))}
                </ul>
              : <p className="text-text-secondary">None</p>}
            </div>
            <div>
              <h3 className="font-medium">
                Unsaved structure and condition changes
              </h3>
              {changes.structure.length > 0 ?
                <ul className="list-disc ps-5">
                  {changes.structure.map((line) => (
                    <li key={line}>{line}</li>
                  ))}
                </ul>
              : <p className="text-text-secondary">None</p>}
            </div>
          </section>
        )}
      <Tabs value={tab} onValueChange={setTab} className="grid gap-4">
        <TabsList>
          <TabsTrigger value="items">Items</TabsTrigger>
          <TabsTrigger value="translations" disabled={!store}>
            Translations
          </TabsTrigger>
          <TabsTrigger value="json">JSON</TabsTrigger>
        </TabsList>
        <TabsContent value="items" className="min-w-0">
          {store ?
            <div ref={itemsRef}>
              <AnvilEditor
                store={store}
                showJsonPanel={false}
                onChange={() => onChange(store.text())}
                externalIssues={externalIssues}
              />
            </div>
          : <p className="text-sm">
              {"problem" in read && read.problem === "empty" ?
                "Set a source language to start, or upload a Questionnaire in the JSON tab."
              : "Open the JSON tab to correct the questionnaire before editing its items."
              }
            </p>
          }
        </TabsContent>
        <TabsContent value="translations">
          {root && (
            <TranslationTable
              key={language}
              root={root}
              language={language}
              sourceLanguage={sourceLanguage}
              languages={languages}
              onChange={write}
            />
          )}
        </TabsContent>
        <TabsContent value="json" forceMount hidden={tab !== "json"}>
          <div ref={jsonRef}>{jsonView}</div>
        </TabsContent>
      </Tabs>
    </div>
  );
};
