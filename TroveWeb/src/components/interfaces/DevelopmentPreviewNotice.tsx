//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { FlaskConical } from "lucide-react";
import { useLayoutEffect, useRef } from "react";

/** The custom property that holds the notice's height, so fixed elements such as the sidebar end above it. */
export const developmentPreviewHeight = "--development-preview-height";

interface DevelopmentPreviewNoticeProps {
  /** Whether the deployment marks this instance as a development preview. */
  enabled: boolean;
}

/**
 * Marks a development preview at the bottom of every page. It is fixed to the bottom edge of the
 * viewport, so Safari's bounce at the end of a page does not lift it off that edge, and its bottom
 * padding includes the bottom safe-area inset that the browser reports. The app surface reserves
 * its height, so it never hides the last content of a page. In print it follows the page.
 */
export const DevelopmentPreviewNotice = ({
  enabled,
}: DevelopmentPreviewNoticeProps) => {
  const noticeRef = useRef<HTMLElement>(null);

  useLayoutEffect(() => {
    const element = noticeRef.current;
    if (!element) return;
    const root = document.documentElement.style;
    // The height follows the text size and the wrapping of the text at narrow widths.
    const observer = new ResizeObserver(() => {
      root.setProperty(
        developmentPreviewHeight,
        `${element.getBoundingClientRect().height}px`,
      );
    });
    // The border box includes the safe-area padding, which changes without the text wrapping.
    observer.observe(element, { box: "border-box" });
    return () => {
      observer.disconnect();
      root.removeProperty(developmentPreviewHeight);
    };
  }, [enabled]);

  if (!enabled) return null;
  return (
    <section
      ref={noticeRef}
      aria-label="Development preview"
      data-testid="development-preview"
      className="bg-inverted text-inverted-foreground fixed inset-x-0 bottom-0 z-20 flex flex-wrap items-center justify-center gap-x-2 gap-y-1 px-4 pt-1.5 pb-[calc(--spacing(1.5)+env(safe-area-inset-bottom))] text-center text-sm print:static print:row-start-2"
    >
      <FlaskConical aria-hidden="true" className="size-4 shrink-0" />
      <p>
        <strong className="font-semibold">Development preview.</strong> This
        instance is for testing, and its data may be reset at any time.
      </p>
    </section>
  );
};
