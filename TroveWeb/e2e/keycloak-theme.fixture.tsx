// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

// The Grove components that the Keycloak theme takes its class names from, on the dashboard's app
// surface with the dashboard's styles.
import {
  Button,
  buttonVariants,
  Error as FieldError,
  GroveProvider,
  Input,
  Label,
  LabelContainer,
} from "@schmiedmayerlab/grove-design-system";
import type { ComponentProps } from "react";
import { createRoot } from "react-dom/client";
import "@/styles/index.css";

const router = {
  Link: (props: ComponentProps<"a">) => <a {...props} />,
};

createRoot(document.body).render(
  <GroveProvider router={router} colorScheme="system">
    <div data-testid="app-surface" className="bg-bg text-text min-h-svh p-4">
      <LabelContainer>
        <Label htmlFor="field">Email</Label>
      </LabelContainer>
      <Input id="field" />
      <FieldError>Invalid username or password.</FieldError>
      <Button type="submit">Sign in</Button>
      <Button variant="outline">Show password</Button>
      {/* The dashboard's link button variant, as the theme uses it for links in text. */}
      <a href="#reset" className={`${buttonVariants.variant.link} text-sm`}>
        Forgot password?
      </a>
    </div>
  </GroveProvider>,
);
