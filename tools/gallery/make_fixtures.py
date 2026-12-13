#!/usr/bin/env python3
"""生成 README 图集用的两份示例文档:发版说明.docx 与 预算.xlsx(内容虚构)。

两份都只用标准库拼出最小的 OOXML 包,不依赖 Office。
    python3 tools/gallery/make_fixtures.py
"""
import zipfile
from pathlib import Path
from xml.sax.saxutils import escape

OUT = Path(__file__).resolve().parent / "fixtures"

# (样式, 文字);样式见 make_docx 里的 RUN
DOC = [
    ("title", "aurora 1.4 发版说明"),
    ("meta", "发布日期：12 月 15 日　　负责人：产品组"),
    ("h1", "新功能"),
    ("bullet", "iCloud 同步：账目在 Mac、iPhone 与 iPad 之间自动同步，离线修改在联网后合并。"),
    ("bullet", "预算提醒：分类预算用到 80% 时提醒一次，超支时再提醒一次。"),
    ("bullet", "CSV 导出：金额固定两位小数，日期改用 ISO 8601。"),
    ("h1", "问题修复"),
    ("body", "修复了切换账本后，月度图表偶尔停在上一个账本的问题；修复了深色模式下分类图标对比度不足的问题。"),
    ("h1", "发布节奏"),
    ("table", [("阶段", "日期", "范围"), ("内测", "12 月 8 日", "团队成员"),
               ("公测", "12 月 11 日", "TestFlight 用户"), ("正式发布", "12 月 15 日", "全部用户")]),
    ("h1", "已知问题"),
    ("body", "首次开启 iCloud 同步时，账目较多的账本可能需要几分钟才能完成第一次上传。"),
]

HEADER = ["分类", "1 月", "2 月", "3 月", "季度合计", "预算", "剩余"]
ROWS = [
    ("餐饮", 2180, 1960, 2340, 7200),
    ("交通", 420, 380, 510, 1500),
    ("住房", 5800, 5800, 5800, 17400),
    ("购物", 1260, 2890, 940, 4500),
    ("娱乐", 380, 620, 450, 1800),
    ("医疗", 0, 260, 120, 900),
    ("学习", 299, 0, 458, 1200),
]


W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"'
REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"


def make_docx(path: Path) -> None:
    # 字号单位是半磅;颜色取 Pantone 2955 C / Cool Gray 9 C
    run = {"title": '<w:b/><w:sz w:val="40"/><w:color w:val="003865"/>',
           "meta": '<w:sz w:val="20"/><w:color w:val="75787B"/>',
           "h1": '<w:b/><w:sz w:val="28"/><w:color w:val="003865"/>',
           "bullet": '<w:sz w:val="22"/>', "body": '<w:sz w:val="22"/>'}
    space = {"title": (0, 120), "meta": (0, 240), "h1": (280, 120), "bullet": (0, 80), "body": (0, 120)}

    def para(kind, text):
        before, after = space[kind]
        indent = '<w:ind w:left="360" w:hanging="240"/>' if kind == "bullet" else ""
        body = ("• " if kind == "bullet" else "") + text
        return (f'<w:p><w:pPr><w:spacing w:before="{before}" w:after="{after}"/>{indent}</w:pPr>'
                f'<w:r><w:rPr>{run[kind]}</w:rPr><w:t xml:space="preserve">{escape(body)}</w:t></w:r></w:p>')

    def table(rows):
        border = "".join(f'<w:{side} w:val="single" w:sz="4" w:color="BBBCBC"/>'
                         for side in ("top", "left", "bottom", "right", "insideH", "insideV"))
        out = [f'<w:tbl><w:tblPr><w:tblW w:w="5000" w:type="pct"/><w:tblBorders>{border}</w:tblBorders></w:tblPr>'
               '<w:tblGrid><w:gridCol w:w="2400"/><w:gridCol w:w="2400"/><w:gridCol w:w="3600"/></w:tblGrid>']
        for index, row in enumerate(rows):
            shade = '<w:shd w:val="clear" w:color="auto" w:fill="E8F0F8"/>' if index == 0 else ""
            bold = "<w:b/>" if index == 0 else ""
            cells = "".join(f'<w:tc><w:tcPr>{shade}</w:tcPr><w:p><w:r><w:rPr>{bold}<w:sz w:val="21"/></w:rPr>'
                            f'<w:t>{escape(text)}</w:t></w:r></w:p></w:tc>' for text in row)
            out.append(f"<w:tr>{cells}</w:tr>")
        return "".join(out) + "</w:tbl>"

    body = "".join(table(value) if kind == "table" else para(kind, value) for kind, value in DOC)
    document = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document {W}><w:body>{body}'
                '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>'
                '<w:pgMar w:top="1200" w:right="1200" w:bottom="1200" w:left="1200"/></w:sectPr></w:body></w:document>')
    styles = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:styles {W}><w:docDefaults><w:rPrDefault><w:rPr>'
              '<w:rFonts w:ascii="Helvetica Neue" w:hAnsi="Helvetica Neue" w:eastAsia="PingFang SC"/>'
              '<w:sz w:val="22"/></w:rPr></w:rPrDefault></w:docDefaults></w:styles>')
    parts = {
        "[Content_Types].xml": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
            '<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>'
            "</Types>"),
        "_rels/.rels": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            f'<Relationship Id="rId1" Type="{REL}/officeDocument" Target="word/document.xml"/></Relationships>'),
        "word/_rels/document.xml.rels": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            f'<Relationship Id="rId1" Type="{REL}/styles" Target="styles.xml"/></Relationships>'),
        "word/document.xml": document,
        "word/styles.xml": styles,
    }
    write_zip(path, parts)


