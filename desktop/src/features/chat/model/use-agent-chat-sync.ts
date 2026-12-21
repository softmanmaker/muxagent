import { useEffect, useEffectEvent } from "react";
import { agentChatStreamItemFromNotification, listAgentChatSessions } from "@/application/chat";
import { getRuntime } from "@/app/runtime";
import type { RuntimeNotification } from "@/platform/contract";
import { useChatStore } from "@/state/chat-store";

export function useAgentChatSync(): void {
  const applyCommittedStreamItem = useChatStore(
    (state) => state.applyCommittedStreamItem,
  );
  const reset = useChatStore((state) => state.reset);

  const handleNotification = useEffectEvent(
    (notification: RuntimeNotification) => {
      const streamItem = agentChatStreamItemFromNotification(notification);
      if (streamItem) {
        applyCommittedStreamItem(streamItem);
        const events = streamItem.kind === "event" ? [streamItem.event] : streamItem.events;
        if (events.some((event) => event?.type === "session.catalogChanged")) {
          void listAgentChatSessions(getRuntime())
            .then(({ sessions, removed }) =>
              useChatStore.getState().mergeSessionCatalogPage(sessions, removed),
            )
            .catch(() => useChatStore.getState().setError("Could not refresh chat history"));
        }
      }
    },
  );

  useEffect(() => {
    const runtime = getRuntime();
    return runtime.backend.subscribe((notification) => {
      handleNotification(notification);
    });
  }, [handleNotification]);

  useEffect(() => {
    const runtime = getRuntime();
    return runtime.backend.onConnectionLoss(() => {
      reset();
    });
  }, [reset]);
}
