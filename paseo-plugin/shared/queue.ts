import { defineRpc } from "@getpaseo/plugin";
import { z } from "zod";

/** A snapshot of the shared macq queue, shaped like the queue-state v1 contract
 * (docs/schemas/queue-state-v1.md) but flattened for the badge: nulls become
 * absent optional fields, and only what a widget needs survives the trip. */
export const queueSnapshot = defineRpc({
  name: "macq.queue.snapshot",
  input: z.object({}),
  output: z.object({
    /** Unix seconds when macq produced the snapshot. */
    generatedAt: z.number(),
    /** The running jobs, the one that started first first. */
    running: z.array(
      z.object({
        cwd: z.string(),
        project: z.string(),
        seconds: z.number(),
        /** Usual duration of this command from history; null without history. */
        usualSeconds: z.number().nullable(),
      }),
    ),
    waiting: z.array(
      z.object({
        place: z.number().int(),
        cwd: z.string(),
        project: z.string(),
        /** Estimated seconds until it starts; null when it cannot be estimated. */
        startsInSeconds: z.number().nullable(),
      }),
    ),
  }),
});
