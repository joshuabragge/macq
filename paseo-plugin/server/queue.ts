import type { RpcInput } from "@getpaseo/plugin";
import { execFile } from "node:child_process";
import { queueSnapshot } from "../shared/queue";

/** Shape of `macq status --json` (docs/schemas/queue-state-v1.md). Only what
 * the badge needs is read; every other field is ignored. */
interface MacqRunning {
  cwd: string;
  project: string;
  running_seconds: number;
  usual_seconds: number | null;
}

interface MacqStatus {
  generated_at: number;
  running: null | MacqRunning;
  /** Absent from a macq older than parallel slots. */
  running_all?: MacqRunning[];
  waiting: Array<{
    place: number;
    cwd: string;
    project: string;
    starts_in_seconds: number | null;
  }>;
}

function macqBin(): string {
  return process.env.MACQ_BIN ?? "/Users/joshuabragge/.local/bin/macq";
}

export async function snapshot(_: RpcInput<typeof queueSnapshot>) {
  const out = await new Promise<string>((resolve, reject) => {
    execFile(macqBin(), ["status", "--json"], { timeout: 5_000, maxBuffer: 1 << 20 },
      (error, stdout) => {
        if (error) reject(new Error(`macq status --json failed: ${error.message}`));
        else resolve(stdout);
      });
  });
  const status = JSON.parse(out) as MacqStatus;
  return {
    generatedAt: status.generated_at ?? 0,
    running: (status.running_all ?? (status.running ? [status.running] : [])).map((job) => ({
      cwd: job.cwd,
      project: job.project,
      seconds: job.running_seconds,
      usualSeconds: job.usual_seconds ?? null,
    })),
    waiting: (status.waiting ?? []).map((job) => ({
      place: job.place,
      cwd: job.cwd,
      project: job.project,
      startsInSeconds: job.starts_in_seconds ?? null,
    })),
  };
}
