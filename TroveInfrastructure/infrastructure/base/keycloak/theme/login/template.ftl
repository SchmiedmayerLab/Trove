<#--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

The layout of every sign-in page. It keeps the scripts and sections of Keycloak's base layout.
-->
<#import "footer.ftl" as loginFooter>
<#macro registrationLayout bodyClass="" displayInfo=false displayMessage=true displayRequiredFields=false>
<!DOCTYPE html>
<html lang="${lang}"<#if realm.internationalizationEnabled> dir="${(locale.rtl)?then('rtl','ltr')}"</#if>>
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="color-scheme" content="light dark">
    <meta name="robots" content="noindex, nofollow">
    <title>${title!}</title>
    <link rel="icon" href="${url.resourcesPath}/img/favicon.svg" type="image/svg+xml">
    <#if properties.styles?has_content>
        <#list properties.styles?split(' ') as style>
            <link href="${url.resourcesPath}/${style}?${properties.stylesVersion!''}" rel="stylesheet">
        </#list>
    </#if>
    <script type="importmap">
        {
            "imports": {
                "rfc4648": "${url.resourcesCommonPath}/vendor/rfc4648/rfc4648.js"
            }
        }
    </script>
    <script src="${url.resourcesPath}/js/menu-button-links.js" type="module"></script>
    <#if scripts??>
        <#list scripts as script>
            <script src="${script}" type="text/javascript"></script>
        </#list>
    </#if>
    <script type="module">
        <#outputformat "JavaScript">
        import { startSessionPolling } from ${(url.resourcesPath + "/js/authChecker.js")?c};

        startSessionPolling(
            ${url.ssoLoginInOtherTabsUrl?c}
        );
        </#outputformat>
    </script>
    <script type="module">
        document.addEventListener("click", (event) => {
            const link = event.target.closest("a[data-once-link]");

            if (!link) {
                return;
            }

            if (link.getAttribute("aria-disabled") === "true") {
                event.preventDefault();
                return;
            }

            const { disabledClass } = link.dataset;

            if (disabledClass) {
                link.classList.add(...disabledClass.trim().split(/\s+/));
            }

            link.setAttribute("role", "link");
            link.setAttribute("aria-disabled", "true");
        });
    </script>
    <#if authenticationSession??>
        <script type="module">
            <#outputformat "JavaScript">
            import { checkAuthSession } from ${(url.resourcesPath + "/js/authChecker.js")?c};

            checkAuthSession(
                ${authenticationSession.authSessionIdHash?c}
            );
            </#outputformat>
        </script>
    </#if>
</head>

<body class="${bodyClass}" data-page-id="login-${pageId}">
<#-- The dashboard's app surface (src/routes/~__root.tsx in TroveWeb) with the layout of its sign-in page
     (src/routes/~(auth)/~sign-in.tsx). On phones the page starts at the top with smaller gaps, so the fields
     stay above the software keyboard, which covers the lower half of the screen. -->
