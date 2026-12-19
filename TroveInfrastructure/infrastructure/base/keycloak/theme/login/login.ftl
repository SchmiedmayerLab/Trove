<#--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

The sign-in form of Keycloak's base theme in document order, with the error described on both fields.
-->
<#import "template.ftl" as layout>
<#import "passkeys.ftl" as passkeys>
<#assign credentialsError = messagesPerField.existsError('username','password')>
<@layout.registrationLayout displayMessage=!credentialsError displayInfo=realm.password && realm.registrationAllowed && !registrationDisabled??; section>
    <#if section = "header">
        ${msg("loginAccountTitle")}
    <#elseif section = "form">
        <#if realm.password>
            <form id="kc-form-login" class="form" onsubmit="login.disabled = true; return true;" action="${url.loginAction}" method="post">
                <#if !usernameHidden??>
                    <div class="field">
                        <label for="username" class="label"><#if !realm.loginWithEmailAllowed>${msg("username")}<#elseif !realm.registrationEmailAsUsername>${msg("usernameOrEmail")}<#else>${msg("email")}</#if></label>
                        <input id="username" class="input" name="username" value="${(login.username!'')}" type="text" dir="ltr"
                               autofocus autocapitalize="none" spellcheck="false"
                               autocomplete="${(enableWebAuthnConditionalUI?has_content)?then('username webauthn', 'username')}"
                               <#if credentialsError>aria-invalid="true" aria-describedby="input-error"</#if>>
                    </div>
                </#if>

                <div class="field">
                    <div class="field-label">
                        <label for="password" class="label">${msg("password")}</label>
                        <#if realm.resetPasswordAllowed>
                            <a href="${url.loginResetCredentialsUrl}" class="field-label-link">${msg("doForgotPassword")}</a>
                        </#if>
                    </div>
                    <div class="input-group" dir="ltr">
                        <input id="password" class="input" name="password" type="password" autocomplete="current-password"
                               <#if credentialsError>aria-invalid="true" aria-describedby="input-error"</#if>>
                        <button class="input-group-button" type="button" aria-label="${msg("showPassword")}" aria-controls="password" data-password-toggle
                                data-icon-show="icon icon-show" data-icon-hide="icon icon-hide"
                                data-label-show="${msg('showPassword')}" data-label-hide="${msg('hidePassword')}">
                            <i class="icon icon-show" aria-hidden="true"></i>
                        </button>
                    </div>
                    <#if credentialsError>
                        <span id="input-error" class="field-error" aria-live="polite">${kcSanitize(messagesPerField.getFirstError('username','password'))?no_esc}</span>
                    </#if>
                </div>

                <#if realm.rememberMe && !usernameHidden??>
                    <div class="field checkbox">
                        <input id="rememberMe" name="rememberMe" type="checkbox"<#if login.rememberMe??> checked</#if>>
                        <label for="rememberMe">${msg("rememberMe")}</label>
                    </div>
                </#if>

                <div id="kc-form-buttons" class="form-buttons">
                    <input type="hidden" id="id-hidden-input" name="credentialId"<#if auth.selectedCredential?has_content> value="${auth.selectedCredential}"</#if>>
                    <input class="button button-primary button-block" name="login" id="kc-login" type="submit" value="${msg("doLogIn")}">
                </div>
            </form>
        </#if>
        <@passkeys.conditionalUIData />
        <script type="module" src="${url.resourcesPath}/js/passwordVisibility.js"></script>
    <#elseif section = "info">
        <#if realm.password && realm.registrationAllowed && !registrationDisabled??>
            <p id="kc-registration">${msg("noAccount")} <a href="${url.registrationUrl}">${msg("doRegister")}</a></p>
        </#if>
    <#elseif section = "socialProviders">
        <#if realm.password && social?? && social.providers?has_content>
            <section id="kc-social-providers" class="providers" aria-labelledby="kc-social-providers-title">
                <h2 id="kc-social-providers-title">${msg("identity-provider-login-label")}</h2>
                <ul class="provider-list">
                    <#list social.providers as p>
                        <li>
                            <a data-once-link data-disabled-class="button-disabled" id="social-${p.alias}" class="button button-outline button-block" href="${p.loginUrl}">${p.displayName!}</a>
                        </li>
                    </#list>
                </ul>
            </section>
        </#if>
    </#if>
</@layout.registrationLayout>
