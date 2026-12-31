import { i18n } from '@kit.LocalizationKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { AuthorName } from '../utils/AuthorName'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import lazy { CitationService } from './CitationService'
import lazy { JournalAbbrevService } from './JournalAbbrevService'

export class BibKeyRule {
  template: string = '{author}{year}'
  casing: number = 0
  suffix: number = 0
  pinyin: boolean = true
  fullName: boolean = false
}

const TOKENS: string[] = ['author', 'author2', 'author3', 'initials', 'year', 'yy',
  'title', 'title2', 'journal', 'volume', 'page', 'id']
const STOP_WORDS: string[] = ['the', 'a', 'an', 'of', 'in', 'with', 'for', 'at', 'to', 'and', 'or',
  'on', 'from', 'by', 'into', 'as', 'is', 'are', 'its', 'using']
const COMPOUNDS: string[] = ['欧阳', '歐陽', '司马', '司馬', '上官', '诸葛', '諸葛', '东方', '東方', '皇甫', '尉迟',
  '尉遲', '公孙', '公孫', '慕容', '司徒', '司空', '令狐', '夏侯', '长孙', '長孫', '宇文', '南宫', '南宮',
  '端木', '呼延', '独孤', '獨孤', '闻人', '聞人', '仲孙', '仲孫', '百里', '万俟', '萬俟', '第五']

export class BibKeyService {
  private static converter: i18n.Transliterator | null = null
  private static cachedRaw: string = ''
  private static cachedRule: BibKeyRule = new BibKeyRule()

  static validTemplate(value: string): boolean {
    if (!value || value.length > 128) return false
    const parts: string[] = value.match(/\{[a-z0-9]+\}/g) ?? []
    if (parts.length === 0 || parts.some((part: string) => !TOKENS.includes(part.slice(1, -1)))) return false
    return !/[^A-Za-z0-9_:.+\/-]/.test(value.replace(/\{[a-z0-9]+\}/g, ''))
  }

  private static valid(rule: BibKeyRule): boolean {
    return !!rule && typeof rule.template === 'string' && BibKeyService.validTemplate(rule.template) &&
      [0, 1, 2, 3].includes(rule.casing) && [0, 1, 2, 3].includes(rule.suffix) &&
      typeof rule.pinyin === 'boolean' && typeof rule.fullName === 'boolean'
  }

  private static current(): BibKeyRule {
    const raw: string = PreferencesUtil.getBibKeyRule()
    if (raw !== BibKeyService.cachedRaw) {
      let rule: BibKeyRule = new BibKeyRule()
      try {
        const parsed: BibKeyRule = JSON.parse(raw) as BibKeyRule
        if (BibKeyService.valid(parsed)) rule = parsed
      } catch (_) {
        // Missing or malformed preference. Existing keys are never recomputed on read.
      }
      BibKeyService.cachedRaw = raw
      BibKeyService.cachedRule = rule
    }
    return BibKeyService.cachedRule
  }

  static read(): BibKeyRule {
    const rule: BibKeyRule = BibKeyService.current()
    const copy: BibKeyRule = new BibKeyRule()
    copy.template = rule.template
    copy.casing = rule.casing
    copy.suffix = rule.suffix
    copy.pinyin = rule.pinyin
    copy.fullName = rule.fullName
    return copy
  }

  static async save(rule: BibKeyRule): Promise<void> {
    if (!BibKeyService.valid(rule)) throw new Error('Invalid BibKey rule')
    await PreferencesUtil.setBibKeyRule(JSON.stringify(rule))
  }

  private static latin(value: string): string {
    return value.normalize('NFD').replace(/[\u0300-\u036f]/g, '')
      .replace(/ß/g, 'ss').replace(/[øØ]/g, 'o').replace(/[łŁ]/g, 'l')
      .replace(/[^A-Za-z0-9]/g, '')
  }

  private static capital(value: string): string {
    return value.charAt(0).toUpperCase() + value.slice(1)
  }

  private static transliterate(text: string): string {
    try {
      if (!BibKeyService.converter) BibKeyService.converter = i18n.Transliterator.getInstance('Han-Latin')
      return BibKeyService.converter.transform(text)
    } catch (_) {
      return text
    }
  }

