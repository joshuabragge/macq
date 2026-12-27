import type { PluginServerContext } from "@getpaseo/plugin/server";
import { queueSnapshot } from "./shared/queue";
import { snapshot } from "./server/queue";

export default function contribute(server: PluginServerContext) {
  server.handle(queueSnapshot, snapshot);
  return () => {};
}
