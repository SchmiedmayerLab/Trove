//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

// Writes the stylesheet and the class names of the Keycloak theme trove with the dashboard's own
// toolchain. The class names of buttons, fields, labels and errors come from the Grove components
// that the dashboard renders, and Tailwind compiles src/styles/keycloak-theme.css with the
// dashboard's configuration, scanning only the theme's templates and properties.
// `npm run build:keycloak-theme` writes the files; `npm run check:keycloak-theme` fails while they
// differ from what it would write.

import { createHash } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import {
  Error as FieldError,
  Input,
  Label,
  LabelContainer,
  Textarea,
  buttonVariance,
  buttonVariants,
  darkTheme,
  lightTheme,
  themeToCSSProperties,
} from "@schmiedmayerlab/grove-design-system";
import { compile, optimize } from "@tailwindcss/node";
import { Scanner } from "@tailwindcss/oxide";
import { type ReactElement, createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { twMerge } from "tailwind-merge";

const web = resolve(import.meta.dirname, "..");
const theme = resolve(
  web,
  "../TroveInfrastructure/infrastructure/base/keycloak/theme/login",
);
const entry = resolve(web, "src/styles/keycloak-theme.css");
const stylesheet = resolve(theme, "resources/css/trove.css");
const properties = resolve(theme, "theme.properties");
const generated =
  "This file is written by TroveWeb/scripts/keycloak-theme.ts. Do not edit it.";
// REUSE-IgnoreStart
const license = [
  "SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)",
  "SPDX-License-Identifier: MIT",
];
// REUSE-IgnoreEnd

/** The class attribute of the first element that a Grove component renders. */
const classOf = (element: ReactElement) => {
  const match = /class="([^"]*)"/.exec(renderToStaticMarkup(element));
  if (!match?.[1])
    throw new Error("A Grove component rendered no class names.");
  return match[1];
};

const button = (variant: keyof typeof buttonVariants.variant) =>
  buttonVariance({ variant, size: "default" });

/** The Grove class names of the dashboard's components, by role in the theme. */
const grove = {
  primary: button("default"),
  outline: button("outline"),
  link: buttonVariants.variant.link,
  labelContainer: classOf(createElement(LabelContainer)),
  label: classOf(createElement(Label)),
  input: classOf(createElement(Input)),
  textarea: classOf(createElement(Textarea)),
  error: classOf(createElement(FieldError, null, "Error")),
};

// The class names that Keycloak's base templates read from theme.properties. Touch screens get 16px
// field text, below which iOS zooms into a focused field.
const fieldText = "pointer-coarse:text-base aria-invalid:border-destructive";
const classes: Record<string, string> = {
  kcFormClass: "flex flex-col",
  kcFormGroupClass: "pb-4",
  kcLabelWrapperClass: grove.labelContainer,
  kcLabelClass: grove.label,
  kcInputClass: twMerge(grove.input, fieldText),
  kcTextareaClass: twMerge(grove.textarea, fieldText),
  kcInputGroup: "input-group flex",
  kcInputErrorMessageClass: twMerge(grove.error, "block"),
  kcInputHelperTextBeforeClass: "text-muted-foreground mt-1.5 text-xs",
  kcInputHelperTextAfterClass: "text-muted-foreground mt-1.5 text-xs",
  kcFormPasswordVisibilityButtonClass: twMerge(
    grove.outline,
    "shrink-0 rounded-s-none border-s-0",
  ),
  kcFormPasswordVisibilityIconShow: "icon icon-show",
  kcFormPasswordVisibilityIconHide: "icon icon-hide",
  kcFormOptionsClass:
    "flex flex-wrap items-center justify-between gap-3 text-sm",
  kcFormButtonsClass: "flex flex-col gap-3",
  kcFormButtonsWrapperClass: "flex flex-col gap-3",
  kcButtonPrimaryClass: grove.primary,
  kcButtonDefaultClass: grove.outline,
  kcButtonSecondaryClass: grove.outline,
  kcButtonBlockClass: "w-full",
  kcFormSocialAccountSectionClass: "flex flex-col gap-3 text-center",
  kcFormSocialAccountListClass: "flex flex-col gap-2",
  kcFormSocialAccountListButtonClass: twMerge(grove.outline, "w-full"),
  kcFormSocialAccountListButtonDisabledClass: "pointer-events-none opacity-50",
  kcSelectAuthListClass: "flex flex-col gap-2",
  kcSelectAuthListItemClass: twMerge(
    grove.outline,
    "h-auto w-full justify-start py-3 text-start whitespace-normal",
  ),
  kcSelectAuthListItemHeadingClass: "text-text font-medium",
  kcSelectAuthListItemDescriptionClass: "text-muted-foreground text-sm",
  kcLoginOTPListClass: "flex flex-col gap-2",
  kcLoginOTPListItemHeaderClass: twMerge(
    grove.outline,
    "h-auto w-full justify-start",
  ),
  kcLocaleMainClass: "absolute end-4 top-4",
  kcLocaleListClass: "locale-list",
  kcLocaleItemClass: "hover:bg-accent block rounded-sm px-2 py-1.5",
  kcRecoveryCodesList: "rounded-md border px-4 py-3 font-mono",
  kcRecoveryCodesActions: "flex flex-col gap-3",
  kcRecoveryCodesWarning:
    "border-warning bg-warning/10 rounded-md border px-4 py-3",
  // The theme's own templates read these.
  troveLinkClass: grove.link,
};

