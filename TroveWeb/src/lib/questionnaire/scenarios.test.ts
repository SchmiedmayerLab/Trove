// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { readdirSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import {
  computeEnabled,
  createEditorStore,
  validateQuestionnaire,
  walkItems,
  type EditorItem,
  type PreviewAnswer,
  type Questionnaire,
} from "@schmiedmayerlab/anvil-core";
import { describe, expect, it } from "vitest";
import {
  zQuestionnaireCondition,
  zQuestionnaireGraphEdge,
  zQuestionnaireScenarioConditionResult,
  zQuestionnaireGraphNode,
  zQuestionnaireScenarioInput,
  zQuestionnaireScenarioItem,
  zQuestionnaireScenarioItemState,
  zQuestionnaireScenarioResult,
  zValidationDiagnostic,
} from "@/lib/api/generated/zod.gen";
import { questionnaireDiagnosticLocations } from "@/lib/validationDiagnostics";
import {
  flattenItems,
  itemAt,
  itemPath,
  linkIdOf,
  positionOfPath,
} from "./items";
import { isJsonObject } from "./json";

// The fixtures the Swift scenario evaluator tests read, shared with the web consumers.
const directory = resolve(
  import.meta.dirname,
  "../../../../TroveAPI/Tests/Fixtures/questionnaire-scenarios",
);

interface ScenarioAnswer {
  [key: string]: unknown;
  item?: ScenarioItem[];
}
interface ScenarioItem {
  linkId: string;
  answer?: ScenarioAnswer[];
  item?: ScenarioItem[];
}
interface Diagnostic {
  severity: string;
  rule: string;
  path: string;
}
interface Fixture {
  name: string;
  evaluator: string;
  questionnaire: Questionnaire;
  request: { scenarios: Array<{ name: string; item: ScenarioItem[] }> };
  expected: {
    graph: { complete: boolean; diagnostics?: Diagnostic[] };
    scenarios: Array<{
      name: string;
      complete: boolean;
      items: Array<{ path: string; state: string; reason?: string }>;
      diagnostics?: Diagnostic[];
    }>;
  };
}

const fixtures: Fixture[] = readdirSync(directory)
  .filter((file) => file.endsWith(".json"))
  .sort((left, right) => left.localeCompare(right))
  .map((file) => ({
    name: file,
    ...(JSON.parse(readFileSync(resolve(directory, file), "utf8")) as Omit<
      Fixture,
      "name"
    >),
  }));

const diagnosticsOf = (fixture: Fixture) => [
  ...(fixture.expected.graph.diagnostics ?? []),
  ...fixture.expected.scenarios.flatMap(
    (scenario) => scenario.diagnostics ?? [],
  ),
];

/** The preview's answers by linkId, taken from a scenario's response items. */
const previewAnswers = (items: ScenarioItem[]) => {
  const answers = new Map<string, PreviewAnswer[]>();
  const visit = (entries: ScenarioItem[]) => {
    for (const entry of entries) {
      for (const answer of entry.answer ?? []) {
        const [key, value] =
          Object.entries(answer).find(([member]) =>
            member.startsWith("value"),
          ) ?? [];
        if (key) {
          const list = answers.get(entry.linkId) ?? [];
          list.push({ type: key.slice("value".length), value });
          answers.set(entry.linkId, list);
        }
        visit(answer.item ?? []);
      }
      visit(entry.item ?? []);
    }
  };
  visit(items);
  return answers;
};

/** Editor item uids by the FHIRPath the scenario results use. */
const uidsByPath = (items: readonly EditorItem[]) => {
  const paths = new Map<string, string>();
  walkItems(items, (item, _parent, position) => {
    paths.set(itemPath(position), item.uid);
    return undefined;
  });
  return paths;
};

