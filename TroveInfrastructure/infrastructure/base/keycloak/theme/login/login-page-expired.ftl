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
        <div class="form-buttons">
            <a id="loginRestartLink" class="button button-primary button-block" href="${url.loginRestartFlowUrl}">${msg("pageExpiredMsg1")}</a>
            <a id="loginContinueLink" class="button button-outline button-block" href="${url.loginAction}">${msg("pageExpiredMsg2")}</a>
        </div>
    </#if>
</@layout.registrationLayout>
