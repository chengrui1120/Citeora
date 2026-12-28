import { hilog } from '@kit.PerformanceAnalysisKit'

/**
 * Lightweight Markdown block renderer for note cards.
 *
 * Supported (v1): headings, bold, italic, inline code, fenced code blocks,
 * bullet and numbered lists, quotes, rules, blank-line paragraphs.
 * Implemented with manual scanning (no regex) for ArkTS.
 */

class MdSpan {
  text: string = ''
  bold: boolean = false
  italic: boolean = false
  code: boolean = false
  link: string = ''

  constructor(text: string, bold: boolean, italic: boolean, code: boolean, link: string) {
    this.text = text
    this.bold = bold
    this.italic = italic
    this.code = code
    this.link = link
  }
}

class MdBlock {
  /** heading | paragraph | list | quote | code | rule */
  kind: string = 'paragraph'
  level: number = 0
  lines: Array<string> = []
}

const TAG: string = 'MarkdownLite'

function parseInlineSpans(line: string): Array<MdSpan> {
  const spans: Array<MdSpan> = []
  let buffer: string = ''
  let bold: boolean = false
  let italic: boolean = false
  let code: boolean = false
  let i: number = 0
  while (i < line.length) {
    if (!code && !italic && line.startsWith('**', i)) {
      const close: number = line.indexOf('**', i + 2)
      if (close > 0) {
        if (buffer.length > 0) {
          spans.push(new MdSpan(buffer, bold, italic, false, ''))
          buffer = ''
        }
        spans.push(new MdSpan(line.substring(i + 2, close), true, italic, false, ''))
        i = close + 2
        continue
      }
    }
    if (!code && !bold && line.charAt(i) === '*') {
      const close: number = line.indexOf('*', i + 1)
      if (close > i) {
        if (buffer.length > 0) {
          spans.push(new MdSpan(buffer, bold, italic, false, ''))
          buffer = ''
        }
        spans.push(new MdSpan(line.substring(i + 1, close), bold, true, false, ''))
        i = close + 1
        continue
      }
    }
    if (!code && line.charAt(i) === '`') {
      const close: number = line.indexOf('`', i + 1)
      if (close > i) {
        if (buffer.length > 0) {
          spans.push(new MdSpan(buffer, bold, italic, false, ''))
          buffer = ''
        }
        spans.push(new MdSpan(line.substring(i + 1, close), false, false, true, ''))
        i = close + 1
        continue
      }
    }
    if (!code && line.charAt(i) === '[') {
      const textEnd: number = line.indexOf('](', i + 1)
      if (textEnd > i) {
        const urlEnd: number = line.indexOf(')', textEnd + 2)
        if (urlEnd > textEnd) {
          if (buffer.length > 0) {
            spans.push(new MdSpan(buffer, bold, italic, false, ''))
            buffer = ''
          }
          spans.push(new MdSpan(line.substring(i + 1, textEnd), bold, italic, false,
            line.substring(textEnd + 2, urlEnd)))
          i = urlEnd + 1
          continue
        }
      }
    }
    buffer += line.charAt(i)
    i++
  }
  if (buffer.length > 0) {
    spans.push(new MdSpan(buffer, bold, italic, code, ''))
  }
  return spans
}

function isAiNoteMetadata(line: string): boolean {
  return line.startsWith('<!--AI-META:{') && line.endsWith('}-->')
}

function parseBlocks(content: string): Array<MdBlock> {
  const blocks: Array<MdBlock> = []
  const lines: Array<string> = content.split('\n')
  let i: number = 0
  while (i < lines.length) {
    const raw: string = lines[i]
    const trimmed: string = raw.trim()
    if (trimmed.length === 0 || isAiNoteMetadata(trimmed)) {
      i++
      continue
    }
    if (trimmed.startsWith('```')) {
      const block: MdBlock = new MdBlock()
      block.kind = 'code'
      i++
      while (i < lines.length && !lines[i].trim().startsWith('```')) {
        block.lines.push(lines[i])
        i++
      }
      i++
      blocks.push(block)
      continue
    }
    if (trimmed.startsWith('### ')) {
      const block: MdBlock = new MdBlock()
      block.kind = 'heading'
      block.level = 3
      block.lines.push(trimmed.substring(4))
      blocks.push(block)
      i++
      continue
    }
    if (trimmed.startsWith('## ')) {
      const block: MdBlock = new MdBlock()
      block.kind = 'heading'
      block.level = 2
      block.lines.push(trimmed.substring(3))
      blocks.push(block)
      i++
      continue
    }
    if (trimmed.startsWith('# ')) {
      const block: MdBlock = new MdBlock()
      block.kind = 'heading'
      block.level = 1
      block.lines.push(trimmed.substring(2))
      blocks.push(block)
      i++
      continue
    }
    if (trimmed === '---' || trimmed === '***') {
      const block: MdBlock = new MdBlock()
      block.kind = 'rule'
      blocks.push(block)
      i++
      continue
    }
    if (trimmed.startsWith('> ')) {
      const block: MdBlock = new MdBlock()
      block.kind = 'quote'
      while (i < lines.length && lines[i].trim().startsWith('> ')) {
        block.lines.push(lines[i].trim().substring(2))
        i++
      }
      blocks.push(block)
      continue
    }
    if (trimmed.startsWith('- ') || trimmed.startsWith('* ') ||
      (trimmed.length > 2 && trimmed.charAt(0) >= '0' && trimmed.charAt(0) <= '9' &&
        trimmed.charAt(1) === '.')) {
      const block: MdBlock = new MdBlock()
      block.kind = 'list'
      while (i < lines.length) {
        const line: string = lines[i].trim()
        if (line.startsWith('- ') || line.startsWith('* ')) {
          block.lines.push(line.substring(2))
          i++
        } else if (line.length > 2 && line.charAt(0) >= '0' && line.charAt(0) <= '9' &&
          line.charAt(1) === '.') {
          block.lines.push(line.substring(0, 2) + ' ' + line.substring(2).trim())
          i++
        } else {
          break
        }
      }
      blocks.push(block)
      continue
    }
    const block: MdBlock = new MdBlock()
    block.kind = 'paragraph'
    while (i < lines.length && lines[i].trim().length > 0 &&
      !isAiNoteMetadata(lines[i].trim()) && !lines[i].trim().startsWith('#') &&
      !lines[i].trim().startsWith('```') &&
      !lines[i].trim().startsWith('> ') && !lines[i].trim().startsWith('- ') &&
      !lines[i].trim().startsWith('* ') && lines[i].trim() !== '---') {
      block.lines.push(lines[i].trim())
      i++
    }
    // Literal hashtags and unsupported headings (e.g. ####) are text.
    // Always consume a line even when no block classifier handled it.
    if (block.lines.length === 0) {
      block.lines.push(trimmed)
      i++
    }
    blocks.push(block)
  }
  return blocks
}