def write_zip(path: Path, parts: dict) -> None:
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, text in parts.items():
            archive.writestr(zipfile.ZipInfo(name, date_time=(2026, 12, 1, 0, 0, 0)), text)


def col(index: int) -> str:
    return "ABCDEFGHIJ"[index]


def make_xlsx(path: Path) -> None:
    def cell(ref, value, style=0, formula=None):
        attrs = f' r="{ref}"' + (f' s="{style}"' if style else "")
        if isinstance(value, str):
            return f'<c{attrs} t="inlineStr"><is><t>{escape(value)}</t></is></c>'
        body = (f"<f>{formula}</f>" if formula else "") + f"<v>{value}</v>"
        return f"<c{attrs}>{body}</c>"

    rows = ['<row r="1">' + "".join(cell(f"{col(i)}1", h, 1) for i, h in enumerate(HEADER)) + "</row>"]
    totals = [0] * 6
    for n, (name, m1, m2, m3, budget) in enumerate(ROWS, start=2):
        q = m1 + m2 + m3
        values = [m1, m2, m3, q, budget, budget - q]
        totals = [a + b for a, b in zip(totals, values)]
        formulas = [None, None, None, f"SUM(B{n}:D{n})", None, f"F{n}-E{n}"]
        cells = [cell(f"A{n}", name)] + [
            cell(f"{col(i + 1)}{n}", v, 2, formulas[i]) for i, v in enumerate(values)]
        rows.append(f'<row r="{n}">' + "".join(cells) + "</row>")
    last = len(ROWS) + 2
    rows.append(f'<row r="{last}">' + cell(f"A{last}", "合计", 1) + "".join(
        cell(f"{col(i + 1)}{last}", v, 3, f"SUM({col(i + 1)}2:{col(i + 1)}{last - 1})")
        for i, v in enumerate(totals)) + "</row>")

    sheet = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
             '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
             '<cols><col min="1" max="1" width="8" customWidth="1"/><col min="2" max="7" width="8.5" customWidth="1"/></cols>'
             "<sheetData>" + "".join(rows) + "</sheetData></worksheet>")
    styles = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
              '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
              '<numFmts count="1"><numFmt numFmtId="164" formatCode="#,##0"/></numFmts>'
              '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>'
              '<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
              '<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>'
              '<fill><patternFill patternType="solid"><fgColor rgb="FFE8F0F8"/></patternFill></fill></fills>'
              '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
              '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
              '<cellXfs count="4"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
              '<xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/>'
              '<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
              '<xf numFmtId="164" fontId="1" fillId="2" borderId="0" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1"/>'
              "</cellXfs></styleSheet>")
    parts = {
        "[Content_Types].xml": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
            "</Types>"),
        "_rels/.rels": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
            "</Relationships>"),
        "xl/workbook.xml": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets><sheet name="一季度" sheetId="1" r:id="rId1"/></sheets></workbook>'),
        "xl/_rels/workbook.xml.rels": (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
            '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
            "</Relationships>"),
        "xl/worksheets/sheet1.xml": sheet,
        "xl/styles.xml": styles,
    }
    write_zip(path, parts)


if __name__ == "__main__":
    OUT.mkdir(exist_ok=True)
    make_docx(OUT / "发版说明.docx")
    make_xlsx(OUT / "预算.xlsx")
    print("已生成", *sorted(p.name for p in OUT.iterdir()))
