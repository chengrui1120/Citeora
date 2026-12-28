import { LiteratureItem } from './LiteratureItem'

export class PublicationType {
  key: string
  zh: string
  en: string
  code: string
  terms: string

  constructor(key: string, zh: string, en: string, code: string, terms: string = '') {
    this.key = key
    this.zh = zh
    this.en = en
    this.code = code
    this.terms = [key, zh, en, code, terms].join(' ').toLowerCase()
  }
}

export class PublicationTypes {
  static readonly types: PublicationType[] = [
    new PublicationType('journalArticle', '期刊论文', 'Journal article', 'J', '杂志'),
    new PublicationType('unclassifiedThesis', '学位论文', 'Thesis', 'D', '博士 硕士 master phd'),
    new PublicationType('conferencePaper', '会议论文', 'Conference paper', 'C', 'inproceedings 论文集'),
    new PublicationType('patent', '专利', 'Patent', 'P'),
    new PublicationType('book', '图书', 'Book', 'M', '专著 书籍'),
    new PublicationType('bookChapter', '图书章节', 'Book chapter', 'M', 'inbook incollection bookSection'),
    new PublicationType('report', '研究报告', 'Report', 'R', '技术报告 techreport'),
    new PublicationType('standard', '标准', 'Standard', 'S'),
    new PublicationType('webpage', '网页', 'Web page', 'EB/OL', 'online'),
    new PublicationType('dataset', '数据集', 'Dataset', 'DS'),
    new PublicationType('software', '软件', 'Software', 'CP'),
    new PublicationType('preprint', '预印本', 'Preprint', 'PP'),
    new PublicationType('online', '在线资源', 'Online resource', 'EB/OL'),
    new PublicationType('misc', '其他文献', 'Other', 'Z')
  ]

  static readonly degrees: PublicationType[] = [
    new PublicationType('unclassifiedThesis', '学位未注明', 'Unspecified', 'D'),
    new PublicationType('mastersthesis', '硕士学位论文', "Master's thesis", 'D'),
    new PublicationType('thesis', '博士学位论文', 'Doctoral thesis', 'D')
  ]

  static isThesis(type: string): boolean {
    const k = LiteratureItem.canonicalType(type)
    return k === 'thesis' || k === 'mastersthesis' || k === 'unclassifiedThesis'
  }

  static find(filter: string): PublicationType[] {
    const q = filter.trim().toLowerCase().replace(/[\[\]]/g, '')
    const codes = PublicationTypes.types.filter((v: PublicationType) => v.code.toLowerCase() === q)
    if (codes.length) return codes
    return PublicationTypes.types.filter((v: PublicationType) => v.terms.includes(q))
  }

  static label(type: string, zh: boolean): string {
    const k = LiteratureItem.canonicalType(type)
    const entry = (PublicationTypes.isThesis(k) && k !== 'unclassifiedThesis' ?
      PublicationTypes.degrees : PublicationTypes.types).find((v: PublicationType) => v.key === k)
    if (!entry) return type || (zh ? '选择文献类型' : 'Choose type')
    return (zh ? entry.zh : entry.en) + ' [' + entry.code + ']'
  }

  // Primary fields change with the selected type. Secondary fields remain
  // accessible after changing type so historical metadata is never discarded.
  static primary(type: string): string[] {
    const key = LiteratureItem.canonicalType(type)
    if (PublicationTypes.isThesis(key)) return ['publisher', 'place', 'pages']
    switch (key) {
      case 'book': return ['publisher', 'place', 'edition']
      case 'bookChapter': return ['publication', 'publisher', 'pages', 'place', 'edition']
      case 'conferencePaper': return ['conference', 'publication', 'place', 'pages', 'publisher']
      case 'patent': case 'standard': return ['publisher', 'place', 'publication']
      case 'report': return ['publisher', 'place', 'issue', 'pages']
      case 'webpage': case 'online': return ['publication', 'accessDate', 'link']
      case 'dataset': case 'software': return ['publisher', 'edition', 'link']
      case 'preprint': return ['publication', 'edition', 'link']
      default: return ['publication', 'volume', 'issue', 'pages']
    }
  }

  static fields(type: string, values: Record<string, string>, more: boolean, focused: string = ''): string[] {
    const fields = PublicationTypes.primary(type)
    for (const k of ['publication', 'volume', 'issue', 'pages', 'publisher', 'conference', 'link',
      'place', 'edition', 'accessDate', 'keywords']) {
      if (!fields.includes(k) && (more || values[k] || focused === k)) fields.push(k)
    }
    return fields
  }

  static fieldLabel(type: string, field: string, zh: boolean): string {
    const k = LiteratureItem.canonicalType(type)
    const digital = k === 'dataset' || k === 'software' || k === 'preprint'
    if (field === 'author' && k === 'patent') return zh ? '发明人' : 'Inventors'
    if (field === 'publication') {
      if (k === 'patent') return zh ? '专利号' : 'Patent number'
      if (k === 'standard') return zh ? '标准号' : 'Standard number'
      if (k === 'conferencePaper') return zh ? '论文集名称' : 'Proceedings title'
      if (k === 'bookChapter') return zh ? '书名' : 'Book title'
      if (k === 'online' || k === 'webpage') return zh ? '网站名称' : 'Site'
      if (k === 'journalArticle') return zh ? '期刊名称' : 'Journal'
      if (k === 'preprint') return zh ? '预印本平台' : 'Repository'
    }
    if (field === 'publisher') {
      if (PublicationTypes.isThesis(k)) return zh ? '授予单位' : 'University'
      if (k === 'patent') return zh ? '申请人' : 'Applicant'
      if (k === 'report' || k === 'standard') return zh ? '发布机构' : 'Institution'
      if (digital) return zh ? '存储平台' : 'Repository'
    }
    if (field === 'place') {
      if (PublicationTypes.isThesis(k)) return zh ? '授予地' : 'Award location'
      if (k === 'conferencePaper') return zh ? '会议地点' : 'Event location'
      if (k === 'patent' || k === 'standard') return zh ? '国家 / 地区' : 'Country / region'
    }
    if (field === 'issue' && k === 'report') return zh ? '报告编号' : 'Report number'
    if (field === 'edition' && digital) return zh ? '版本' : 'Version'
    const names: Record<string, string> = zh ?
      { 'title': '标题', 'author': '作者', 'itemType': '文献类型', 'year': '年份', 'summary': '摘要',
        'publication': '来源', 'publisher': '出版社', 'volume': '卷', 'issue': '期', 'conference': '会议名称',
        'keywords': '关键词', 'accessDate': '访问日期', 'edition': '版次', 'place': '出版地', 'link': '网址', 'pages': '页码' } :
      { 'title': 'Title', 'author': 'Authors', 'itemType': 'Type', 'year': 'Year', 'summary': 'Abstract',
        'publication': 'Source', 'publisher': 'Publisher', 'volume': 'Volume', 'issue': 'Issue', 'conference': 'Conference',
        'keywords': 'Keywords', 'accessDate': 'Accessed', 'edition': 'Edition', 'place': 'Place', 'link': 'URL', 'pages': 'Pages' }
    return names[field] ?? field
  }
}
