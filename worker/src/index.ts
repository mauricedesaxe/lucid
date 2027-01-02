import { Status, apiHeaders } from "./http";
import { serveMcp } from "./processing/mcp";
import { serveOwner } from "./owner";
import { notFoundPage } from "./pages";
import { notFoundInit, serveShare } from "./share";

export { ProcessingWorkflow } from "./processing/workflow";

export default {
  async fetch(request, env): Promise<Response> {
    const { pathname } = new URL(request.url);

    if (pathname === "/mcp") return serveMcp(request, env);
    if (pathname === "/api" || pathname.startsWith("/api/")) return serveOwner(request, env);

    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", { status: Status.methodNotAllowed, headers: { allow: "GET, HEAD" } });
    }
    if (pathname === "/health") return Response.json({ status: "ok" }, { headers: apiHeaders });
    if (pathname.startsWith("/s/")) return serveShare(request, env);
    return new Response(notFoundPage, notFoundInit);
  },
} satisfies ExportedHandler<Cloudflare.Env>;
