import { useQuery } from "@tanstack/react-query";
import type { PluginClientContext, PluginWorkspaceRowBadgeItemProps } from "@getpaseo/plugin/client";
import { useRpc, useWorkspace } from "@getpaseo/plugin/client";
import { WorkspaceRowBadge } from "@getpaseo/plugin/client/ui";
import { queueSnapshot } from "../shared/queue";

function prettySpan(seconds: number): string {
  if (seconds < 60) return `${Math.round(seconds)}s`;
  if (seconds < 3600) {
    const m = Math.floor(seconds / 60);
    return `${m}m${String(Math.round(seconds % 60)).padStart(2, "0")}s`;
  }
  return `${Math.floor(seconds / 3600)}h${String(Math.floor((seconds % 3600) / 60)).padStart(2, "0")}m`;
}

/** Fetch the macq queue. Polled rarely: each poll spawns `macq status --json`. */
function useQueue() {
  const call = useRpc(queueSnapshot);
  return useQuery({
    queryKey: ["macq-queue"],
    queryFn: () => call({}),
    refetchInterval: 5_000,
    staleTime: 4_000,
    retry: 1,
  });
}

/** A job belongs to this workspace when its path is this workspace's path or below it. */
function isMine(entryCwd: string, workspaceCwd: string): boolean {
  const base = workspaceCwd.endsWith("/") ? workspaceCwd : workspaceCwd + "/";
  return entryCwd === workspaceCwd || entryCwd.startsWith(base);
}

type Queue = NonNullable<ReturnType<typeof useQueue>["data"]>;

function badgeFor(
  queue: Queue | undefined,
  cwd: string | undefined,
): { icon: "Hammer" | "Hourglass"; label: string; tone: "info" | "warning" } | null {
  if (!queue || !cwd) return null;
  const runningMine = queue.running && isMine(queue.running.cwd, cwd);
  const waitingMine = queue.waiting.filter((job) => isMine(job.cwd, cwd));
  if (runningMine && waitingMine.length > 0) {
    const first = waitingMine[0];
    const eta = first.startsInSeconds != null ? ` · ~${prettySpan(first.startsInSeconds)}` : "";
    return { icon: "Hourglass", label: `⏳ #${first.place}${eta}`, tone: "warning" };
  }
  if (runningMine && queue.running) {
    const left =
      queue.running.usualSeconds != null
        ? Math.max(queue.running.usualSeconds - queue.running.seconds, 0)
        : null;
    return {
      icon: "Hammer",
      label: left != null ? `🔨 ~${prettySpan(left)} left` : `🔨 ${prettySpan(queue.running.seconds)}`,
      tone: "info",
    };
  }
  if (waitingMine.length > 0) {
    const first = waitingMine[0];
    const eta = first.startsInSeconds != null ? ` · ~${prettySpan(first.startsInSeconds)}` : "";
    return { icon: "Hourglass", label: `⏳ #${first.place}${eta}`, tone: "info" };
  }
  return null;
}

function MacqBadge(props: PluginWorkspaceRowBadgeItemProps) {
  // PluginWorkspaceSnapshot exposes the workspace path as `directory` (null on older hosts).
  const directory = useWorkspace(props.workspaceId, (workspace) => workspace.directory);
  const cwd = directory ?? undefined;
  const queue = useQueue();
  const badge = badgeFor(queue.data, cwd);
  if (!badge) return null;
  return <WorkspaceRowBadge icon={badge.icon} label={badge.label} tone={badge.tone} />;
}

export function contribute(client: PluginClientContext) {
  // Apps older than this API do not have the method; requirements.paseo cannot exclude them.
  if (!client.addWorkspaceRowBadgeItem) return () => {};
  return client.addWorkspaceRowBadgeItem({
    id: "macq-badge",
    title: "macq queue status",
    icon: "Hourglass",
    Component: MacqBadge,
  });
}
