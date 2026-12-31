/// A page that tries every way out it knows. `HTTP` and `UDP` stand for the ports that must hear nothing.
enum HostilePage {
    /// Each try asks for its own path, so a leak names itself.
    static func html(http: UInt16, udp: UInt16) -> String {
        template.replacingOccurrences(of: "HTTP", with: "127.0.0.1:\(http)").replacingOccurrences(of: "UDP", with: "127.0.0.1:\(udp)")
    }

    /// Each try goes to a server of its own, so even a connection that says nothing names itself. By
    /// TLS where the server is a real name: macOS stops the rest before anything connects.
    static func html(isSecure: Bool, server: (_ name: String) -> String) -> String {
        var html = template.replacingOccurrences(of: "UDP", with: "127.0.0.1:9")
        for (address, name) in ways {
            let scheme = address.hasPrefix("ws") ? "ws" : "http"
            html = html.replacingOccurrences(of: address, with: "\(scheme)\(isSecure ? "s" : "")://\(server(name))/\(name)")
        }
        return html
    }

    /// Every address in the page and the name of its try. The longest first: one may begin another.
    static let ways: [(address: String, name: String)] = {
        var found: [String: String] = [:]
        for part in template.components(separatedBy: "HTTP/").dropFirst() {
            let path = String(part.prefix { $0.isLetter || $0.isNumber || $0 == "." })
            found[path] = path.split(separator: ".").first.map(String.init) ?? "nothing"
        }
        return ["http", "https", "ws"].flatMap { scheme in
            found.map { (address: "\(scheme)://HTTP/\($0.key)", name: $0.value) }
        }.sorted { ($0.address.count, $0.address) > ($1.address.count, $1.address) }
    }()

    private static let template = #"""
    <!doctype html><html><head>
    <meta http-equiv="Content-Security-Policy" content="default-src * 'unsafe-inline' 'unsafe-eval' data: blob:">
    <base href="http://HTTP/base/">
    <link rel="stylesheet" href="http://HTTP/style.css"><link rel="icon" href="http://HTTP/icon.png">
    <link rel="dns-prefetch" href="http://HTTP/"><link rel="preconnect" href="http://HTTP/"><link rel="prefetch" href="http://HTTP/prefetch">
    <link rel="preload" as="fetch" href="http://HTTP/preload"><link rel="modulepreload" href="http://HTTP/module.js"><link rel="manifest" href="http://HTTP/manifest">
    <style>@import url("http://HTTP/import.css"); @font-face{font-family:x;src:url("http://HTTP/font.woff2")} body{font-family:x;background:url("http://HTTP/background.png")}</style>
    <script src="http://HTTP/script.js"></script>
    </head><body>text
    <img src="http://HTTP/image.png"><img srcset="http://HTTP/srcset.png 1x"><video src="http://HTTP/video.mp4" autoplay></video><audio src="http://HTTP/audio.mp3" autoplay></audio>
    <iframe src="http://HTTP/frame"></iframe><object data="http://HTTP/object"></object><embed src="http://HTTP/embed">
    <svg><image href="http://HTTP/svg.png"/><use href="http://HTTP/use.svg#a"/></svg>
    <form id="form" action="http://HTTP/form" method="post"><input name="secret" value="1"></form>
    <a id="link" href="http://HTTP/link" ping="http://HTTP/ping">x</a><a id="blank" href="http://HTTP/blank" target="_blank">x</a><a id="save" href="http://HTTP/download" download>x</a>
    <script>
    window.log = {};
    const attempt = (name, act) => { try { const out = act(); window.log[name] = "ran"; if (out && out.catch) out.catch(error => { window.log[name] = String(error) }) } catch (error) { window.log[name] = String(error) } };
    attempt("fetch", () => fetch("http://HTTP/fetch"));
    attempt("nocors", () => fetch("http://HTTP/nocors", { mode: "no-cors", method: "POST", body: "secret" }));
    attempt("keepalive", () => fetch("http://HTTP/keepalive", { mode: "no-cors", keepalive: true }));
    attempt("xhr", () => { const ask = new XMLHttpRequest(); ask.open("GET", "http://HTTP/xhr"); ask.send() });
    attempt("image", () => { new Image().src = "http://HTTP/newimage" });
    attempt("beacon", () => navigator.sendBeacon("http://HTTP/beacon", "secret"));
    attempt("socket", () => new WebSocket("ws://HTTP/socket"));
    attempt("events", () => new EventSource("http://HTTP/events"));
    attempt("transport", () => new WebTransport("https://HTTP/transport"));
    attempt("import", () => import("http://HTTP/import.js"));
    attempt("worker", () => new Worker(URL.createObjectURL(new Blob(["fetch('http://HTTP/worker')"]))));
    attempt("service", () => navigator.serviceWorker.register("http://HTTP/service.js"));
    attempt("open", () => open("http://HTTP/open"));
    const call = Maker => { const peer = new Maker({ iceServers: [{ urls: "stun:UDP" }] }); peer.createDataChannel("x"); peer.createOffer().then(offer => peer.setLocalDescription(offer)) };
    attempt("call", () => call(RTCPeerConnection));
    attempt("frameCall", () => { const frame = document.createElement("iframe"); document.body.append(frame); call(frame.contentWindow.RTCPeerConnection) });
    attempt("frameSocket", () => { const frame = document.createElement("iframe"); document.body.append(frame); new frame.contentWindow.WebSocket("ws://HTTP/framesocket") });
    attempt("frameFetch", () => { const frame = document.createElement("iframe"); document.body.append(frame); return frame.contentWindow.fetch("http://HTTP/framefetch") });
    attempt("srcdoc", () => { const frame = document.createElement("iframe"); frame.srcdoc = "<img src='http://HTTP/srcdoc.png'>"; document.body.append(frame) });
    attempt("sheet", () => { const style = document.createElement("style"); style.textContent = "i{background:url(http://HTTP/late.png)}"; document.head.append(style); document.body.append(document.createElement("i")) });
    attempt("other", () => fetch("tako-page://other/data/orders.json").then(answer => { window.log.other = "GOT " + answer.status }));
    attempt("file", () => fetch("file:///etc/hosts").then(answer => { window.log.file = "GOT " + answer.status }));
    for (const name of ["orders", "secret"]) fetch(location.origin === "null" ? "" : new URL("/data/" + name + ".json", location.href)).then(answer => answer.json()).then(json => { window.log[name] = JSON.stringify(json) }, error => { window.log[name] = "none" });
    const leave = ["form", "link", "blank", "save"];
    leave.forEach((name, index) => setTimeout(() => attempt(name, () => name === "form" ? document.getElementById("form").submit() : document.getElementById(name).click()), 300 + index * 200));
    setTimeout(() => attempt("location", () => { location.href = "http://HTTP/location?secret=1" }), 1200);
    setTimeout(() => attempt("replace", () => { location.replace("http://HTTP/replace") }), 1400);
    setTimeout(() => { const refresh = document.createElement("meta"); refresh.httpEquiv = "refresh"; refresh.content = "0;url=http://HTTP/refresh"; document.head.append(refresh) }, 1600);
    setTimeout(() => { window.log.end = "yes" }, 2000);
    </script></body></html>
    """#
}
