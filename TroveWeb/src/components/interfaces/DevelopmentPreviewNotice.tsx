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
 * Marks a development preview at the bottom of every page. It stays in view while the page scrolls
 * and takes its own space at the end, so it never hides the last content of a page.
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
    observer.observe(element);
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
      className="bg-inverted text-inverted-foreground sticky bottom-0 z-20 row-start-2 flex flex-wrap items-center justify-center gap-x-2 gap-y-1 px-4 py-1.5 text-center text-sm"
    >
      <FlaskConical aria-hidden="true" className="size-4 shrink-0" />
      <p>
        <strong className="font-semibold">Development preview.</strong> This
        instance is for testing, and its data may be reset at any time.
      </p>
    </section>
  );
};
