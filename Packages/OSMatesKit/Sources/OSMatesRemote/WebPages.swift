import Foundation
import OSMatesApplication
import OSMatesDomain

// The browser's pages: static HTML, CSS and JavaScript in the helper itself, no framework and no third-party code, under
// a CSP that runs only these files (ADR-0174). Guest text and names reach the page as JSON and are set as text only.
enum WebPages {
    static func csp(_ site: TailnetName) -> String {
        "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; "
            + "connect-src 'self' wss://\(TailnetListener.host(site)); manifest-src 'self'; worker-src 'self'; "
            + "frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
    }

    static func headers(type: String, site: TailnetName? = nil) -> [HTTPField] {
        var fields = [
            HTTPField("Content-Type", type), HTTPField("Cache-Control", "no-store"),
            HTTPField("X-Content-Type-Options", "nosniff"), HTTPField("Referrer-Policy", "no-referrer"),
            HTTPField("Cross-Origin-Opener-Policy", "same-origin"),
            HTTPField("Cross-Origin-Resource-Policy", "same-origin"), HTTPField("X-Frame-Options", "DENY"),
        ]
        fields.append(
            HTTPField(
                "Content-Security-Policy",
                site.map(csp) ?? "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"))
        return fields
    }

    // A route of the page itself is the shell, which the script fills in from the path.
    static func page(_ path: String, site: TailnetName) -> HTTPAnswer? {
        let (type, body): (String, String)
        switch path {
        case "/", "/passkeys/new", CloudListener.authorizePath: (type, body) = ("text/html; charset=utf-8", shell)
        case _ where isRoute(path, "/approve/") || isRoute(path, "/view/"):
            (type, body) = ("text/html; charset=utf-8", shell)
        case "/app.js": (type, body) = ("text/javascript; charset=utf-8", WebScript.source)
        case "/sw.js": (type, body) = ("text/javascript; charset=utf-8", worker)
        case "/app.css": (type, body) = ("text/css; charset=utf-8", style)
        case "/manifest.webmanifest": (type, body) = ("application/manifest+json", manifest)
        case "/icon.svg": (type, body) = ("image/svg+xml", icon)
        default: return nil
        }
        return HTTPAnswer(status: 200, fields: headers(type: type, site: site), body: Data(body.utf8))
    }