@Component
export struct MarkdownLite {
  @Prop content: string = ''
  @Prop fontPrimary: string = ''
  @Prop fontSecondary: string = ''
  @Prop fontTertiary: string = ''
  @Prop brandPrimary: string = ''
  @Prop codeBackground: string = ''
  @Prop dividerColor: string = ''

  private renderSpans(line: string, baseSize: number, baseColor: string): Array<MdSpan> {
    try {
      return parseInlineSpans(line)
    } catch (e) {
      hilog.warn(0xA000, TAG, `inline parse failed: ${(e as Error).message}`)
      const fallback: Array<MdSpan> = []
      fallback.push(new MdSpan(line, false, false, false, ''))
      return fallback
    }
  }

  @Builder
  spanText(line: string, size: number, color: string, weight: FontWeight) {
    Text() {
      ForEach(this.renderSpans(line, size, color), (span: MdSpan, idx: number) => {
        Span(span.text)
          .fontSize(span.code ? size - 1 : size)
          .fontWeight(span.bold ? FontWeight.Bold : weight)
          .fontStyle(span.italic ? FontStyle.Italic : FontStyle.Normal)
          .fontFamily(span.code ? 'monospace' : undefined)
          .fontColor(span.code ? this.brandPrimary :
            (span.link.length > 0 ? this.brandPrimary : color))
          .decoration(span.link.length > 0 ? { type: TextDecorationType.Underline, color: this.brandPrimary } : undefined)
      }, (span: MdSpan, idx: number) => idx.toString())
    }
    .width('100%')
  }

  build() {
    Column({ space: 6 }) {
      ForEach(parseBlocks(this.content), (block: MdBlock, blockIdx: number) => {
        if (block.kind === 'heading') {
          this.spanText(block.lines[0], block.level === 1 ? 17 : (block.level === 2 ? 15 : 14),
            this.fontPrimary, FontWeight.Bold)
        } else if (block.kind === 'code') {
          Column({ space: 2 }) {
            ForEach(block.lines, (line: string, idx: number) => {
              Text(line.length > 0 ? line : ' ')
                .fontSize(12)
                .fontFamily('monospace')
                .fontColor(this.fontPrimary)
                .width('100%')
            }, (line: string, idx: number) => blockIdx.toString() + '_' + idx.toString())
          }
          .width('100%')
          .padding(8)
          .borderRadius(6)
          .backgroundColor(this.codeBackground)
        } else if (block.kind === 'quote') {
          Row({ space: 8 }) {
            Divider()
              .vertical(true)
              .strokeWidth(3)
              .color(this.brandPrimary)
              .height('100%')
            Column({ space: 2 }) {
              ForEach(block.lines, (line: string, idx: number) => {
                this.spanText(line, 13, this.fontSecondary, FontWeight.Normal)
              }, (line: string, idx: number) => blockIdx.toString() + 'q' + idx.toString())
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
        } else if (block.kind === 'list') {
          Column({ space: 3 }) {
            ForEach(block.lines, (line: string, idx: number) => {
              Row({ space: 6 }) {
                Text('•')
                  .fontSize(13)
                  .fontColor(this.fontTertiary)
                this.spanText(line, 13, this.fontPrimary, FontWeight.Normal)
              }
              .width('100%')
              .alignItems(VerticalAlign.Top)
            }, (line: string, idx: number) => blockIdx.toString() + 'l' + idx.toString())
          }
          .width('100%')
        } else if (block.kind === 'rule') {
          Divider().strokeWidth(1).color(this.dividerColor)
        } else {
          Column({ space: 2 }) {
            ForEach(block.lines, (line: string, idx: number) => {
              this.spanText(line, 13, this.fontPrimary, FontWeight.Normal)
            }, (line: string, idx: number) => blockIdx.toString() + 'p' + idx.toString())
          }
          .width('100%')
        }
      }, (block: MdBlock, blockIdx: number) => blockIdx.toString() + block.kind)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
