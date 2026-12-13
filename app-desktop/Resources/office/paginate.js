// WAI 的 Word 分页。docx-preview 只认文件里写好的分页符,没写的文档会连成一页。
// 这里按纸张高度把内容切到一页页里:段落切在行与行之间,表格切在行上,放不下的行再切单元格。
window.WAIPaginate = (() => {
  'use strict';

  const pageMark = '';
  const pagesMark = '';
  // 切开的段落前半段末尾的记号,取选中文字时据此把两半接回去
  const joiner = '⁠';
  // 文件带着 Word 上次排版的分页位置时以它为准,换字体后多出不到四分之一页不另开一页
  const trustShare = 0.25;
  const STAY = Symbol('stay');

  const rect = (el) => el.getBoundingClientRect();
  const px = (value) => parseFloat(value) || 0;
  const isOver = (el, limit) => {
    const box = rect(el);
    return box.height > 0 && box.bottom > limit + 0.5;
  };
  const articlesOf = (page) => [...page.children].filter((el) => el.tagName === 'ARTICLE');
  const pagesOf = (wrapper) => [...wrapper.children].filter((el) => el.matches('section.docx'));
  const startsPage = (sect) => !sect || (sect.type || 'nextPage') !== 'continuous';
  const joined = (text) => text.replace(/⁠\s*/g, '');

  // MARK: 读文件

  /**
   * 段落设了「段前分页」时,Word 还会在它开头记一个上次排版的分页符。
   * docx-preview 把两者各算一次,中间多出一张空白页,这里去掉重复的那个。
   */
  function withoutDoubleBreaks(xml) {
    if (!xml.includes('<w:pageBreakBefore') || !xml.includes('<w:lastRenderedPageBreak')) return xml;
    return xml.replace(/<w:p[ >][\s\S]*?<\/w:p>/g, (paragraph) => {
      const at = paragraph.indexOf('<w:lastRenderedPageBreak');
      const breaksBefore = /<w:pageBreakBefore(?![^>]*w:val="(?:0|false)")[^>]*>/.test(paragraph);
      if (at < 0 || !breaksBefore || /<w:t[ >]/.test(paragraph.slice(0, at))) return paragraph;
      return paragraph.replace(/<w:lastRenderedPageBreak\s*\/>/, '');
    });
  }

  /** 页眉页脚里的页码域换成记号,分完页再填真实页码。 */
  function markPageFields(xml) {
    const markOf = (name) => (name === 'PAGE' ? pageMark : pagesMark);
    const simple = xml.replace(
      /<w:fldSimple\b[^>]*w:instr="\s*(PAGE|NUMPAGES)\b[^"]*"[^>]*?(?:\/>|>([\s\S]*?)<\/w:fldSimple>)/g,
      (_, name, inner) => {
        const props = /<w:rPr>[\s\S]*?<\/w:rPr>/.exec(inner || '');
        return '<w:r>' + (props ? props[0] : '') + '<w:t>' + markOf(name) + '</w:t></w:r>';
      });
    return simple.replace(
      /<w:instrText\b[^>]*>\s*(PAGE|NUMPAGES)\b[^<]*<\/w:instrText>[\s\S]*?w:fldCharType="end"/g,
      (field, name) => {
        if (/<w:t[ >]/.test(field)) {
          let first = true;
          return field.replace(/(<w:t(?: [^>]*)?>)[^<]*(<\/w:t>)/g, (_, open, close) => {
            const text = first ? markOf(name) : '';
            first = false;
            return open + text + close;
          });
        }
        const at = Math.max(field.lastIndexOf('<w:r>'), field.lastIndexOf('<w:r '));
        return field.slice(0, at) + '<w:r><w:t>' + markOf(name) + '</w:t></w:r>' + field.slice(at);
      });
  }

  async function prepare(source) {
    const isOn = (xml, tag) => new RegExp('<w:' + tag + '(?![^>]*w:val="(?:0|false)")[ />]').test(xml);
    const zip = await window.JSZip.loadAsync(source);
    let changed = false;
    const part = zip.file('word/document.xml');
    const xml = part ? await part.async('string') : '';
    const fixed = withoutDoubleBreaks(xml);
    if (fixed !== xml) {
      zip.file('word/document.xml', fixed);
      changed = true;
    }
    for (const name of Object.keys(zip.files)) {
      if (!/^word\/(?:header|footer)\d*\.xml$/.test(name)) continue;
      const text = await zip.file(name).async('string');
      const marked = markPageFields(text);
      if (marked !== text) {
        zip.file(name, marked);
        changed = true;
      }
    }
    const rows = [...xml.matchAll(/<w:tr[ >][\s\S]*?(?=<w:tc[ >])/g)].map(([head]) => ({
      keep: isOn(head, 'cantSplit'),
      repeat: isOn(head, 'tblHeader'),
    }));
    const app = zip.file('docProps/app.xml');
    const pages = app ? /<Pages>(\d+)<\/Pages>/.exec(await app.async('string')) : null;
    return {
      data: changed ? await zip.generateAsync({ type: 'arraybuffer', compression: 'STORE' }) : source,
      rows,
      layout: { hinted: xml.includes('<w:lastRenderedPageBreak'), wordPages: pages ? Number(pages[1]) : 0 },
    };
  }

  /** 把分页要用的属性写成 class,渲染后能从 DOM 上读到。 */
  function annotate(doc, rowFlags) {
    const styles = new Map((doc.stylesPart?.styles || []).map((style) => [style.id, style]));
    const fromStyle = (name, key) => {
      for (let style = styles.get(name), depth = 0; style && depth < 12; style = styles.get(style.basedOn), depth++) {
        const value = style.paragraphProps?.[key];
        if (value !== undefined) return value;
      }
      return false;
    };
    const tag = (node, name) => { node.className = node.className ? node.className + ' ' + name : name; };
    const sections = [];
    const rows = [];
    let hints = 0;
    const walk = (node, top, inTable) => {
      if (node.type === 'paragraph') {
        if (node.keepNext ?? fromStyle(node.styleName, 'keepNext')) tag(node, 'wai-keep-next');
        if (node.keepLines ?? fromStyle(node.styleName, 'keepLines')) tag(node, 'wai-keep-lines');
        if (top && node.sectionProps) {
          tag(node, 'wai-sect-' + sections.length);
          sections.push(node.sectionProps);
        }
      } else if (node.type === 'row') {
        rows.push(node);
      }
      const children = node.children || [];
      const nested = inTable || node.type === 'table';
      // docx-preview 不看表格里的分页位置,换成空标记留在 DOM 里,分页时切在这里
      if (nested) {
        children.forEach((child, index) => {
          if (child.type === 'break' && child.break === 'lastRenderedPageBreak') {
            children[index] = { type: 'bookmarkStart', name: 'wai-hint-' + hints++ };
          }
        });
      }
      children.forEach((child) => walk(child, false, nested));
    };
    const body = doc.documentPart.body;
    body.children.forEach((child) => walk(child, true, false));
    sections.push(body.props);
    if (rows.length === rowFlags.length) {
      rows.forEach((row, index) => {
        if (rowFlags[index].keep) tag(row, 'wai-row-keep');
        if (rowFlags[index].repeat) tag(row, 'wai-row-head');
      });
    }
    return sections;
  }

  // MARK: 切段落

  function splitParagraph(p, limit, atTop, ctx) {
    const refuse = atTop ? STAY : null;
    if (p.classList.contains('wai-keep-lines') && !atTop && !ctx.exact) return null;
    if (p.querySelector('img, svg, canvas')) return refuse;
    const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
    const nodes = [];
    let total = 0;
    while (walker.nextNode()) {
      const node = walker.currentNode;
      if (node.length) {
        nodes.push({ node, start: total });
        total += node.length;
      }
    }
    if (total < 2) return refuse;

    const range = document.createRange();
    const place = (index) => {
      let lo = 0;
      let hi = nodes.length - 1;
      while (lo < hi) {
        const mid = (lo + hi + 1) >> 1;
        if (nodes[mid].start <= index) lo = mid; else hi = mid - 1;
      }
      return { node: nodes[lo].node, offset: index - nodes[lo].start };
    };
    const boxOf = (index) => {
      const { node, offset } = place(index);
      range.setStart(node, offset);
      range.setEnd(node, Math.min(offset + 1, node.length));
      const box = range.getBoundingClientRect();
      return box.height > 0 ? box : null;
    };
    const sameLine = (a, b) => Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > Math.min(a.height, b.height) / 2;
    const lineStart = (index) => {
      let anchor = index;
      while (anchor < total - 1 && !boxOf(anchor)) anchor++;
      const box = boxOf(anchor);
      if (!box) return index;
      let start = anchor;
      for (let i = anchor - 1; i >= 0; i--) {
        const other = boxOf(i);
        if (!other) continue;
        if (!sameLine(other, box)) break;
        start = i;
      }
      return start;
    };

    let lo = 0;
    let hi = total - 1;
    let over = -1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      let probe = mid;
      while (probe <= hi && !boxOf(probe)) probe++;
      const box = probe <= hi ? boxOf(probe) : null;
      if (!box) {
        hi = mid - 1;
      } else if (box.bottom > limit + 0.5) {
        over = probe;
        hi = mid - 1;
      } else {
        lo = probe + 1;
      }
    }
    if (over <= 0) return refuse;

    let cutAt = lineStart(over);
    if (cutAt <= 0) return refuse;
    if (!ctx.exact) {
      // 页尾不留单独一行,页首也不留单独一行
      if (cutAt === lineStart(total - 1)) cutAt = lineStart(cutAt - 1);
      if (cutAt <= 0) return refuse;
      if (lineStart(cutAt - 1) === 0 && !atTop) return null;
    }
    return cutHere();

    function cutHere() {
      const at = place(cutAt);
      const justified = getComputedStyle(p).textAlign === 'justify';
      range.setStart(at.node, at.offset);
      range.setEndAfter(p.lastChild);
      const tail = p.cloneNode(false);
      tail.removeAttribute('id');
      tail.append(range.extractContents());
      for (const el of tail.querySelectorAll('[id]')) {
        if (p.querySelector('#' + CSS.escape(el.id))) el.removeAttribute('id');
      }
      const lastBreak = [...p.querySelectorAll('br')].pop();
      let endsWithBreak = false;
      if (lastBreak) {
        range.setStartAfter(lastBreak);
        range.setEndAfter(p.lastChild);
        endsWithBreak = !range.toString();
      }
      if (justified && !endsWithBreak) p.style.textAlignLast = 'justify';
      p.classList.add('wai-split-head');
      p.append(joiner);
      tail.classList.add('wai-split-tail');
      return tail;
    }
  }

  // MARK: 切表格

  /** 切开前把列宽写死,前后两半的列才对得齐。 */
  function freezeColumns(table) {
    if (table.dataset.waiFrozen) return;
    table.dataset.waiFrozen = '1';
    const edges = [];
    let count = 0;
    for (const row of table.rows) {
      let col = 0;
      for (const cell of row.cells) {
        if (cell.style.display !== 'none') {
          const box = rect(cell);
          edges[col] = edges[col] ?? box.left;
          edges[col + cell.colSpan] = edges[col + cell.colSpan] ?? box.right;
        }
        col += cell.colSpan;
      }
      count = Math.max(count, col);
    }
    if (!count) return;
    const box = rect(table);
    edges[count] = edges[count] ?? box.right;
    for (let i = count - 1; i >= 0; i--) edges[i] = edges[i] ?? edges[i + 1];
    let group = table.querySelector(':scope > colgroup');
    if (!group) {
      group = document.createElement('colgroup');
      table.prepend(group);
    }
    while (group.children.length < count) group.append(document.createElement('col'));
    [...group.children].slice(0, count).forEach((col, i) => { col.style.width = edges[i + 1] - edges[i] + 'px'; });
    table.style.tableLayout = 'fixed';
    table.style.width = box.width + 'px';
  }

  function cellAt(row, column) {
    let col = 0;
    for (const cell of row.cells) {
      if (col === column) return cell;
      col += cell.colSpan;
    }
    return null;
  }

  /** 纵向合并的格子跨过分页线时,下一页接着画一段。 */
  function reopenSpans(rows, boundary) {
    const target = rows[boundary];
    if (!target) return;
    for (let r = 0; r < boundary; r++) {
      let col = 0;
      for (const cell of rows[r].cells) {
        if (cell.rowSpan > 1 && r + cell.rowSpan > boundary) {
          const remaining = r + cell.rowSpan - boundary;
          cell.rowSpan -= remaining;
          const twin = cellAt(target, col);
          if (twin) {
            twin.style.display = '';
            twin.rowSpan = remaining;
          }
        }
        col += cell.colSpan;
      }
    }
  }

  function splitRow(row, limit, force, ctx) {
    const cells = [...row.cells];
    if (cells.some((cell) => cell.rowSpan > 1 || cell.style.display === 'none')) return null;
    if (!force && !ctx.exact) {
      if (row.classList.contains('wai-row-keep')) return null;
      const filled = cells.filter((cell) => cell.textContent.trim() || cell.querySelector('img, svg'));
      if (filled.length > 1 && rect(row).height <= ctx.room) return null;
    }
    const cuts = cells.map((cell) => {
      const style = getComputedStyle(cell);
      return cut(cell, limit - px(style.paddingBottom) - px(style.borderBottomWidth), force, ctx);
    });
    if (!force && !cuts.some((item) => item && item.kept)) return null;
    if (cuts.every((item) => !item || !item.nodes.length)) return null;
    for (const el of [row, ...cells]) {
      el.style.height = '';
      el.style.minHeight = '';
    }
    const tail = row.cloneNode(false);
    tail.removeAttribute('id');
    cells.forEach((cell, index) => {
      const piece = cell.cloneNode(false);
      piece.removeAttribute('id');
      if (cuts[index]) piece.append(...cuts[index].nodes);
      tail.append(piece);
    });
    return tail;
  }

  function splitTable(table, limit, atTop, ctx) {
    freezeColumns(table);
    const rows = [...table.rows];
    const over = rows.findIndex((row) => isOver(row, limit));
    if (over < 0) return STAY;
    let repeat = 0;
    while (repeat < rows.length && rows[repeat].classList.contains('wai-row-head')) repeat++;
    if (repeat >= rows.length) repeat = 0;
    if (over < repeat) return atTop ? STAY : null;

    const noBodyYet = over === repeat;
    const mustKeep = atTop && noBodyYet;
    const piece = splitRow(rows[over], limit, mustKeep, ctx);
    if (!piece && noBodyYet && !mustKeep) return null;
    const boundary = piece || mustKeep ? over + 1 : over;
    if (!piece && boundary >= rows.length) return STAY;
    if (!piece) reopenSpans(rows, boundary);

    const tail = table.cloneNode(false);
    tail.removeAttribute('id');
    for (const group of table.querySelectorAll(':scope > colgroup')) tail.append(group.cloneNode(true));
    for (const row of rows.slice(0, repeat)) {
      const copy = row.cloneNode(true);
      copy.removeAttribute('id');
      copy.querySelectorAll('[id]').forEach((el) => el.removeAttribute('id'));
      copy.classList.add('wai-row-repeat');
      tail.append(copy);
    }
    if (piece) tail.append(piece);
    tail.append(...rows.slice(boundary));
    return tail;
  }

  // MARK: 切一段内容

  function splitBlock(block, limit, atTop, ctx) {
    if (block.tagName === 'P') return splitParagraph(block, limit, atTop, ctx);
    if (block.tagName === 'TABLE') return splitTable(block, limit, atTop, ctx);
    return atTop ? STAY : null;
  }

  /** 找到第一块超出 limit 的内容并切开。返回要挪到下一页的节点,kept 表示这一页还留着内容。 */
  function cut(container, limit, atTop, ctx) {
    const blocks = [...container.children];
    const over = blocks.findIndex((block) => isOver(block, limit));
    if (over < 0) return null;
    const hasContent = (list) => list.some((block) => rect(block).height > 0);
    const before = hasContent(blocks.slice(0, over));
    const piece = splitBlock(blocks[over], limit, atTop && !before, ctx);
    if (piece === STAY) return { kept: true, nodes: blocks.slice(over + 1) };
    if (piece) return { kept: true, nodes: [piece, ...blocks.slice(over + 1)] };
    let from = over;
    while (from > 0 && blocks[from - 1].classList.contains('wai-keep-next')) from--;
    if (atTop && !hasContent(blocks.slice(0, from))) from = over;
    return { kept: hasContent(blocks.slice(0, from)), nodes: blocks.slice(from) };
  }

  // MARK: 页眉页脚和页码

  /** 每种页眉页脚单独渲染一份。分页后奇偶页、首页都变了,要按新页号重新挑。 */
  async function renderFurniture(doc, sections, options) {
    const made = new Map();
    const body = doc.documentPart.body;
    const saved = [body.children, body.props];
    try {
      for (const [index, sect] of sections.entries()) {
        for (const kind of ['header', 'footer']) {
          for (const ref of sect[kind + 'Refs'] || []) {
            body.children = [];
            body.props = { ...sect, titlePage: false, headerRefs: [], footerRefs: [], [kind + 'Refs']: [{ ...ref, type: 'default' }] };
            const nodes = await window.docx.renderDocument(doc, options);
            const host = nodes.find((node) => node.nodeType === 1 && node.matches('.docx-wrapper'));
            const element = host && host.querySelector('section.docx > ' + kind);
            if (element) made.set(index + '/' + kind + '/' + ref.type, element);
          }
        }
      }
    } finally {
      [body.children, body.props] = saved;
    }
    return made;
  }

  function roman(value) {
    const table = [[1000, 'M'], [900, 'CM'], [500, 'D'], [400, 'CD'], [100, 'C'], [90, 'XC'], [50, 'L'], [40, 'XL'], [10, 'X'], [9, 'IX'], [5, 'V'], [4, 'IV'], [1, 'I']];
    let rest = value;
    let text = '';
    for (const [amount, letters] of table) {
      while (rest >= amount) {
        text += letters;
        rest -= amount;
      }
    }
    return text;
  }

  function numberText(value, format) {
    if (format === 'upperRoman') return roman(value);
    if (format === 'lowerRoman') return roman(value).toLowerCase();
    return String(value);
  }

  function fillPageFields(page, number, total) {
    for (const part of page.querySelectorAll(':scope > header, :scope > footer')) {
      const walker = document.createTreeWalker(part, NodeFilter.SHOW_TEXT);
      while (walker.nextNode()) {
        const node = walker.currentNode;
        if (node.data.includes(pageMark) || node.data.includes(pagesMark)) {
          node.data = node.data.replaceAll(pageMark, number).replaceAll(pagesMark, String(total));
        }
      }
    }
  }

  // MARK: 排版

  function pageLimits(page) {
    const style = getComputedStyle(page);
    const height = px(style.minHeight);
    if (!height) return null;
    const top = rect(page).top;
    const footer = page.querySelector(':scope > footer');
    let footerSpace = 0;
    if (footer) {
      const foot = getComputedStyle(footer);
      footerSpace = Math.max(0, rect(footer).height + px(foot.marginTop) + px(foot.marginBottom));
    }
    const limit = top + height - px(style.paddingBottom) - footerSpace;
    const first = articlesOf(page)[0];
    return { limit, room: limit - (first ? rect(first).top : top + px(style.paddingTop)) };
  }

  const contentBottom = (element) => {
    const last = [...element.children].reverse().find((child) => rect(child).height > 0);
    return last ? rect(last).bottom : rect(element).top;
  };
  const hasInk = (element) => !!element.textContent.trim() || !!element.querySelector('img, svg, canvas, table');
  const isBlank = (page) => !articlesOf(page).some(hasInk);

  async function paginate(wrapper, doc, sections, options, { hinted, wordPages }) {
    if (!wrapper) return;
    const furniture = await renderFurniture(doc, sections, options);
    const evenOdd = doc.settingsPart?.settings?.evenAndOddHeaders ?? false;
    const originals = pagesOf(wrapper);
    const lastSection = sections.length - 1;

    // 每个 article 属于哪一节:节的最后一段带着记号
    const sectOf = new Map();
    let walking = lastSection;
    for (const article of originals.flatMap(articlesOf).reverse()) {
      const end = article.lastElementChild;
      const match = end && /\bwai-sect-(\d+)/.exec(end.className);
      if (match) walking = Number(match[1]);
      sectOf.set(article, walking);
    }

    let index = 0;
    let previous = -1;
    const install = (page, kind, sect, first) => {
      if (!furniture.size) return;
      page.querySelector(':scope > ' + kind)?.remove();
      const props = sections[sect];
      const refs = props[kind + 'Refs'];
      const ref = (props.titlePage && first ? refs?.find((item) => item.type === 'first') : null)
        ?? (index % 2 === 1 && evenOdd ? refs?.find((item) => item.type === 'even') : null)
        ?? refs?.find((item) => item.type === 'default');
      const source = ref && furniture.get(sect + '/' + kind + '/' + ref.type);
      if (!source) return;
      const copy = source.cloneNode(true);
      if (kind === 'header') page.prepend(copy); else page.append(copy);
    };
    const dress = (page, sect) => {
      const first = sect !== previous;
      install(page, 'header', sect, first);
      install(page, 'footer', sect, first);
    };
    const finish = (page) => {
      const list = articlesOf(page);
      const lastSect = list.length ? sectOf.get(list[list.length - 1]) : previous;
      const firstSect = list.length ? sectOf.get(list[0]) : previous;
      if (lastSect !== firstSect) install(page, 'footer', lastSect, lastSect !== previous);
      previous = lastSect;
      index++;
    };

    const hintsIn = (page, limits) => [...page.querySelectorAll('[id^="wai-hint-"]')]
      .filter((mark) => rect(mark).top > limits.limit - limits.room + 4);
    // 有 Word 的分页位置就切在那里;没有时,多出很多才按高度切
    const hintTarget = (page, now) => {
      const [mark] = hintsIn(page, now);
      if (mark) return { limit: rect(mark).top + 1, exact: true };
      const bottom = Math.max(...articlesOf(page).map(contentBottom));
      return bottom - now.limit > now.room * trustShare ? { limit: now.limit, exact: false } : null;
    };

    for (const original of originals) {
      const list = articlesOf(original);
      if (!list.length) {
        finish(original);
        continue;
      }
      dress(original, sectOf.get(list[0]));
      const limits = pageLimits(original);
      const columns = list.some((article) => (parseInt(getComputedStyle(article).columnCount, 10) || 1) > 1);
      // 新节开头若只是个空段落(分页符把段落切出来的空头),留在这一页
      const sectionBreak = !hinted && list.some((article, i) => i > 0 && hasInk(article)
        && sectOf.get(article) !== sectOf.get(list[i - 1]) && startsPage(sections[sectOf.get(article)]));
      const notes = [...original.querySelectorAll(':scope > ol')];
      const bottom = Math.max(...list.map(contentBottom), ...notes.map((ol) => rect(ol).bottom));
      const overflow = limits ? bottom - limits.limit : 0;
      const needsCut = limits && !columns && (hinted
        ? hintsIn(original, limits).length > 0 || overflow > limits.room * trustShare
        : sectionBreak || overflow > 0.5);
      if (!needsCut) {
        finish(original);
        continue;
      }

      // 脚注跟着内容走到最后一页
      for (const ol of notes) list[list.length - 1].append(ol);
      const known = new WeakMap();
      for (const article of list) {
        for (const node of article.children) known.set(node, rect(node).height);
      }
      const pending = list.map((article) => ({ shell: article, sect: sectOf.get(article), nodes: [...article.children], at: 0 }));
      list.forEach((article) => { article.replaceChildren(); article.remove(); });

      const shellOf = new WeakMap();
      const giveBack = (article, nodes) => {
        nodes.forEach((node) => node.remove());
        const shell = shellOf.get(article);
        const head = pending[0];
        if (head && head.shell === shell && head.at >= nodes.length) {
          head.at -= nodes.length;
          nodes.forEach((node, k) => { head.nodes[head.at + k] = node; });
        } else if (nodes.length) {
          pending.unshift({ shell, sect: sectOf.get(article), nodes, at: 0 });
        }
      };
      const cutPage = (page, limit, ctx) => {
        const onPage = articlesOf(page);
        for (let k = 0; k < onPage.length; k++) {
          const atTop = onPage.slice(0, k).every((article) => !article.textContent.trim());
          const result = cut(onPage[k], limit, atTop, ctx);
          if (!result) continue;
          for (let m = onPage.length - 1; m > k; m--) {
            giveBack(onPage[m], [...onPage[m].children]);
            onPage[m].remove();
          }
          giveBack(onPage[k], result.nodes);
          if (!result.kept) onPage[k].remove();
          return true;
        }
        return false;
      };
      const fill = (page) => {
        const room = pageLimits(page).room;
        const chunk = hinted ? Infinity : room;
        const placed = new Map();
        for (let round = 0; round < 2000; round++) {
          let used = 0;
          let stop = false;
          while (pending.length && used < chunk) {
            const item = pending[0];
            let article = placed.get(item.shell);
            if (!article) {
              const sectBefore = placed.size ? sectOf.get([...placed.values()].pop()) : item.sect;
              if (!hinted && placed.size && item.sect !== sectBefore && startsPage(sections[item.sect])
                  && item.nodes.slice(item.at).some(hasInk)) {
                stop = true;
                break;
              }
              article = item.shell.cloneNode(false);
              sectOf.set(article, item.sect);
              shellOf.set(article, item.shell);
              page.insertBefore(article, page.querySelector(':scope > footer'));
              placed.set(item.shell, article);
            }
            while (item.at < item.nodes.length && used < chunk) {
              const node = item.nodes[item.at++];
              article.append(node);
              used += known.get(node) ?? room / 4;
            }
            if (item.at >= item.nodes.length) pending.shift();
          }
          const now = pageLimits(page);
          const target = hinted ? hintTarget(page, now) : { limit: now.limit, exact: false };
          if (target && cutPage(page, target.limit, { room: now.room, exact: target.exact })) return;
          if (stop || !pending.length) return;
        }
      };

      let page = original;
      for (let guard = 0; pending.length && guard < 5000; guard++) {
        if (page !== original) dress(page, pending[0].sect);
        fill(page);
        if (pending.length || !isBlank(page) || page === original) finish(page);
        if (pending.length) {
          const next = original.cloneNode(false);
          page.after(next);
          page = next;
        }
      }
      if (page !== original && isBlank(page)) page.remove();
    }

    // Word 的分页符和分页位置重复时 docx-preview 会多出空白页,按 Word 记的总页数去掉
    let extra = hinted && wordPages ? pagesOf(wrapper).length - wordPages : 0;
    if (extra > 0) {
      for (const page of pagesOf(wrapper).reverse()) {
        if (extra > 0 && pagesOf(wrapper).length > 1 && !articlesOf(page).some(hasInk)) {
          page.remove();
          extra--;
        }
      }
      index = 0;
      previous = -1;
      for (const page of pagesOf(wrapper)) {
        const first = articlesOf(page)[0];
        if (first) dress(page, sectOf.get(first) ?? lastSection);
        finish(page);
      }
    }

    const all = pagesOf(wrapper);
    let number = 0;
    let before = -1;
    for (const page of all) {
      const first = articlesOf(page)[0];
      const sect = first ? sectOf.get(first) ?? lastSection : before;
      const meta = sections[sect]?.pageNumber;
      if (sect !== before && Number.isFinite(meta?.start)) number = meta.start - 1;
      number++;
      before = sect;
      fillPageFields(page, numberText(number, meta?.format), all.length);
    }
  }

  return { prepare, annotate, paginate, joined, joiner };
})();
