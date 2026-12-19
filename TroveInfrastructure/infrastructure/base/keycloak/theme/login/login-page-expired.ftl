<#--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

The expired page of Keycloak's base theme with its two links as buttons.
-->
<#import "template.ftl" as layout>
<@layout.registrationLayout; section>
    <#if section = "header">
        ${msg("pageExpiredTitle")}
    <#elseif section = "form">
        <div class="${properties.kcFormButtonsClass!}">
            <a id="loginRestartLink" class="${properties.kcButtonPrimaryClass!} ${properties.kcButtonBlockClass!}" href="${url.loginRestartFlowUrl}">${msg("trovePageExpiredRestart")}</a>
            <a id="loginContinueLink" class="${properties.kcButtonDefaultClass!} ${properties.kcButtonBlockClass!}" href="${url.loginAction}">${msg("trovePageExpiredContinue")}</a>
        </div>
    </#if>
</@layout.registrationLayout>