    // One segment of unreserved characters after the prefix.
    static func isRoute(_ path: String, _ prefix: String) -> Bool {
        guard path.hasPrefix(prefix) else { return false }
        let rest = path.dropFirst(prefix.count)
        return (1...64).contains(rest.count)
            && rest.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0))
            }
    }

    static let shell = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        <meta name="apple-mobile-web-app-capable" content="yes">
        <meta name="apple-mobile-web-app-title" content="OSMates">
        <title>OSMates</title>
        <link rel="manifest" href="/manifest.webmanifest">
        <link rel="icon" href="/icon.svg" type="image/svg+xml">
        <link rel="stylesheet" href="/app.css">
        <script src="/app.js" defer></script>
        </head>
        <body>
        <header><h1 id="title">OSMates</h1><button id="sign-out" type="button" hidden>Sign Out</button></header>
        <main id="main" aria-live="polite"></main>
        </body>
        </html>

        """

    static let style = """
        :root { color-scheme: light dark; font: -apple-system-body; font-family: system-ui, -apple-system, sans-serif; }
        body { margin: 0; background: Canvas; color: CanvasText; }
        header { display: flex; align-items: center; justify-content: space-between; gap: 12px;
          padding: max(12px, env(safe-area-inset-top)) 16px 12px; border-bottom: 1px solid color-mix(in srgb, CanvasText 15%, transparent); }
        h1 { font-size: 1.25rem; margin: 0; }
        h2 { font-size: 1rem; margin: 24px 0 8px; }
        main { padding: 0 16px max(24px, env(safe-area-inset-bottom)); max-width: 720px; margin: 0 auto; }
        main.viewer { max-width: none; padding: 0; }
        p { line-height: 1.4; }
        ul { list-style: none; margin: 0; padding: 0; }
        li { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 12px 0;
          border-bottom: 1px solid color-mix(in srgb, CanvasText 10%, transparent); }
        li .detail { color: GrayText; font-size: 0.875rem; }
        button { font: inherit; padding: 8px 14px; border-radius: 8px; border: 1px solid color-mix(in srgb, CanvasText 25%, transparent);
          background: ButtonFace; color: ButtonText; }
        button.primary { background: AccentColor; color: AccentColorText; border-color: AccentColor; }
        button:disabled, select:disabled { opacity: 0.5; }
        select { font: inherit; padding: 8px 10px; border-radius: 8px; border: 1px solid color-mix(in srgb, CanvasText 25%, transparent);
          background: ButtonFace; color: ButtonText; }
        dialog { max-width: min(420px, calc(100vw - 32px)); box-sizing: border-box; padding: 20px; border: none; border-radius: 12px;
          background: Canvas; color: CanvasText; }
        dialog:focus { outline: none; }
        dialog::backdrop { background: rgb(0 0 0 / 0.35); }
        dialog h2 { margin-top: 0; }
        dialog .actions { justify-content: flex-end; }
        label select { margin-left: 8px; }
        input { font: inherit; padding: 8px; border-radius: 8px; border: 1px solid color-mix(in srgb, CanvasText 25%, transparent); width: 100%;
          box-sizing: border-box; background: Field; color: FieldText; }
        .actions { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 16px; }
        .error { color: #c62828; }
        .stage { position: relative; width: 100%; height: calc(100dvh - 120px); background: #000; touch-action: none;
          overflow: hidden; }
        body:has(> main.viewer) { display: flex; flex-direction: column; height: 100dvh; }
        body:has(> main.viewer) main { flex: 1; min-height: 0; margin: 0; display: flex; flex-direction: column; }
        body:has(> main.viewer) .stage { flex: 1; height: auto; min-height: 0; }
        .stage > canvas { position: absolute; inset: 0; width: 100%; height: 100%; }
        .stage .note { position: absolute; left: 0; right: 0; bottom: 16px; padding: 0 16px; text-align: center; color: #fff; }
        .stage .note .actions { justify-content: center; margin-top: 8px; }
        .stage .note .actions:empty, .stage .note .detail:empty { display: none; }
        .stage .note .detail { display: block; margin-top: 4px; font-size: 0.875rem; }
        .stage.held > canvas { opacity: 0.3; }
        .stage.held .note { top: 50%; bottom: auto; transform: translateY(-50%); }
        .agent { position: absolute; left: 0; top: 0; pointer-events: none; }
        .agent.rest { opacity: 0.6; }
        .agent .arrow { position: absolute; left: -4px; top: -4px; width: 26px; height: 38px; color: #af52de; color: AccentColor; }
        .agent .tag { position: absolute; left: 15px; top: 30px; max-width: 12em; padding: 2px 8px; border-radius: 999px;
          overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-size: 0.75rem; font-weight: 500;
          background: color-mix(in srgb, Canvas 85%, transparent); color: CanvasText; -webkit-backdrop-filter: blur(8px);
          backdrop-filter: blur(8px); }
        .toolbar { display: flex; flex-wrap: wrap; gap: 8px; padding: 8px 16px; }
        .toolbar input { width: auto; flex: 1; min-width: 120px; }
        .toolbar .lease { flex-basis: 100%; margin: 0; font-size: 0.875rem; }

        """

    static let worker = """
        "use strict";
        self.addEventListener("push", (event) => {
          let notice = {};
          try { notice = event.data ? event.data.json() : {}; } catch (error) { notice = {}; }
          const mac = typeof notice.mac === "string" ? notice.mac.slice(0, 64) : "your Mac";
          const machine = typeof notice.machine === "string" ? notice.machine.slice(0, 128) : null;
          const question = typeof notice.question === "string" && /^apr-[0-9a-f]{12}$/.test(notice.question)
            ? notice.question : null;
          const body = machine ? "About " + machine + ". Open to answer." : "Open to answer.";
          event.waitUntil(self.registration.showNotification("An agent asks on " + mac,
            { body: body, tag: question || "osmates", data: { question: question } }));
        });
        self.addEventListener("notificationclick", (event) => {
          event.notification.close();
          const question = event.notification.data && event.notification.data.question;
          const url = question ? "/approve/" + question : "/";
          event.waitUntil(self.clients.matchAll({ type: "window" }).then((windows) => {
            for (const client of windows) {
              if ("focus" in client) { client.navigate(url); return client.focus(); }
            }
            return self.clients.openWindow(url);
          }));
        });

        """

    static let manifest = """
        {"name":"OSMates","short_name":"OSMates","start_url":"/","scope":"/","display":"standalone",\
        "icons":[{"src":"/icon.svg","sizes":"any","type":"image/svg+xml"}]}

        """

    static let icon = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#1c1c1e"/>\
        <rect x="14" y="16" width="36" height="8" rx="3" fill="#fff"/><rect x="14" y="28" width="36" height="8" rx="3" \
        fill="#fff"/><rect x="14" y="40" width="36" height="8" rx="3" fill="#fff"/></svg>

        """
}
