// 内容由宿主以 JSON 字面量注入 window.__waiPreview;只经 hljs 转义或 textContent 落进页面。
// 之后改了内容,宿主调 window.__waiRender(payload) 原地重画,不重新载入页面(重新载入会闪一下)。
(function () {
  // 把 hljs 输出的 HTML 按换行拆成逐行 <span class="line">,跨行 token 在行尾闭合、下行为续开,
  // 保证每行独立的紧凑行高与上下均分留白,解决 WebKit 中英文混排选区不垂直居中的问题。
  function splitHighlightedLines(html) {
    var lines = html.split("\n");
    if (lines.length > 1 && lines[lines.length - 1] === "") lines.pop();
    var openTags = [];
    var out = new Array(lines.length);
    var tagRe = /<\/?span\b[^>]*>/g;
    for (var i = 0; i < lines.length; i++) {
      var prefix = openTags.join("");
      var line = lines[i];
      tagRe.lastIndex = 0;
      var match;
      while ((match = tagRe.exec(line)) !== null) {
        if (match[0].charCodeAt(1) === 47) {
          openTags.pop();
        } else {
          openTags.push(match[0]);
        }
      }
      var suffix = "";
      for (var k = openTags.length - 1; k >= 0; k--) suffix += "</span>";
      var body = prefix + line + suffix;
      out[i] = '<span class="line" data-line="' + (i + 1) + '">' + (body || "\u200B") + "</span>";
    }
    return out.join("");
  }

  function escapeHTML(text) {
    return text.replace(/[&<>]/g, function (c) {
      return c === "&" ? "&amp;" : c === "<" ? "&lt;" : "&gt;";
    });
  }

  function render(payload) {
    payload = payload || { text: "", language: null, lineCount: 0 };
    var text = String(payload.text || "");
    var lines = Math.max(1, payload.lineCount | 0);

    var numbers = new Array(lines);
    for (var i = 0; i < lines; i++) numbers[i] = i + 1;
    document.querySelector(".gutter").textContent = numbers.join("\n");

    var code = document.querySelector(".source code");
    code.className = "hljs";
    var language = payload.language;
    var highlighted;
    if (language && window.hljs && hljs.getLanguage(language)) {
      highlighted = hljs.highlight(text, { language: language, ignoreIllegals: true }).value;
      code.classList.add("language-" + language);
    } else {
      highlighted = escapeHTML(text);
    }
    code.innerHTML = splitHighlightedLines(highlighted);
  }

  // 复制时剥掉空行占位零宽空格
  document.addEventListener("copy", function (event) {
    var sel = window.getSelection();
    if (!sel || sel.isCollapsed) return;
    var text = sel.toString().replace(/\u200B/g, "");
    event.clipboardData.setData("text/plain", text);
    event.preventDefault();
  });

  window.__waiRender = render;
  render(window.__waiPreview);

  // 滚动位置报给宿主:切到编辑器时停在同一行
  var pending = false;
  window.addEventListener("scroll", function () {
    if (pending) return;
    pending = true;
    requestAnimationFrame(function () {
      pending = false;
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (handlers && handlers.waiScroll) handlers.waiScroll.postMessage(window.scrollY);
    });
  });
})();