describe("questionnaire scenario fixtures", () => {
  it("covers the fixtures of the shared matrix", () => {
    expect(fixtures.map((fixture) => fixture.name)).toEqual([
      "answer-findings.json",
      "broken-conditions.json",
      "coding-systems.json",
      "dependency-cycles.json",
      "exists-and-equality.json",
      "expressions.json",
      "nested-all-any.json",
      "repeat-axes.json",
      "repeat-context.json",
      "typed-comparisons.json",
    ]);
    for (const fixture of fixtures) {
      expect(fixture.evaluator).toBe("trove-questionnaire-scenarios-2");
    }
  });

  describe.each(fixtures)("$name", (fixture) => {
    const text = `${JSON.stringify(fixture.questionnaire, null, 2)}\n`;

    it("is a request the generated TypeScript contract accepts", () => {
      expect(
        zQuestionnaireScenarioInput.safeParse(fixture.request).success,
      ).toBe(true);
    });

    it("lists results and findings in the shape of the generated report contract", () => {
      // The fixtures list a subset of each report: findings without messages, results without
      // every member. Each listed member is checked against the generated schema, and a member
      // the schema does not define fails.
      const graph = fixture.expected.graph as Record<string, unknown>;
      const finding = zValidationDiagnostic
        .pick({ severity: true, source: true, rule: true, path: true })
        .partial({ source: true })
        .strict();
      const state = zQuestionnaireScenarioItemState
        .partial()
        .extend({
          conditions: zQuestionnaireScenarioConditionResult
            .partial()
            .strict()
            .array()
            .optional(),
        })
        .strict();
      const edgeSchema = zQuestionnaireGraphEdge
        .extend({
          condition: zQuestionnaireCondition.partial().strict().optional(),
        })
        .strict();
      expect(typeof graph.complete).toBe("boolean");
      for (const entry of diagnosticsOf(fixture))
        expect(finding.safeParse(entry).success, entry.path).toBe(true);
      for (const node of (graph.nodes ?? []) as unknown[])
        expect(zQuestionnaireGraphNode.strict().safeParse(node).success).toBe(
          true,
        );
      for (const edge of (graph.edges ?? []) as unknown[])
        expect(edgeSchema.safeParse(edge).success).toBe(true);
      for (const scenario of fixture.expected.scenarios) {
        const result = scenario as unknown as Record<string, unknown>;
        expect(
          zQuestionnaireScenarioResult
            .pick({ name: true, complete: true })
            .safeParse(result).success,
        ).toBe(true);
        for (const item of scenario.items)
          expect(state.safeParse(item).success, item.path).toBe(true);
        expect(
          zQuestionnaireScenarioItem.array().safeParse(result.response ?? [])
            .success,
        ).toBe(true);
      }
    });

    it("pairs every result and finding with its item in the questionnaire", () => {
      const root: unknown = JSON.parse(text);
      if (!isJsonObject(root)) throw new Error("A fixture is a JSON object.");
      const items = new Set(flattenItems(root).map((entry) => entry.path));
      const locate = questionnaireDiagnosticLocations(text);
      for (const scenario of fixture.expected.scenarios) {
        for (const result of scenario.items) {
          expect(items, result.path).toContain(result.path);
        }
      }
      for (const diagnostic of diagnosticsOf(fixture)) {
        // A finding can name an element the item lacks, such as a missing enableBehavior;
        // the web then reveals the item that holds it.
        const position = positionOfPath(diagnostic.path);
        if (!position) continue;
        expect(items, diagnostic.path).toContain(itemPath(position));
        expect(locate?.(itemPath(position)), diagnostic.path).toBeDefined();
      }
    });
  });

  // The editor preview evaluates conditions with Anvil. It has no notEvaluated state, so items
  // the server leaves notEvaluated are skipped. It also does not
  // evaluate repeat instances separately, and differs from the server for items beneath an
  // unanswered question, unanswered "!=" conditions, codings without a system and integer
  // against decimal comparisons, so those fixtures are not compared here.
  it("decides every evaluated item in the editor preview like the server", () => {
    const agreeing = fixtures.filter((fixture) =>
      [
        "answer-findings.json",
        "broken-conditions.json",
        "dependency-cycles.json",
        "expressions.json",
        "nested-all-any.json",
      ].includes(fixture.name),
    );
    expect(agreeing).toHaveLength(5);
    const compared = new Map<string, number>();
    for (const fixture of agreeing) {
      const store = createEditorStore(JSON.stringify(fixture.questionnaire));
      const { items } = store.getState().document;
      const uids = uidsByPath(items);
      fixture.request.scenarios.forEach((scenario, index) => {
        const enabled = computeEnabled(items, previewAnswers(scenario.item));
        const expected = fixture.expected.scenarios.at(index);
        if (!expected)
          throw new Error(`${fixture.name} lacks ${scenario.name}.`);
        expect(expected.name).toBe(scenario.name);
        for (const result of expected.items) {
          if (result.state === "notEvaluated") continue;
          const uid = uids.get(result.path);
          expect(uid, `${fixture.name} ${result.path}`).toBeDefined();
          compared.set(fixture.name, (compared.get(fixture.name) ?? 0) + 1);
          expect(
            uid !== undefined && enabled.has(uid) ? "enabled" : "disabled",
            `${fixture.name} ${scenario.name} ${result.path}`,
          ).toBe(result.state);
        }
      });
    }
    expect(Object.fromEntries(compared)).toEqual({
      "answer-findings.json": 8,
      "broken-conditions.json": 12,
      "dependency-cycles.json": 2,
      "expressions.json": 5,
      "nested-all-any.json": 27,
    });
  });

  it("reports expressions as not evaluated on paths the web can locate", () => {
    const fixture = fixtures.find((entry) => entry.name === "expressions.json");
    if (!fixture) throw new Error("The expressions fixture is missing.");
    expect(fixture.expected.graph.complete).toBe(false);
    const text = `${JSON.stringify(fixture.questionnaire, null, 2)}\n`;
    const locate = questionnaireDiagnosticLocations(text);
    const expressions = (fixture.expected.graph.diagnostics ?? []).filter(
      (diagnostic) => diagnostic.rule === "expression-not-evaluated",
    );
    expect(expressions.length).toBeGreaterThan(0);
    for (const diagnostic of expressions) {
      const position = positionOfPath(diagnostic.path);
      const located =
        locate?.(diagnostic.path) ??
        (position ? locate?.(itemPath(position)) : undefined);
      expect(located, diagnostic.path).toBeDefined();
    }
  });

  it("keeps dangling condition references visible in the editor's findings", () => {
    const fixture = fixtures.find(
      (entry) => entry.name === "broken-conditions.json",
    );
    if (!fixture) throw new Error("The broken conditions fixture is missing.");
    // References to a linkId the questionnaire does not have; an ambiguous one is a separate finding.
    const root: unknown = JSON.parse(JSON.stringify(fixture.questionnaire));
    if (!isJsonObject(root)) throw new Error("A fixture is a JSON object.");
    const linkIds = new Set(
      flattenItems(root).map((entry) => linkIdOf(entry.item)),
    );
    const dangling = diagnosticsOf(fixture)
      .filter((diagnostic) => diagnostic.rule === "enable-when-question")
      .map((diagnostic) => diagnostic.path)
      .filter((path) => {
        const item = itemAt(root, positionOfPath(path) ?? []);
        const index = Number(/enableWhen\[(\d+)\]/.exec(path)?.[1]);
        const conditions =
          Array.isArray(item?.enableWhen) ? item.enableWhen : [];
        const condition = conditions[index];
        return (
          isJsonObject(condition) &&
          typeof condition.question === "string" &&
          !linkIds.has(condition.question)
        );
      });
    expect(dangling.length).toBeGreaterThan(0);
    const issues = validateQuestionnaire(fixture.questionnaire)
      .filter((issue) => issue.code === "anvil.enableWhen.unknown-question")
      .map((issue) => issue.path);
    expect(issues).toEqual(expect.arrayContaining(dangling));
  });
});
