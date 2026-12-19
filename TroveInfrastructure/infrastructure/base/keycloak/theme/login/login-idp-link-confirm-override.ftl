<#--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

The page of Keycloak's base theme for an identity provider account that is already linked, with its
link to start again as a button.
-->
<#import "template.ftl" as layout>
<@layout.registrationLayout; section>
    <#if section = "header">
        ${msg("confirmOverrideIdpTitle")}
    <#elseif section = "form">
        <form id="kc-register-form" class="${properties.kcFormButtonsClass!}" action="${url.loginAction}" method="post">
            <button type="submit" class="${properties.kcButtonDefaultClass!} ${properties.kcButtonBlockClass!}" name="submitAction" id="confirmOverride" value="confirmOverride">${msg("confirmOverrideIdpContinue", idpDisplayName)}</button>
            <a id="loginRestartLink" class="${properties.kcButtonPrimaryClass!} ${properties.kcButtonBlockClass!}" href="${url.loginRestartFlowUrl}">${msg("trovePageExpiredRestart")}</a>
        </form>
    </#if>
</@layout.registrationLayout>