  private static familyName(author: AuthorName, rule: BibKeyRule): string {
    const name: string = author.family.trim()
    if (!AuthorName.containsChinese(name) || !rule.pinyin) return BibKeyService.latin(name)
    const surname: string = COMPOUNDS.includes(name.slice(0, 2)) ? name.slice(0, 2) : name.slice(0, 1)
    const overrides: Record<string,string> = {
      '单': 'Shan', '單': 'Shan', '解': 'Xie', '区': 'Ou', '區': 'Ou', '曾': 'Zeng', '仇': 'Qiu',
      '查': 'Zha', '乐': 'Yue', '樂': 'Yue', '朴': 'Piao', '尉迟': 'Yuchi', '万俟': 'Moqi', '萬俟': 'Moqi',
      '张': 'Zhang', '張': 'Zhang', '李': 'Li', '王': 'Wang', '欧阳': 'Ouyang', '歐陽': 'Ouyang'
    }
    const family: string = overrides[surname] ??
      BibKeyService.capital(BibKeyService.latin(BibKeyService.transliterate(surname)).toLowerCase())
    if (!rule.fullName || name.length === surname.length) return family
    return family + BibKeyService.capital(BibKeyService.latin(
      BibKeyService.transliterate(name.slice(surname.length))).toLowerCase())
  }

  private static words(text: string, rule: BibKeyRule): string[] {
    const source: string = rule.pinyin && AuthorName.containsChinese(text) ?
      BibKeyService.transliterate(text) : text
    return source.split(/[\s:;,./!?()\[\]–—-]+/).map((word: string) => BibKeyService.latin(word))
      .filter((word: string) => word.length > 0 && !STOP_WORDS.includes(word.toLowerCase()))
  }

  static generate(item: LiteratureItem, rule: BibKeyRule): string {
    const pattern: string = rule.template
    if (!BibKeyService.validTemplate(pattern)) return ''
    const names: string[] = AuthorName.parseAuthors(item.author).map((person: AuthorName) =>
      BibKeyService.familyName(person, rule))
    const year: string = item.year > 0 ? item.year.toString() : ''
    const title: string[] = pattern.includes('{title') ? BibKeyService.words(item.title, rule)
      .slice(0, 2).map((word: string) => BibKeyService.capital(word)) : []
    let journal: string = ''
    if (pattern.includes('{journal}') && item.publication.length > 0) {
      const abbr: string = JournalAbbrevService.resolve(item.publication)
      const words: string[] = BibKeyService.words(abbr || item.publication, rule)
      journal = words.length === 1 ? words[0] : words.map((word: string) => word.charAt(0).toUpperCase()).join('')
    }
    const fields: Record<string, string> = {
      'author': names[0] ?? '', 'author2': names[1] ?? '', 'author3': names[2] ?? '',
      'initials': names.map((name: string) => name.charAt(0).toUpperCase()).join(''),
      'year': year, 'yy': year.slice(-2), 'title': title[0] ?? '', 'title2': title.join(''), 'journal': journal,
      'volume': BibKeyService.latin(item.volume), 'page': BibKeyService.latin(item.pages.split(/[-–—,]/)[0]),
      'id': item.id > 0 ? item.id.toString() : ''
    }
    let hasValue: boolean = false
    let key: string = pattern.replace(/\{[a-z0-9]+\}/g, (token: string): string => {
      const value: string = fields[token.slice(1, -1)]
      if (value.length > 0) hasValue = true
      return value
    })
    if (!hasValue || (pattern === '{author}{year}' && !fields['author'])) key = 'cite' + fields['id']
    if (rule.casing === 1) key = key.toLowerCase()
    if (rule.casing === 2) key = key.toUpperCase()
    if (rule.casing === 3) key = BibKeyService.capital(key)
    key = key.slice(0, 128)
    return LiteratureItem.validBibKey(key) ? key : 'cite' + fields['id']
  }

  static assign(item: LiteratureItem, legacy: boolean): string {
    return legacy ? CitationService.makeCiteKey(item) : BibKeyService.generate(item, BibKeyService.current())
  }

  static alternative(base: string, item: LiteratureItem): string {
    const rule: BibKeyRule = BibKeyService.current()
    if (rule.suffix !== 3) return base
    const keyword: string = BibKeyService.words(item.title, rule)[0] ?? ''
    if (!keyword || base.toLowerCase().endsWith(keyword.toLowerCase())) return base
    const tail: string = rule.casing === 1 ? keyword.toLowerCase() :
      rule.casing === 2 ? keyword.toUpperCase() : BibKeyService.capital(keyword)
    return (base + tail).slice(0, 128)
  }

  static suffix(base: string, index: number): string {
    if (index <= 0) return base
    const mode: number = BibKeyService.current().suffix
    let tail: string = ''
    if (mode === 0 || mode === 3) {
      while (index > 0) {
        index--
        tail = String.fromCharCode(97 + index % 26) + tail
        index = Math.floor(index / 26)
      }
    } else {
      tail = (mode === 1 ? '_' : '-') + (index + 1).toString()
    }
    return base.slice(0, 128 - tail.length) + tail
  }
}