<main class="bg-bg text-text relative flex min-h-svh flex-col items-center justify-start gap-6 px-4 pt-8 pb-4 sm:justify-center sm:gap-10 sm:p-4">
    <#-- BrandIconGroup in FeaturedIconContainer. -->
    <div class="[--container-padding:--spacing(0.5)] [--container-radius:var(--radius-xl)] rounded-(--container-radius) p-(--container-padding) bg-surface size-12 border bg-clip-padding shadow" role="img" aria-label="${realm.displayName!realm.name}">
        <div class="size-full overflow-hidden rounded-[calc(var(--container-radius)-var(--container-padding))]">
            <div class="flex-center bg-brand-500 text-brand-50 size-full inset-shadow-sm" aria-hidden="true">
                <div class="scale-y-110 font-serif text-2xl font-semibold text-shadow-xs">T</div>
            </div>
        </div>
    </div>
    <#if realm.internationalizationEnabled && locale.supported?size gt 1>
        <div class="${properties.kcLocaleMainClass!}" id="kc-locale">
            <div id="kc-locale-dropdown" class="menu-button-links relative">
                <button id="kc-current-locale-link" class="${properties.kcButtonDefaultClass!}" aria-label="${msg("languages")}" aria-haspopup="true" aria-expanded="false" aria-controls="language-switch1">${locale.current}</button>
                <ul role="menu" tabindex="-1" aria-labelledby="kc-current-locale-link" aria-activedescendant="" id="language-switch1" class="${properties.kcLocaleListClass!}">
                    <#assign i = 1>
                    <#list locale.supported as l>
                        <li role="none">
                            <a role="menuitem" id="language-${i}" class="${properties.kcLocaleItemClass!}" href="${l.url}">${l.label}</a>
                        </li>
                        <#assign i++>
                    </#list>
                </ul>
            </div>
        </div>
    </#if>
    <div class="flex-center flex-col gap-6">
        <#if auth?has_content && auth.showUsername() && !auth.showResetCredentials()>
            <#nested "show-username">
            <h1 id="kc-page-title" class="text-text max-w-48 text-center text-xl/snug font-medium text-balance"><#nested "header"></h1>
            <p id="kc-username" class="text-text-secondary flex max-w-96 flex-wrap justify-center gap-x-3 text-center">
                <span id="kc-attempted-username" class="text-text font-medium">${auth.attemptedUsername}</span>
                <a id="reset-login" class="${properties.troveLinkClass!}" href="${url.loginRestartFlowUrl}">${msg("restartLoginTooltip")}</a>
            </p>
        <#else>
            <h1 id="kc-page-title" class="text-text max-w-48 text-center text-xl/snug font-medium text-balance"><#nested "header"></h1>
        </#if>
    </div>

    <div id="kc-content" class="flex w-full max-w-sm flex-col gap-5">
        <#if displayRequiredFields>
            <p class="text-muted-foreground text-sm"><span class="required" aria-hidden="true">*</span> ${msg("requiredFields")}</p>
        </#if>

        <#-- App-initiated actions do not show warnings about completing the action during sign-in. -->
        <#if displayMessage && message?has_content && (message.type != 'warning' || !isAppInitiatedAction??)>
            <#switch message.type>
                <#case "error"><#assign alertClass = "border-destructive bg-destructive/5"><#break>
                <#case "warning"><#assign alertClass = "border-warning bg-warning/10"><#break>
                <#case "success"><#assign alertClass = "border-success bg-success/10"><#break>
                <#default><#assign alertClass = "border-border bg-muted">
            </#switch>
            <div class="text-text rounded-md border px-4 py-3 text-sm ${alertClass} alert-${message.type}" role="<#if message.type = 'error'>alert<#else>status</#if>">
                ${kcSanitize(message.summary)?no_esc}
            </div>
        </#if>

        <#nested "form">

        <#if auth?has_content && auth.showTryAnotherWayLink()>
            <form id="kc-select-try-another-way-form" class="text-center" action="${url.loginAction}" method="post">
                <input type="hidden" name="tryAnotherWay" value="on">
                <button type="submit" id="try-another-way" class="${properties.troveLinkClass!} cursor-pointer">${msg("doTryAnotherWay")}</button>
            </form>
        </#if>

        <#if switchOrganizationEnabled?? && switchOrganizationEnabled>
            <form id="kc-switch-organization-form" class="text-center" action="${url.loginAction}" method="post">
                <input type="hidden" name="switchOrganization" value="true">
                <button type="submit" id="switch-organization" class="${properties.troveLinkClass!} cursor-pointer">${msg("doSwitchOrganization")}</button>
            </form>
        </#if>

        <#nested "socialProviders">

        <#if displayInfo>
            <div id="kc-info" class="text-text-secondary text-center text-pretty">
                <#nested "info">
            </div>
        </#if>
    </div>

    <@loginFooter.content/>
</main>
</body>
</html>
</#macro>
