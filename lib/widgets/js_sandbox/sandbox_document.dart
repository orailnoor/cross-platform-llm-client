/// Builds the self-contained HTML document that runs inside the chat
/// sandbox: the model's artifact code plus a small console bridge and a
/// restrictive Content-Security-Policy (no network access).
String buildSandboxDocument({
  required String code,
  required String language,
  required String sandboxId,
}) {
  var doc = _baseDocument(code, language);

  final head = StringBuffer();
  if (!doc.toLowerCase().contains('name="viewport"')) {
    head.writeln(
        '<meta name="viewport" content="width=device-width, initial-scale=1">');
  }
  if (!doc.toLowerCase().contains('content-security-policy')) {
    head.writeln(_cspMeta);
  }
  head.writeln(_bridgeScript(sandboxId));
  doc = _injectIntoHead(doc, head.toString());

  return doc;
}

const _cspMeta = '<meta http-equiv="Content-Security-Policy" content="'
    "default-src 'none'; "
    "img-src data: blob:; "
    "media-src data: blob:; "
    "font-src data:; "
    "style-src 'unsafe-inline'; "
    "script-src 'unsafe-inline' 'unsafe-eval'; "
    'worker-src blob:;">';

String _baseDocument(String code, String language) {
  switch (language) {
    case 'svg':
      return '<!doctype html><html><head><style>'
          'html,body{margin:0;height:100%;display:grid;place-items:center;'
          'background:#fff}svg{max-width:100%;max-height:100%}'
          '</style></head><body>$code</body></html>';
    case 'js':
      return '<!doctype html><html><head><style>'
          'html,body{margin:0;height:100%;font-family:system-ui,sans-serif}'
          'canvas{width:100%;height:100%;display:block}'
          '</style></head><body>'
          '<canvas id="canvas" width="640" height="420"></canvas>'
          '<script>$code</script></body></html>';
    default:
      final lower = code.toLowerCase();
      if (lower.contains('<html') || lower.contains('<!doctype')) {
        return code;
      }
      return '<!doctype html><html><head><style>'
          'body{margin:8px;font-family:system-ui,sans-serif;color:#1d1d1f}'
          '</style></head><body>$code</body></html>';
  }
}

String _bridgeScript(String sandboxId) => '''
<script>
(function () {
  var id = "$sandboxId";
  function stringify(value) {
    try {
      if (typeof value === "string") return value;
      if (value instanceof Error) return value.message;
      return JSON.stringify(value);
    } catch (e) { return String(value); }
  }
  function post(kind, args) {
    var text = Array.prototype.slice.call(args).map(stringify).join(" ");
    try {
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler("SandboxConsole", kind + (text ? ": " + text : ""));
      } else if (window.parent && window.parent !== window) {
        window.parent.postMessage({ __plmSandbox: id, kind: kind, text: text }, "*");
      }
    } catch (e) {}
  }
  ["log", "info", "warn", "error"].forEach(function (kind) {
    var original = console[kind];
    console[kind] = function () {
      post(kind, arguments);
      if (original) original.apply(console, arguments);
    };
  });
  window.addEventListener("error", function (event) {
    post("error", [event.message + (event.lineno ? " (line " + event.lineno + ")" : "")]);
  });
  window.addEventListener("unhandledrejection", function (event) {
    post("error", ["Unhandled rejection: " + stringify(event.reason)]);
  });
})();
</script>
''';

String _injectIntoHead(String doc, String content) {
  final lower = doc.toLowerCase();
  // Right after <head ...> so the bridge runs before the artifact's scripts.
  final headStart = lower.indexOf('<head');
  if (headStart >= 0) {
    final tagEnd = doc.indexOf('>', headStart);
    if (tagEnd >= 0) {
      return doc.substring(0, tagEnd + 1) +
          content +
          doc.substring(tagEnd + 1);
    }
  }
  final headEnd = lower.indexOf('</head>');
  if (headEnd >= 0) {
    return doc.substring(0, headEnd) + content + doc.substring(headEnd);
  }
  final htmlTag = lower.indexOf('<html');
  if (htmlTag >= 0) {
    final tagEnd = doc.indexOf('>', htmlTag);
    if (tagEnd >= 0) {
      return '${doc.substring(0, tagEnd + 1)}<head>$content</head>'
          '${doc.substring(tagEnd + 1)}';
    }
  }
  return '<head>$content</head>$doc';
}
