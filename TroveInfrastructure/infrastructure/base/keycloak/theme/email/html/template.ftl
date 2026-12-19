<#--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

The layout of the HTML part of every email, in the colors of palette.ftl. Email clients ignore
external styles and many ignore oklch() and custom properties, so the colors are hexadecimal.
-->
<#import "palette.ftl" as palette>
<#macro emailLayout>
<!DOCTYPE html>
<html lang="${locale.language}" dir="${(ltr)?then('ltr','rtl')}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="supported-color-schemes" content="light dark">
<title>${realmName}</title>
<style>
  body { margin: 0; padding: 0; background: ${palette.light.background}; color: ${palette.light.textSecondary}; }
  .page { width: 100%; background: ${palette.light.background}; }
  .content { width: 100%; max-width: 30rem; margin: 0 auto; padding: 2.5rem 1rem; text-align: left; font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; font-size: 15px; line-height: 1.5; color: ${palette.light.textSecondary}; }
  .brand { width: 2rem; height: 2rem; border-radius: 0.5rem; background: ${palette.light.brand}; color: ${palette.light.brandText}; font-family: ui-serif, Georgia, Cambria, "Times New Roman", Times, serif; font-size: 1.125rem; font-weight: 600; line-height: 2rem; text-align: center; }
  .realm { padding-left: 0.625rem; color: ${palette.light.text}; font-size: 15px; font-weight: 500; }
  .body p { margin: 0 0 1rem; }
  .body a { color: ${palette.light.link}; text-decoration: underline; }
  .body a.button { display: inline-block; padding: 0.5rem 1rem; border-radius: 0.375rem; background: ${palette.light.button}; color: ${palette.light.buttonText}; font-weight: 500; text-decoration: none; }
  .body .code { font-size: 1.5rem; font-weight: 600; letter-spacing: 0.125em; color: ${palette.light.text}; }
  .body .note { color: ${palette.light.textTertiary}; font-size: 13px; }
  .body .link { word-break: break-all; }
  @media (prefers-color-scheme: dark) {
    body, .page { background: ${palette.dark.background} !important; }
    .content { color: ${palette.dark.textSecondary} !important; }
    .realm, .body .code { color: ${palette.dark.text} !important; }
    .body a { color: ${palette.dark.link} !important; }
    .body a.button { background: ${palette.dark.button} !important; color: ${palette.dark.buttonText} !important; }
    .body .note { color: ${palette.dark.textTertiary} !important; }
  }
</style>
</head>
<body>
<table role="presentation" class="page" width="100%" cellpadding="0" cellspacing="0" border="0">
<tr>
<td align="center">
<div class="content">
<table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin-bottom: 1.5rem;">
<tr>
<td class="brand" width="32" height="32" aria-hidden="true">T</td>
<td class="realm">${realmName}</td>
</tr>
</table>
<div class="body">
<#nested>
</div>
</div>
</td>
</tr>
</table>
</body>
</html>
</#macro>
