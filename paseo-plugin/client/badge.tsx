import { useQuery } from "@tanstack/react-query";
import type { PluginClientContext, PluginSvgIcon, PluginWorkspaceRowBadgeItemProps } from "@getpaseo/plugin/client";
import { useRpc, useWorkspace } from "@getpaseo/plugin/client";
import { WorkspaceRowBadge } from "@getpaseo/plugin/client/ui";
import { queueSnapshot } from "../shared/queue";

/** Inline SVG icons echoing the mac menu-bar glyph: a rounded top bar that fills
 * with the running job, and two thin lines below for waiting jobs. Drawn in
 * currentColor so they follow light and dark themes like the template image does. */
const macqBars = (partials: string) =>
  ({ svg: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 17 14" width="17" height="14" fill="currentColor">${partials}</svg>` });

const runningIcon = macqBars(
  '<rect x="0" y="0" width="17" height="6" rx="2" opacity="0.28"/>' +
  '<rect x="0" y="0" width="11" height="6" rx="2"/>' +
  '<rect x="0" y="8" width="17" height="2" rx="1"/>' +
  '<rect x="0" y="12" width="17" height="2" rx="1"/>');

const waitingIcon = macqBars(
  '<rect x="0" y="0" width="17" height="6" rx="2" opacity="0.28"/>' +
  '<rect x="0" y="8" width="17" height="2" rx="1"/>' +
  '<rect x="0" y="12" width="10" height="2" rx="1" opacity="0.45"/>');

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

type Badge = { icon: PluginSvgIcon; label: string; tone: "info" | "warning" } | null;

function badgeFor(
  queue: Queue | undefined,
  cwd: string | undefined,
): Badge {
  if (!queue || !cwd) return null;
  // Seconds a job probably has left; without a usual duration it sorts last.
  const remaining = (job: Queue["running"][number]) =>
    job.usualSeconds != null ? Math.max(job.usualSeconds - job.seconds, 0) : Infinity;
  const runningMine = queue.running
    .filter((job) => isMine(job.cwd, cwd))
    .sort((a, b) => remaining(a) - remaining(b))[0];
  const waitingMine = queue.waiting.filter((job) => isMine(job.cwd, cwd));
  const eta = (job: Queue["waiting"][number]) =>
    job.startsInSeconds != null ? ` · ~${prettySpan(job.startsInSeconds)}` : "";
  // Queued jobs always lead with their rank; a missing estimate is left out, never faked.
  const queued = (first: Queue["waiting"][number], tone: "info" | "warning"): Badge =>
    ({ icon: waitingIcon, label: `#${first.place}${eta(first)}`, tone });
  // Blocked behind another workspace's running job: the one state worth flagging.
  if (waitingMine.length > 0 && queue.running.length > 0 && !runningMine) {
    return queued(waitingMine[0], "warning");
  }
  if (runningMine) {
    // More of ours queued behind our own running job: normal pipeline, not a warning.
    if (waitingMine.length > 0) return queued(waitingMine[0], "info");
    const left = Number.isFinite(remaining(runningMine)) ? remaining(runningMine) : null;
    // Without a known usual duration there is no honest estimate; a stable
    // label beats a ticking elapsed count that changes on every poll.
    return {
      icon: runningIcon,
      label: left != null ? `~${prettySpan(left)} left` : "running",
      tone: "info",
    };
  }
  if (waitingMine.length > 0) return queued(waitingMine[0], "info");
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
    icon: waitingIcon,
    Component: MacqBadge,
  });
}