/** Declarations of a Grove theme, which GroveProvider sets on its element in the dashboard. */
const groveTheme = (theme: typeof lightTheme, colorScheme: string) =>
  [
    ...Object.entries(themeToCSSProperties(theme)).map(
      ([name, value]) => `${name}: ${value};`,
    ),
    `color-scheme: ${colorScheme};`,
  ].join("\n");

/** The theme's stylesheet: the entry with a link rule for the base templates' links and Grove's themes, compiled by Tailwind. */
const buildStylesheet = async () => {
  const input = `${await readFile(entry, "utf8")}
@layer components {
  .link,
  #kc-content a:not([class]),
  .pf-c-button.pf-m-link {
    @apply ${grove.link};
  }
  /* The front-channel logout page of the base theme. */
  .btn.btn-primary {
    @apply ${grove.primary};
  }
}
:root {
${groveTheme(lightTheme, "light")}
}
@media screen and (prefers-color-scheme: dark) {
  :root {
${groveTheme(darkTheme, "dark")}
  }
}
`;
  const compiler = await compile(input, {
    base: dirname(entry),
    // Tailwind reports imported files for watching; a single build needs none.
    onDependency: () => undefined,
  });
  // Only the sources that the entry names, never the automatic scan of the dashboard.
  const scanner = new Scanner({ sources: compiler.sources });
  // Tailwind's banner names its version; without it, a release that changes no rule changes no file.
  const css = optimize(compiler.build(scanner.scan()), {
    minify: false,
  }).code.replace(/^\/\*! tailwindcss v[^*]*\*\/\n/m, "");
  // The dashboard's provider sets the dark appearance by an attribute; the theme follows the system
  // appearance on screens only, so pages print in the light palette.
  const dark =
    ':root:has([data-grove-color-scheme="dark"]), [data-grove-color-scheme="dark"] {';
  const parts = css.split(dark);
  if (parts.length !== 2)
    throw new Error("color.css has no single dark appearance rule.");
  const [before, after] = parts as [string, string];
  const end = after.indexOf("}");
  const rewritten = [
    before.trimStart(),
    "@media screen and (prefers-color-scheme: dark) {\n  :root {",
    after.slice(0, end),
    "}\n}",
    after.slice(end + 1),
  ].join("");
  if (rewritten.includes("data-grove-color-scheme"))
    throw new Error(
      "color.css has a dark appearance rule that the theme does not rewrite.",
    );
  const header = ["/*", "", generated, "", ...license, "", "*/", ""].join("\n");
  return `${header}\n${rewritten}`;
};

const buildProperties = (css: string) => {
  const version = createHash("sha256").update(css).digest("hex").slice(0, 12);
  return [
    "#",
    `# ${generated}`,
    "#",
    ...license.map((line) => `# ${line}`),
    "#",
    "",
    "# Keycloak's base theme renders every page with its own templates; template.ftl replaces its layout,",
    "# and the class names below come from the dashboard's Grove components and Tailwind.",
    "parent=base",
    "styles=css/trove.css",
    "# Keycloak serves resources with a 30-day cache lifetime under a path that changes only with its",
    "# own version. template.ftl appends this hash of the stylesheet so browsers load a changed one.",
    `stylesVersion=${version}`,
    "",
    // Spaces around the separator let Tailwind read the first class name as a class name.
    ...Object.entries(classes).map(([key, value]) => `${key} = ${value}`),
    "",
  ].join("\n");
};

const main = async () => {
  // The properties come first: Tailwind scans them for the class names of the base templates.
  const current = await readFile(properties, "utf8").catch(() => "");
  // An interrupted build keeps the committed stylesVersion.
  const placeholder = buildProperties("").replace(
    /^stylesVersion=.*$/m,
    /^stylesVersion=.*$/m.exec(current)?.[0] ?? "stylesVersion=",
  );
  const check = process.argv.includes("--check");
  if (!check) await writeFile(properties, placeholder);
  const css = await buildStylesheet();
  const outputs = new Map([
    [stylesheet, css],
    [properties, buildProperties(css)],
  ]);
  const stale = [];
  for (const [path, text] of outputs) {
    const committed =
      path === properties ? current : (
        await readFile(path, "utf8").catch(() => "")
      );
    if (check) {
      if (committed !== text) stale.push(path);
    } else {
      await writeFile(path, text);
    }
  }
  if (stale.length > 0) {
    console.error(
      `The Keycloak theme differs from the dashboard's styles: ${stale.join(", ")}. Run npm run build:keycloak-theme.`,
    );
    process.exit(1);
  }
};

await main();
