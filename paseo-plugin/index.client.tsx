import type { PluginClientContext } from "@getpaseo/plugin/client";
import { contribute } from "./client/badge";

export default function contributeEntry(client: PluginClientContext) {
  return contribute(client);
}
