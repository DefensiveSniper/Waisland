// WAI 右侧面板的 Word、Excel、PowerPoint 预览:docx 交给 docx-preview,xlsx 用 ExcelJS,pptx 用 pptx-renderer。
// 选中的内容报给原生层,由它弹「回复」发进会话。
(() => {
  'use strict';

  const view = document.getElementById('view');
  const statusLine = document.getElementById('status');
  const post = (message) => {
    try { window.webkit.messageHandlers.waiOffice.postMessage(message); } catch (_) {}
  };
  const box = (r) => ({ x: r.left, y: r.top, width: r.width, height: r.height });
  const showStatus = (text) => {
    statusLine.textContent = text || '';
    statusLine.hidden = !text;
  };

  const loadedScripts = new Set();
  const loadScript = (src) => loadedScripts.has(src) ? Promise.resolve() : new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.src = src;
    script.onload = () => { loadedScripts.add(src); resolve(); };
    script.onerror = () => reject(new Error('载入失败:' + src));
    document.head.append(script);
  });

  let current = null;
  let turn = 0;

  async function open({ format, revision, keep }) {
    const mine = ++turn;
    const kept = keep && current && current.format === format ? current.state() : null;
    if (!kept) showStatus('正在打开…');
    try {
      const response = await fetch('document?v=' + revision, { cache: 'no-store' });
      if (!response.ok) throw new Error('读不到文件');
      const data = await response.arrayBuffer();
      const next = format === 'docx' ? await wordView(data)
        : format === 'pptx' ? await pptxView(data)
        : await sheetView(data);
      if (mine !== turn) { next.dispose(); return; }
      if (current) current.dispose();
      view.replaceChildren(next.element);
      current = next;
      next.format = format;
      next.shown(kept);
      showStatus('');
      post({ type: 'selection', selection: null });
    } catch (error) {
      if (mine === turn) {
        showStatus('');
        post({ type: 'failed', message: String(error && error.message || error) });
      }
    }
  }

  // MARK: Word

  async function wordView(source) {
    await loadScript('jszip.min.js');
    await loadScript('docx-preview.min.js');
    await loadScript('paginate.js');
    const paginator = window.WAIPaginate;
    const { data, rows, layout } = await paginator.prepare(source);
    const scroll = document.createElement('div');
    scroll.className = 'word-scroll';
    const stage = document.createElement('div');
    stage.className = 'word-stage';
    const pages = document.createElement('div');
    pages.className = 'word-pages';
    const styles = document.createElement('div');
    stage.append(pages);
    scroll.append(styles, stage);
    // 先挂到文档里(藏着)再渲染:分页要量真实高度
    scroll.style.visibility = 'hidden';
    scroll.style.position = 'absolute';
    scroll.style.inset = '0';
    document.body.append(scroll);
    try {
      const options = {
        className: 'docx', inWrapper: true, breakPages: true, ignoreLastRenderedPageBreak: false,
        renderHeaders: true, renderFooters: true, renderFootnotes: true, renderEndnotes: true,
        useBase64URL: false,
      };
      const parsed = await window.docx.parseAsync(data, options);
      const sections = paginator.annotate(parsed, rows);
      for (const node of await window.docx.renderDocument(parsed, options)) {
        (node.nodeName === 'STYLE' ? styles : pages).append(node);
      }
      // 字体和图片到位后高度才准
      pages.getBoundingClientRect();
      await document.fonts.ready;
      await Promise.all([...pages.querySelectorAll('img')].map((image) => image.decode().catch(() => {})));
      await paginator.paginate(pages.querySelector('.docx-wrapper'), parsed, sections, options, layout);
    } catch (error) {
      scroll.remove();
      throw error;
    }
    scroll.remove();
    scroll.style.cssText = '';

    let scale = 1;
    const fit = () => {
      pages.style.transform = 'none';
      pages.style.width = 'max-content';
      const width = pages.offsetWidth;
      const height = pages.offsetHeight;
      const room = scroll.clientWidth - 16;
      scale = width > 0 ? Math.min(1, room / width) : 1;
      pages.style.transform = 'scale(' + scale + ')';
      stage.style.width = width * scale + 'px';
      stage.style.height = height * scale + 'px';
    };
    const resize = new ResizeObserver(() => { fit(); reportText(); });
    let frame = 0;
    const onScroll = () => {
      if (frame) return;
      frame = requestAnimationFrame(() => { frame = 0; reportText(); });
    };
    const reportText = () => {
      const selection = getSelection();
      if (!selection || selection.isCollapsed || !selection.rangeCount
          || !pages.contains(selection.anchorNode)) {
        post({ type: 'selection', selection: null });
        return;
      }
      const text = paginator.joined(selection.toString()).trim();
      const rects = [...selection.getRangeAt(0).getClientRects()].filter((r) => r.width > 0 && r.height > 0);
      if (!text || !rects.length) {
        post({ type: 'selection', selection: null });
        return;
      }
      post({ type: 'selection', selection: { text, first: box(rects[0]), last: box(rects[rects.length - 1]) } });
    };
    const onUp = () => setTimeout(reportText, 0);
    const onChange = () => {
      const selection = getSelection();
      if (!selection || selection.isCollapsed) post({ type: 'selection', selection: null });
    };
    const onKey = (event) => { if (event.shiftKey || event.key === 'Shift') reportText(); };
    // 跨页选中时,被分页切开的段落复制出来仍是一段
    const onCopy = (event) => {
      const selection = getSelection();
      if (!selection || !pages.contains(selection.anchorNode)) return;
      const text = selection.toString();
      if (!text.includes(paginator.joiner)) return;
      event.clipboardData.setData('text/plain', paginator.joined(text));
      event.preventDefault();
    };

    return {
      element: scroll,
      state: () => ({ top: scroll.scrollTop / (stage.offsetHeight || 1) }),
      shown(kept) {
        fit();
        resize.observe(scroll);
        resize.observe(pages);
        scroll.addEventListener('scroll', onScroll, { passive: true });
        document.addEventListener('mouseup', onUp);
        document.addEventListener('keyup', onKey);
        document.addEventListener('selectionchange', onChange);
        document.addEventListener('copy', onCopy);
        if (kept) scroll.scrollTop = kept.top * stage.offsetHeight;
      },
      clear() { getSelection().removeAllRanges(); },
      /** 框选:框里的文字和所在页码 */
      regionText(rect) {
        const hit = (r) => r.right > rect.x && r.left < rect.x + rect.width && r.bottom > rect.y && r.top < rect.y + rect.height;
        const inside = (r) => {
          const x = r.left + r.width / 2;
          const y = r.top + r.height / 2;
          return r.height > 0 && x >= rect.x && x <= rect.x + rect.width && y >= rect.y && y <= rect.y + rect.height;
        };
        const range = document.createRange();
        const numbers = [];
        let text = '';
        let block = null;
        [...pages.querySelectorAll('section.docx')].forEach((page, index) => {
          if (!hit(page.getBoundingClientRect())) return;
          numbers.push(index + 1);
          const walker = document.createTreeWalker(page, NodeFilter.SHOW_TEXT);
          while (walker.nextNode() && text.length < quoteChars) {
            const node = walker.currentNode;
            range.selectNodeContents(node);
            if (![...range.getClientRects()].some(hit)) continue;
            let piece = '';
            for (let k = 0; k < node.length; k += 1) {
              range.setStart(node, k);
              range.setEnd(node, k + 1);
              if (inside(range.getBoundingClientRect())) piece += node.data[k];
            }
            if (!piece) continue;
            const owner = node.parentElement.closest('p, td, th');
            if (text && owner !== block) text += '\n';
            block = owner;
            text += piece;
          }
        });
        const label = !numbers.length ? ''
          : numbers.length === 1 ? '第 ' + numbers[0] + ' 页'
          : '第 ' + numbers[0] + ' 至 ' + numbers[numbers.length - 1] + ' 页';
        return { text: paginator.joined(text).trim().slice(0, quoteChars), label: label ? label + ' ' : '' };
      },
      dispose() {
        resize.disconnect();
        scroll.removeEventListener('scroll', onScroll);
        document.removeEventListener('mouseup', onUp);
        document.removeEventListener('keyup', onKey);
        document.removeEventListener('selectionchange', onChange);
        document.removeEventListener('copy', onCopy);
        // 嵌入字体和图片的临时地址随页面释放
        scroll.remove();
      },
    };
  }

  // MARK: PowerPoint

  let pptxModulePromise = null;
  const loadPptxModule = () => {
    if (!pptxModulePromise) {
      pptxModulePromise = import('./pptx-renderer.browser.es.js').catch((error) => {
        pptxModulePromise = null;
        throw error;
      });
    }
    return pptxModulePromise;
  };

  async function pptxView(source) {
    const mod = await loadPptxModule();
    const files = await mod.parseZipLazyMedia(source, mod.RECOMMENDED_ZIP_LIMITS);
    const presentation = mod.buildPresentation(files, { lazySlides: true });
    if (!presentation.slides || !presentation.slides.length) throw new Error('没有可显示的幻灯片');

    const scroll = document.createElement('div');
    scroll.className = 'pptx-scroll';
    const stage = document.createElement('div');
    stage.className = 'pptx-stage';
    scroll.append(stage);

    let viewer = null;
    let disposed = false;
    let frame = 0;

    const reportText = () => {
      const selection = getSelection();
      if (!selection || selection.isCollapsed || !selection.rangeCount
          || !stage.contains(selection.anchorNode)) {
        post({ type: 'selection', selection: null });
        return;
      }
      const text = selection.toString().trim();
      const rects = [...selection.getRangeAt(0).getClientRects()].filter((r) => r.width > 0 && r.height > 0);
      if (!text || !rects.length) {
        post({ type: 'selection', selection: null });
        return;
      }
      post({ type: 'selection', selection: { text, first: box(rects[0]), last: box(rects[rects.length - 1]) } });
    };
    const onScroll = () => {
      if (frame) return;
      frame = requestAnimationFrame(() => { frame = 0; reportText(); });
    };
    const onUp = () => setTimeout(reportText, 0);
    const onChange = () => {
      const selection = getSelection();
      if (!selection || selection.isCollapsed) post({ type: 'selection', selection: null });
    };
    const onKey = (event) => { if (event.shiftKey || event.key === 'Shift') reportText(); };

    return {
      element: scroll,
      state: () => ({ top: scroll.scrollTop / (scroll.scrollHeight || 1) }),
      shown(kept) {
        viewer = new mod.PptxViewer(stage, {
          fitMode: 'contain',
          scrollContainer: scroll,
          externalMedia: 'block',
          pdfjs: false,
        });
        viewer.load(presentation);
        // 超过 40 页再开窗口化按需挂载,常规演示文稿整份留在 DOM 里,切回面板或滚动不闪白
        const large = presentation.slides.length > 40;
        const listOptions = large
          ? { windowed: true, initialSlides: 6, batchSize: 6 }
          : { windowed: false, batchSize: 12 };
        viewer.renderList(listOptions).then(() => {
          if (!disposed && kept) scroll.scrollTop = kept.top * scroll.scrollHeight;
        }).catch(() => {
          if (!disposed) post({ type: 'failed', message: '幻灯片渲染失败' });
        });
        scroll.addEventListener('scroll', onScroll, { passive: true });
        document.addEventListener('mouseup', onUp);
        document.addEventListener('keyup', onKey);
        document.addEventListener('selectionchange', onChange);
      },
      clear() { getSelection().removeAllRanges(); },
      /** 框选:框里的文字和所在页码 */
      regionText(rect) {
        const hit = (r) => r.right > rect.x && r.left < rect.x + rect.width && r.bottom > rect.y && r.top < rect.y + rect.height;
        const inside = (r) => {
          const x = r.left + r.width / 2;
          const y = r.top + r.height / 2;
          return r.height > 0 && x >= rect.x && x <= rect.x + rect.width && y >= rect.y && y <= rect.y + rect.height;
        };
        const range = document.createRange();
        const numbers = [];
        let text = '';
        let block = null;
        [...stage.querySelectorAll('[data-slide-index]')].forEach((slide) => {
          if (!hit(slide.getBoundingClientRect())) return;
          const index = Number(slide.dataset.slideIndex);
          if (!Number.isNaN(index)) numbers.push(index + 1);
          const walker = document.createTreeWalker(slide, NodeFilter.SHOW_TEXT);
          while (walker.nextNode() && text.length < quoteChars) {
            const node = walker.currentNode;
            if (!node.data || !node.data.trim()) continue;
            range.selectNodeContents(node);
            if (![...range.getClientRects()].some(hit)) continue;
            let piece = '';
            for (let k = 0; k < node.length; k += 1) {
              range.setStart(node, k);
              range.setEnd(node, k + 1);
              if (inside(range.getBoundingClientRect())) piece += node.data[k];
            }
            if (!piece) continue;
            const owner = node.parentElement && node.parentElement.closest('p, div, td, th, li, tspan');
            if (text && owner !== block) text += '\n';
            block = owner;
            text += piece;
          }
        });
        const label = !numbers.length ? ''
          : numbers.length === 1 ? '第 ' + numbers[0] + ' 页'
          : '第 ' + numbers[0] + ' 至 ' + numbers[numbers.length - 1] + ' 页';
        return { text: text.trim().slice(0, quoteChars), label: label ? label + ' ' : '' };
      },
      dispose() {
        disposed = true;
        if (frame) { cancelAnimationFrame(frame); frame = 0; }
        scroll.removeEventListener('scroll', onScroll);
        document.removeEventListener('mouseup', onUp);
        document.removeEventListener('keyup', onKey);
        document.removeEventListener('selectionchange', onChange);
        if (viewer) { viewer.destroy(); viewer = null; }
        scroll.remove();
      },
    };
  }

  // MARK: Excel

  const rowBatch = 200;
  const quoteRows = 200;
  const quoteChars = 8000;
  const indexedColors = ['000000','FFFFFF','FF0000','00FF00','0000FF','FFFF00','FF00FF','00FFFF','000000','FFFFFF','FF0000','00FF00','0000FF','FFFF00','FF00FF','00FFFF','800000','008000','000080','808000','800080','008080','C0C0C0','808080','9999FF','993366','FFFFCC','CCFFFF','660066','FF8080','0066CC','CCCCFF','000080','FF00FF','FFFF00','00FFFF','800080','800000','008080','0000FF','00CCFF','CCFFFF','CCFFCC','FFFF99','99CCFF','FF99CC','CC99FF','FFCC99','3366FF','33CCCC','99CC00','FFCC00','FF9900','FF6600','666699','969696','003366','339966','003300','333300','993300','993366','333399','333333'];
  const defaultTheme = ['FFFFFF','000000','E7E6E6','44546A','4472C4','ED7D31','A5A5A5','FFC000','5B9BD5','70AD47','0563C1','954F72'];

  const columnName = (n) => {
    let name = '';
    while (n > 0) {
      const m = (n - 1) % 26;
      name = String.fromCharCode(65 + m) + name;
      n = (n - 1 - m) / 26;
    }
    return name;
  };
  const escapeHTML = (text) => text.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

  function themePalette(workbook) {
    const xml = (workbook._themes && workbook._themes.theme1) || (workbook.model && workbook.model.themes && workbook.model.themes.theme1);
    if (!xml) return defaultTheme;
    const doc = new DOMParser().parseFromString(xml, 'application/xml');
    const names = ['lt1','dk1','lt2','dk2','accent1','accent2','accent3','accent4','accent5','accent6','hlink','folHlink'];
    return names.map((name, index) => {
      const node = doc.getElementsByTagNameNS('*', name)[0];
      const color = node && node.firstElementChild;
      return (color && (color.getAttribute('lastClr') || color.getAttribute('val'))) || defaultTheme[index];
    });
  }

  function applyTint(hex, tint) {
    if (!tint) return hex;
    const channel = (i) => parseInt(hex.slice(i, i + 2), 16) / 255;
    const r = channel(0), g = channel(2), b = channel(4);
    const max = Math.max(r, g, b), min = Math.min(r, g, b);
    let h = 0, s = 0, l = (max + min) / 2;
    if (max !== min) {
      const d = max - min;
      s = l > .5 ? d / (2 - max - min) : d / (max + min);
      h = max === r ? (g - b) / d + (g < b ? 6 : 0) : max === g ? (b - r) / d + 2 : (r - g) / d + 4;
      h /= 6;
    }
    l = tint < 0 ? l * (1 + tint) : l * (1 - tint) + tint;
    const q = l < .5 ? l * (1 + s) : l + s - l * s, p = 2 * l - q;
    const part = (t) => {
      t = (t + 1) % 1;
      const v = t < 1/6 ? p + (q - p) * 6 * t : t < 1/2 ? q : t < 2/3 ? p + (q - p) * (2/3 - t) * 6 : p;
      return Math.round(v * 255).toString(16).padStart(2, '0');
    };
    return s === 0 ? part(0).repeat(0) + [l, l, l].map((v) => Math.round(v * 255).toString(16).padStart(2, '0')).join('')
      : part(h + 1/3) + part(h) + part(h - 1/3);
  }

  function colorOf(color, theme) {
    if (!color) return null;
    if (color.argb) return '#' + String(color.argb).slice(-6);
    if (color.theme !== undefined) return '#' + applyTint(theme[color.theme] || '000000', color.tint);
    if (color.indexed !== undefined) return indexedColors[color.indexed] ? '#' + indexedColors[color.indexed] : null;
    return null;
  }

  const borderStyles = {
    thin: '1px solid', hair: '1px dotted', dotted: '1px dotted', dashed: '1px dashed', dashDot: '1px dashed',
    dashDotDot: '1px dashed', medium: '2px solid', mediumDashed: '2px dashed', mediumDashDot: '2px dashed',
    mediumDashDotDot: '2px dashed', slantDashDot: '2px dashed', thick: '3px solid', double: '3px double',
  };

  function styleOf(style, theme, cache) {
    if (!style) return '';
    if (cache.has(style)) return cache.get(style);
    const css = [];
    const font = style.font;
    if (font) {
      if (font.name) css.push('font-family:"' + font.name.replace(/"/g, '') + '","PingFang SC",sans-serif');
      if (font.size) css.push('font-size:' + font.size + 'pt');
      if (font.bold) css.push('font-weight:bold');
      if (font.italic) css.push('font-style:italic');
      const lines = [font.underline && 'underline', font.strike && 'line-through'].filter(Boolean);
      if (lines.length) css.push('text-decoration:' + lines.join(' '));
      const color = colorOf(font.color, theme);
      if (color) css.push('color:' + color);
    }
    const fill = style.fill;
    if (fill && fill.type === 'pattern' && fill.pattern && fill.pattern !== 'none') {
      const color = colorOf(fill.fgColor, theme) || colorOf(fill.bgColor, theme);
      if (color) css.push('background:' + color);
    }
    const align = style.alignment;
    if (align) {
      if (['left', 'center', 'right', 'justify'].includes(align.horizontal)) css.push('text-align:' + align.horizontal);
      if (align.horizontal === 'centerContinuous') css.push('text-align:center');
      const vertical = { top: 'top', middle: 'middle', bottom: 'bottom' }[align.vertical];
      if (vertical) css.push('vertical-align:' + vertical);
      if (align.indent) css.push('padding-left:' + (3 + align.indent * 8) + 'px');
    }
    const border = style.border;
    if (border) {
      for (const side of ['top', 'left', 'bottom', 'right']) {
        const edge = border[side];
        if (edge && edge.style && borderStyles[edge.style]) {
          css.push('border-' + side + ':' + borderStyles[edge.style] + ' ' + (colorOf(edge.color, theme) || '#000'));
        }
      }
    }
    const text = css.join(';');
    cache.set(style, text);
    return text;
  }

  function serialOf(date) { return (date.getTime() - Date.UTC(1899, 11, 30)) / 86400000; }

  // ExcelJS 读格式时去掉了转义符,「yyyy年m月」里的中文要重新加引号,格式化库才认
  const quotedLiterals = (format) => format.replace(/"[^"]*"|\[[^\]]*\]|[^\x00-\x7F]+/g,
    (part) => (part[0] === '"' || part[0] === '[' ? part : '"' + part + '"'));

  function formatted(value, format) {
    try { return window.SSF.format(quotedLiterals(format || 'General'), value); } catch (_) { return String(value); }
  }

  /** 单元格显示出来的文字与它默认靠哪边 */
  function displayOf(cell) {
    let value = cell.value;
    if (value === null || value === undefined) return { text: '', align: '' };
    if (typeof value === 'object' && !(value instanceof Date)) {
      if (value.richText) return { text: value.richText.map((t) => t.text).join(''), align: '' };
      if (value.error) return { text: value.error, align: 'center' };
      if (value.hyperlink) {
        const shown = value.text;
        return { text: shown && shown.richText ? shown.richText.map((t) => t.text).join('') : String(shown ?? value.hyperlink), align: '' };
      }
      if ('formula' in value || 'sharedFormula' in value) {
        value = value.result;
        if (value === null || value === undefined) return { text: '', align: '' };
        if (typeof value === 'object' && value.error) return { text: value.error, align: 'center' };
      }
    }
    if (value instanceof Date) {
      return { text: formatted(serialOf(value), cell.numFmt || 'yyyy-mm-dd'), align: 'right' };
    }
    if (typeof value === 'number') return { text: formatted(value, cell.numFmt), align: 'right' };
    if (typeof value === 'boolean') return { text: value ? 'TRUE' : 'FALSE', align: 'center' };
    return { text: String(value), align: '' };
  }

  async function sheetView(data) {
    await loadScript('ssf.js');
    await loadScript('exceljs.bare.min.js');
    const workbook = new window.ExcelJS.Workbook();
    await workbook.xlsx.load(data);
    const sheets = workbook.worksheets.filter((sheet) => (sheet.state || 'visible') === 'visible');
    if (!sheets.length) throw new Error('没有可显示的工作表');
    const theme = themePalette(workbook);
    const styleCache = new Map();

    const element = document.createElement('div');
    element.style.cssText = 'flex:1;min-height:0;display:flex;flex-direction:column;';
    const scroll = document.createElement('div');
    scroll.className = 'sheet-scroll';
    const inner = document.createElement('div');
    inner.className = 'sheet-inner';
    scroll.append(inner);
    element.append(scroll);
    const tabs = document.createElement('div');
    tabs.className = 'sheet-tabs';
    if (sheets.length > 1) element.append(tabs);

    let active = 0;
    let model = null;
    let range = null;
    let dragging = null;
    let frame = 0;

    function measure(sheet) {
      let rows = 0, columns = 0;
      sheet.eachRow({ includeEmpty: false }, (row, r) => {
        row.eachCell({ includeEmpty: false }, (cell, c) => {
          if (cell.value !== null && cell.value !== undefined) {
            rows = Math.max(rows, r);
            columns = Math.max(columns, c);
          }
        });
      });
      const merges = [];
      for (const merge of Object.values(sheet._merges || {})) {
        const m = merge.model || merge;
        if (m.top === undefined) continue;
        merges.push({ top: m.top, left: m.left, bottom: m.bottom, right: m.right });
        if (m.top <= rows || m.left <= columns) {
          rows = Math.max(rows, m.bottom);
          columns = Math.max(columns, m.right);
        }
      }
      return { rows, columns, merges };
    }

    function rowHTML(sheet, r) {
      const row = sheet.getRow(r);
      if (row.hidden) return '';
      const height = row.height ? row.height * 4 / 3 : model.rowHeight;
      let html = '<tr style="height:' + height + 'px"><th data-row="' + r + '">' + r + '</th>';
      for (let c = 1; c <= model.columns; c += 1) {
        if (model.hiddenColumns.has(c)) continue;
        const merge = model.mergeAt.get(r + ':' + c);
        if (merge && (merge.top !== r || merge.left !== c)) continue;
        const cell = row.getCell(c);
        const shown = displayOf(cell);
        const style = cell.style || {};
        const align = style.alignment || {};
        const classes = [];
        if (align.wrapText) classes.push('wrap');
        else if (shown.text && !shown.align && !merge && !align.horizontal && c < model.columns
          && displayOf(row.getCell(c + 1)).text === '') classes.push('spill');
        let css = styleOf(style, theme, styleCache);
        if (shown.align && !align.horizontal) css += (css ? ';' : '') + 'text-align:' + shown.align;
        let span = '';
        if (merge) {
          let columnsAcross = 0;
          for (let x = merge.left; x <= merge.right; x += 1) if (!model.hiddenColumns.has(x)) columnsAcross += 1;
          let rowsAcross = 0;
          for (let y = merge.top; y <= merge.bottom; y += 1) if (!sheet.getRow(y).hidden) rowsAcross += 1;
          span = ' colspan="' + columnsAcross + '" rowspan="' + rowsAcross + '"';
        }
        html += '<td data-row="' + r + '" data-column="' + c + '"' + span
          + (classes.length ? ' class="' + classes.join(' ') + '"' : '')
          + (css ? ' style="' + escapeHTML(css) + '"' : '') + '>' + escapeHTML(shown.text) + '</td>';
      }
      return html + '</tr>';
    }

    function appendRows() {
      if (!model || model.next > model.rows) return;
      const end = Math.min(model.rows, model.next + rowBatch - 1);
      let html = '';
      for (let r = model.next; r <= end; r += 1) html += rowHTML(model.sheet, r);
      model.body.insertAdjacentHTML('beforeend', html);
      model.next = end + 1;
    }

    function fillViewport() {
      while (model && model.next <= model.rows && scroll.scrollHeight <= scroll.scrollTop + scroll.clientHeight + 400) {
        appendRows();
      }
    }

    function showSheet(index, position) {
      active = index;
      clearRange(false);
      [...tabs.children].forEach((button, i) => button.classList.toggle('on', i === index));
      const sheet = sheets[index];
      const { rows, columns, merges } = measure(sheet);
      inner.replaceChildren();
      scroll.scrollTop = 0;
      scroll.scrollLeft = 0;
      model = null;
      if (!rows || !columns) {
        const empty = document.createElement('div');
        empty.className = 'sheet-empty';
        empty.textContent = '这个工作表是空的';
        inner.append(empty);
        return;
      }
      const mergeAt = new Map();
      for (const merge of merges) {
        for (let r = merge.top; r <= merge.bottom; r += 1) {
          for (let c = merge.left; c <= merge.right; c += 1) mergeAt.set(r + ':' + c, merge);
        }
      }
      const hiddenColumns = new Set();
      let colgroup = '<col style="width:44px">';
      let head = '<tr><th class="corner"></th>';
      const defaultWidth = sheet.properties.defaultColWidth || 9;
      for (let c = 1; c <= columns; c += 1) {
        const column = sheet.getColumn(c);
        if (column.hidden) { hiddenColumns.add(c); continue; }
        const width = Math.round((column.width || defaultWidth) * 7 + 5);
        colgroup += '<col style="width:' + width + 'px">';
        head += '<th data-column="' + c + '">' + columnName(c) + '</th>';
      }
      head += '</tr>';
      const table = document.createElement('table');
      table.className = 'sheet';
      table.innerHTML = '<colgroup>' + colgroup + '</colgroup><thead>' + head + '</thead><tbody></tbody>';
      inner.append(table);
      const rowHeight = (sheet.properties.defaultRowHeight || 15) * 4 / 3;
      model = { sheet, rows, columns, merges, mergeAt, hiddenColumns, rowHeight, body: table.tBodies[0], head: table.tHead, next: 1 };
      fillViewport();
      if (position) {
        while (model.next <= model.rows && scroll.scrollHeight < position.top + scroll.clientHeight) appendRows();
        scroll.scrollTop = position.top;
        scroll.scrollLeft = position.left;
        fillViewport();
      }
    }

    function normalized(a, b) {
      const next = {
        top: Math.min(a.row, b.row), bottom: Math.max(a.row, b.row),
        left: Math.min(a.column, b.column), right: Math.max(a.column, b.column),
      };
      // 选区碰到合并单元格就把它整个包进来
      for (let changed = true; changed;) {
        changed = false;
        for (const m of model.merges) {
          const hit = m.top <= next.bottom && m.bottom >= next.top && m.left <= next.right && m.right >= next.left;
          if (hit && (m.top < next.top || m.bottom > next.bottom || m.left < next.left || m.right > next.right)) {
            next.top = Math.min(next.top, m.top);
            next.bottom = Math.max(next.bottom, m.bottom);
            next.left = Math.min(next.left, m.left);
            next.right = Math.max(next.right, m.right);
            changed = true;
          }
        }
      }
      return next;
    }

    const columnHead = (column, step) => {
      for (let c = column; c >= 1 && c <= model.columns; c += step) {
        const head = model.head.querySelector('th[data-column="' + c + '"]');
        if (head) return head;
      }
      return null;
    };
    const rowHead = (row, step) => {
      for (let r = row; r >= 1 && r < model.next; r += step) {
        const head = model.body.querySelector('th[data-row="' + r + '"]');
        if (head) return head;
      }
      return null;
    };

    /** 选区在滚动内容里的位置 */
    function rangeBox() {
      if (!range || !model) return null;
      const left = columnHead(range.left, 1), right = columnHead(range.right, -1);
      const top = rowHead(range.top, 1), bottom = rowHead(Math.min(range.bottom, model.next - 1), -1);
      if (!left || !right || !top || !bottom) return null;
      const origin = inner.getBoundingClientRect();
      const x = left.getBoundingClientRect().left - origin.left;
      const y = top.getBoundingClientRect().top - origin.top;
      return {
        x, y,
        width: right.getBoundingClientRect().right - origin.left - x,
        height: bottom.getBoundingClientRect().bottom - origin.top - y,
      };
    }

    function drawRange() {
      let mark = inner.querySelector('.sheet-range');
      const rect = rangeBox();
      if (!rect) { if (mark) mark.remove(); return; }
      if (!mark) {
        mark = document.createElement('div');
        mark.className = 'sheet-range';
        inner.append(mark);
      }
      mark.style.cssText = 'left:' + rect.x + 'px;top:' + rect.y + 'px;width:' + rect.width + 'px;height:' + rect.height + 'px';
    }

    function rangeName(area = range) {
      const start = columnName(area.left) + area.top;
      const end = columnName(area.right) + area.bottom;
      return start === end ? start : start + ':' + end;
    }

    function rangeText(area = range) {
      const lines = [];
      let length = 0;
      let cut = 0;
      for (let r = area.top; r <= area.bottom; r += 1) {
        if (lines.length >= quoteRows || length >= quoteChars) { cut = area.bottom - r + 1; break; }
        const row = model.sheet.getRow(r);
        const cells = [];
        for (let c = area.left; c <= area.right; c += 1) {
          const merge = model.mergeAt.get(r + ':' + c);
          const covered = merge && (merge.top !== r || merge.left !== c);
          cells.push(covered ? '' : displayOf(row.getCell(c)).text.replace(/[\t\r\n]+/g, ' '));
        }
        const line = cells.join('\t');
        lines.push(line);
        length += line.length + 1;
      }
      if (cut) lines.push('(后面还有 ' + cut + ' 行,见上面的单元格范围)');
      return lines.join('\n');
    }

    function reportRange() {
      if (!range || !model) { post({ type: 'selection', selection: null }); return; }
      const rect = rangeBox();
      if (!rect) return;
      const origin = inner.getBoundingClientRect();
      const frameBox = box({ left: origin.left + rect.x, top: origin.top + rect.y, width: rect.width, height: rect.height });
      post({ type: 'selection', selection: {
        text: rangeText(), first: frameBox, last: frameBox,
        label: '工作表「' + model.sheet.name + '」' + rangeName(),
      } });
    }

    function setRange(next, report) {
      range = next;
      drawRange();
      if (report) reportRange();
    }

    function clearRange(report) {
      range = null;
      dragging = null;
      const mark = inner.querySelector('.sheet-range');
      if (mark) mark.remove();
      if (report) post({ type: 'selection', selection: null });
    }

    const addressOf = (target) => {
      const cell = target.closest && target.closest('td[data-row]');
      return cell ? { row: Number(cell.dataset.row), column: Number(cell.dataset.column) } : null;
    };

    const onDown = (event) => {
      if (event.button !== 0 || !model) return;
      const header = event.target.closest && event.target.closest('th');
      if (header) {
        event.preventDefault();
        if (header.classList.contains('corner')) {
          setRange({ top: 1, left: 1, bottom: model.rows, right: model.columns }, true);
        } else if (header.dataset.column) {
          const c = Number(header.dataset.column);
          setRange(normalized({ row: 1, column: c }, { row: model.rows, column: c }), true);
        } else if (header.dataset.row) {
          const r = Number(header.dataset.row);
          setRange(normalized({ row: r, column: 1 }, { row: r, column: model.columns }), true);
        }
        return;
      }
      const address = addressOf(event.target);
      if (!address) { clearRange(true); return; }
      event.preventDefault();
      const anchor = event.shiftKey && range ? { row: range.top, column: range.left } : address;
      dragging = anchor;
      post({ type: 'selection', selection: null });
      setRange(normalized(anchor, address), false);
    };
    const onMove = (event) => {
      if (!dragging) return;
      const under = document.elementFromPoint(event.clientX, event.clientY);
      const address = under && addressOf(under);
      if (address) setRange(normalized(dragging, address), false);
    };
    const onUp = () => {
      if (!dragging) return;
      dragging = null;
      reportRange();
    };
    const onScroll = () => {
      if (scroll.scrollTop + scroll.clientHeight > scroll.scrollHeight - 400) {
        appendRows();
        if (range) drawRange();
      }
      if (frame || !range) return;
      frame = requestAnimationFrame(() => { frame = 0; reportRange(); });
    };
    const onCopy = (event) => {
      if (!range || !model) return;
      event.clipboardData.setData('text/plain', rangeText());
      event.preventDefault();
    };
    const resize = new ResizeObserver(() => { fillViewport(); if (range) { drawRange(); reportRange(); } });

    sheets.forEach((sheet, index) => {
      const button = document.createElement('button');
      button.textContent = sheet.name;
      button.title = sheet.name;
      button.addEventListener('click', () => {
        if (index === active) return;
        post({ type: 'selection', selection: null });
        showSheet(index);
      });
      tabs.append(button);
    });

    return {
      element,
      state: () => ({ sheet: sheets[active].name, top: scroll.scrollTop, left: scroll.scrollLeft }),
      shown(kept) {
        const index = kept ? sheets.findIndex((sheet) => sheet.name === kept.sheet) : 0;
        resize.observe(scroll);
        scroll.addEventListener('mousedown', onDown);
        document.addEventListener('mousemove', onMove);
        document.addEventListener('mouseup', onUp);
        scroll.addEventListener('scroll', onScroll, { passive: true });
        document.addEventListener('copy', onCopy);
        showSheet(Math.max(index, 0), kept);
      },
      clear() { clearRange(false); },
      /** 框选:框碰到的单元格 */
      regionText(rect) {
        if (!model) return { text: '', label: '' };
        const label = '工作表「' + model.sheet.name + '」';
        let area = null;
        for (const cell of model.body.querySelectorAll('td[data-row]')) {
          const r = cell.getBoundingClientRect();
          if (r.right <= rect.x || r.left >= rect.x + rect.width || r.bottom <= rect.y || r.top >= rect.y + rect.height) continue;
          const row = Number(cell.dataset.row);
          const column = Number(cell.dataset.column);
          const bottom = row + cell.rowSpan - 1;
          const right = column + cell.colSpan - 1;
          area = area ? {
            top: Math.min(area.top, row), left: Math.min(area.left, column),
            bottom: Math.max(area.bottom, bottom), right: Math.max(area.right, right),
          } : { top: row, left: column, bottom, right };
        }
        return area ? { text: rangeText(area), label: label + rangeName(area) + ' ' } : { text: '', label: label };
      },
      dispose() {
        resize.disconnect();
        scroll.removeEventListener('mousedown', onDown);
        document.removeEventListener('mousemove', onMove);
        document.removeEventListener('mouseup', onUp);
        scroll.removeEventListener('scroll', onScroll);
        document.removeEventListener('copy', onCopy);
        element.remove();
      },
    };
  }

  window.WAIOffice = {
    open,
    clearSelection() { if (current) current.clear(); },
    regionText(rect) { return current ? current.regionText(rect) : { text: '', label: '' }; },
    /** 框选开着时整页显示框选光标,原来的选区收起 */
    setMarquee(cursor) {
      const root = document.documentElement;
      root.classList.toggle('wai-marquee', !!cursor);
      if (cursor) {
        root.style.setProperty('--wai-marquee-cursor', cursor);
        if (current) current.clear();
        post({ type: 'selection', selection: null });
      }
    },
  };
  post({ type: 'ready' });
})();
