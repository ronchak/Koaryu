"use client";

import { useEffect, useState, type ReactNode } from "react";
import { api } from "@/lib/api";
import { useConfigStore } from "@/lib/store";
import type { AiConnections } from "@/lib/mcp-connections";

/**
 * Shows `children` only once the server reports AI connections enabled. Preview mode, a server
 * with the connector off and a failed check all show `fallback`; nothing renders while checking.
 */
export function AiConnectionsGate({
  children,
  fallback,
}: {
  children: ReactNode;
  fallback: ReactNode;
}) {
  const { token, isPreviewMode } = useConfigStore();
  // Availability is server-wide, so a token refresh keeps the last answer instead of blanking.
  const [enabled, setEnabled] = useState<boolean | null>(null);

  useEffect(() => {
    if (isPreviewMode || !token) return;
    const abort = new AbortController();
    void api
      .get<AiConnections>("/mcp/connections", token, {
        signal: abort.signal,
        omitStudioHeader: true,
      })
      .then((data) => setEnabled(data.enabled === true))
      .catch(() => {
        if (!abort.signal.aborted) setEnabled(false);
      });
    return () => abort.abort();
  }, [token, isPreviewMode]);

  if (isPreviewMode) return <>{fallback}</>;
  if (enabled === null) return null;
  return <>{enabled ? children : fallback}</>;
}
