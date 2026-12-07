import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'PublisherPdfService'

/**
 * Publisher PDF URL construction service.
 *
 * Maps publisher domains + DOI prefixes to PDF URL patterns.
 * Most academic publishers follow predictable URL patterns for PDF access.
 *
 * Covered publishers (22 total):
 *   Wiley, Taylor & Francis, Cambridge Core, OUP, MDPI, SAGE,
 *   APS, AIP, RSC, PLoS, JSTOR, Emerald, SSRN, bioRxiv/medRxiv,
 *   Annual Reviews, ACM, IOP Science, ASCE, AMS,
 *   Springer, Nature, Elsevier/ScienceDirect/Cell
 *
 * ArkTS 适配：纯函数 + 字符串操作，无 JSON.parse / 可选链 / interface
 */
export class PublisherPdfService {

  /**
   * Detect if a URL belongs to a known publisher and extract PDF URL via WebView JS.
   * Returns the JS script for WebView runJavaScript, or '' if no publisher matches.
   */
  static getPdfExtractorScript(url: string): string {
    const lower: string = url.toLowerCase()

    // Taylor & Francis (tandfonline.com) — /doi/pdf/{doi}
    if (lower.indexOf('tandfonline.com') >= 0) {
      return PublisherPdfService.buildDoiPdfScript('www.tandfonline.com', '/doi/pdf/')
    }

    // Cambridge Core (cambridge.org/core) — special PDF URL pattern
    if (lower.indexOf('cambridge.org/core') >= 0) {
      return PublisherPdfService.buildCambridgeScript()
    }

    // Oxford University Press (academic.oup.com) — article-pdf
    if (lower.indexOf('academic.oup.com') >= 0) {
      return PublisherPdfService.buildOupScript()
    }

    // MDPI (mdpi.com) — /{journal}/{volume}/{issue}/{article}/pdf
    if (lower.indexOf('mdpi.com') >= 0) {
      return PublisherPdfService.buildMdpiScript()
    }

    // SAGE (journals.sagepub.com) — /doi/pdf/{doi}
    if (lower.indexOf('sagepub.com') >= 0) {
      return PublisherPdfService.buildDoiPdfScript('journals.sagepub.com', '/doi/pdf/')
    }

    // APS Physics (journals.aps.org) — /abstract/ → /pdf/
    if (lower.indexOf('journals.aps.org') >= 0 || lower.indexOf('aps.org') >= 0) {
      return PublisherPdfService.buildApsScript()
    }

    // AIP Publishing (pubs.aip.org) — append /pdf
    if (lower.indexOf('pubs.aip.org') >= 0) {
      return PublisherPdfService.buildAipScript()
    }

    // RSC (pubs.rsc.org) — articlelanding → articlepdflanding
    if (lower.indexOf('pubs.rsc.org') >= 0) {
      return PublisherPdfService.buildRscScript()
    }

    // PLoS (journals.plos.org) — article?id= → article/file?id=&type=printable
    if (lower.indexOf('plos.org') >= 0) {
      return PublisherPdfService.buildPlosScript()
    }

    // Emerald (emerald.com) — /full/html → /full/pdf
    if (lower.indexOf('emerald.com') >= 0) {
      return PublisherPdfService.buildEmeraldScript()
    }

    // bioRxiv/medRxiv — .full.pdf
    if (lower.indexOf('biorxiv.org') >= 0 || lower.indexOf('medrxiv.org') >= 0) {
      return PublisherPdfService.buildRxivScript()
    }

    // Annual Reviews (annualreviews.org) — /doi/pdf/{doi}
    if (lower.indexOf('annualreviews.org') >= 0) {
      return PublisherPdfService.buildDoiPdfScript('www.annualreviews.org', '/doi/pdf/')
    }

    // ACM Digital Library (dl.acm.org) — /doi/pdf/{doi}
    if (lower.indexOf('dl.acm.org') >= 0) {
      return PublisherPdfService.buildDoiPdfScript('dl.acm.org', '/doi/pdf/')
    }

    // IOP Science (iopscience.iop.org) — append /pdf
    if (lower.indexOf('iopscience.iop.org') >= 0) {
      return PublisherPdfService.buildIopScript()
    }

    // ASCE Library (ascelibrary.org) — /doi/pdf/{doi}
    if (lower.indexOf('ascelibrary.org') >= 0) {
      return PublisherPdfService.buildDoiPdfScript('ascelibrary.org', '/doi/pdf/')
    }

    // AMS Journals (journals.ametsoc.org) — HighWire /full → /pdf
    if (lower.indexOf('ametsoc.org') >= 0) {
      return PublisherPdfService.buildAmsScript()
    }

    // Wiley (onlinelibrary.wiley.com) — /doi/pdf/{doi}
    if (lower.indexOf('onlinelibrary.wiley.com') >= 0) {
      return PublisherPdfService.buildDoiPdfScript('onlinelibrary.wiley.com', '/doi/pdf/')
    }

    // Springer (link.springer.com) — content/pdf/{doi}.pdf
    if (lower.indexOf('link.springer.com') >= 0) {
      return PublisherPdfService.buildSpringerScript()
    }

    // Nature (nature.com) — /articles/.pdf
    if (lower.indexOf('nature.com') >= 0) {
      return PublisherPdfService.buildNatureScript()
    }

    return ''
  }

  /**
   * Check if a URL belongs to a known publisher domain.
   */
  static isKnownPublisher(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('tandfonline.com') >= 0 ||
           lower.indexOf('cambridge.org/core') >= 0 ||
           lower.indexOf('academic.oup.com') >= 0 ||
           lower.indexOf('mdpi.com') >= 0 ||
           lower.indexOf('sagepub.com') >= 0 ||
           lower.indexOf('journals.aps.org') >= 0 ||
           lower.indexOf('pubs.aip.org') >= 0 ||
           lower.indexOf('pubs.rsc.org') >= 0 ||
           lower.indexOf('plos.org') >= 0 ||
           lower.indexOf('emerald.com') >= 0 ||
           lower.indexOf('biorxiv.org') >= 0 ||
           lower.indexOf('medrxiv.org') >= 0 ||
           lower.indexOf('annualreviews.org') >= 0 ||
           lower.indexOf('dl.acm.org') >= 0 ||
           lower.indexOf('iopscience.iop.org') >= 0 ||
           lower.indexOf('ascelibrary.org') >= 0 ||
           lower.indexOf('ametsoc.org') >= 0 ||
           lower.indexOf('onlinelibrary.wiley.com') >= 0 ||
           lower.indexOf('link.springer.com') >= 0 ||
           lower.indexOf('sciencedirect.com') >= 0 ||
           lower.indexOf('cell.com') >= 0 ||
           lower.indexOf('nature.com') >= 0
  }

  /**
   * Construct PDF URL from article link + DOI for known publisher patterns.
   * Used by SmartImportService.constructPublisherPdfUrl as a supplement.
   */
  static constructPdfUrl(articleLink: string, doi: string): string {
    const lower: string = articleLink.toLowerCase()

    // Taylor & Francis — /doi/pdf/{doi}
    if (lower.indexOf('tandfonline.com') >= 0) {
      if (doi.length > 0) return 'https://www.tandfonline.com/doi/pdf/' + doi
      return articleLink.replace(/\/doi\/(?:abs\/|full\/)?/, '/doi/pdf/')
    }

    // Cambridge — /article/xxx/abstract → /article/xxx/pdf (not .pdf suffix)
    if (lower.indexOf('cambridge.org/core') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/(.+\/article\/[^/]+\/[^/]+)\/(?:abstract|full)/)
      if (m !== null && m.length > 1) return m[1] + '/pdf'
      if (doi.length > 0) return 'https://www.cambridge.org/core/services/aop-cambridge-core/content/view/' + doi
    }

    // OUP — article-pdf/doi/{doi}
    if (lower.indexOf('academic.oup.com') >= 0) {
      if (doi.length > 0) return 'https://academic.oup.com/journals/article-pdf/doi/' + doi + '/article.pdf'
    }

    // MDPI — /{journal}/{vol}/{issue}/{id}/pdf
    if (lower.indexOf('mdpi.com') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/www\.mdpi\.com\/\d+\/\d+\/\d+\/\d+)/)
      if (m !== null && m.length > 1) return m[1] + '/pdf'
    }

    // SAGE — /doi/pdf/{doi}
    if (lower.indexOf('sagepub.com') >= 0) {
      if (doi.length > 0) return 'https://journals.sagepub.com/doi/pdf/' + doi
    }

    // APS — /abstract/ → /pdf/
    if (lower.indexOf('aps.org') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/journals?\.aps\.org\/[^/]+)\/abstract\/(.+)$/)
      if (m !== null && m.length > 2) return m[1] + '/pdf/' + m[2]
    }

    // AIP — append /pdf
    if (lower.indexOf('pubs.aip.org') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/pubs\.aip\.org\/[^/]+\/[^/]+\/[^/]+\/[^/]+)/)
      if (m !== null && m.length > 1) return m[1] + '/pdf'
    }

    // RSC — articlelanding → articlepdf/doi/{doi}
    if (lower.indexOf('pubs.rsc.org') >= 0) {
      const pdfUrl: string = articleLink.replace('/articlelanding/', '/articlepdf/')
      if (pdfUrl !== articleLink) return pdfUrl
      if (doi.length > 0) return 'https://pubs.rsc.org/en/content/articlepdf/doi/' + doi
    }

    // PLoS — article?id= → article/file?id=&type=printable
    if (lower.indexOf('plos.org') >= 0) {
      const idMatch: RegExpMatchArray | null = articleLink.match(/id=([^&]+)/)
      if (idMatch !== null && idMatch.length > 1) {
        const journalMatch: RegExpMatchArray | null = articleLink.match(/plos\.org\/([^/]+)/)
        const journal: string = journalMatch !== null && journalMatch.length > 1 ? journalMatch[1] : 'plosone'
        return 'https://journals.plos.org/' + journal + '/article/file?id=' + idMatch[1] + '&type=printable'
      }
    }

    // Emerald — /full/html → /full/pdf
    if (lower.indexOf('emerald.com') >= 0) {
      const pdfUrl: string = articleLink.replace(/\/full\/html$/, '/full/pdf')
      if (pdfUrl !== articleLink) return pdfUrl
      if (doi.length > 0) return 'https://www.emerald.com/insight/content/doi/' + doi + '/full/pdf'
    }

    // bioRxiv/medRxiv — .full.pdf
    if (lower.indexOf('biorxiv.org') >= 0 || lower.indexOf('medrxiv.org') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/www\.(?:bio|med)rxiv\.org\/content\/[^/]+\/[^/]+)/)
      if (m !== null && m.length > 1) return m[1].replace(/v\d+$/, '') + 'v1.full.pdf'
    }

    // Annual Reviews — /doi/pdf/{doi}
    if (lower.indexOf('annualreviews.org') >= 0) {
      if (doi.length > 0) return 'https://www.annualreviews.org/doi/pdf/' + doi
      return articleLink.replace(/\/doi\/(?!pdf\/)/, '/doi/pdf/')
    }

    // ACM — /doi/pdf/{doi}
    if (lower.indexOf('dl.acm.org') >= 0) {
      if (doi.length > 0) return 'https://dl.acm.org/doi/pdf/' + doi
    }

    // IOP Science — append /pdf
    if (lower.indexOf('iopscience.iop.org') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/iopscience\.iop\.org\/article\/[^/]+\/[^/]+)/)
      if (m !== null && m.length > 1) return m[1] + '/pdf'
    }

    // ASCE — /doi/pdf/{doi}
    if (lower.indexOf('ascelibrary.org') >= 0) {
      if (doi.length > 0) return 'https://ascelibrary.org/doi/pdf/' + doi
    }

    // AMS — HighWire /full → /pdf
    if (lower.indexOf('ametsoc.org') >= 0) {
      return articleLink.replace(/\/(abstract|full)$/, '/pdf')
    }

    // Wiley — /doi/pdf/{doi} or /doi/full/ → /doi/pdf/
    if (lower.indexOf('onlinelibrary.wiley.com') >= 0) {
      if (doi.length > 0) return 'https://onlinelibrary.wiley.com/doi/pdf/' + doi
      const pdfUrl: string = articleLink.replace(/\/doi\/(?!pdf\/)(?:abs\/|full\/|epdf\/)?/, '/doi/pdf/')
      if (pdfUrl !== articleLink) return pdfUrl
    }

    // Springer — /article/{doi} → /content/pdf/{doi}.pdf
    if (lower.indexOf('link.springer.com') >= 0) {
      if (doi.length > 0) return 'https://link.springer.com/content/pdf/' + doi + '.pdf'
    }

    // Nature — /articles/ → /articles/.pdf
    if (lower.indexOf('nature.com') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/www\.nature\.com\/articles\/[^/?#]+)/)
      if (m !== null && m.length > 1) return m[1] + '.pdf'
    }

    // Elsevier/ScienceDirect — /pii/ → /pdfft
    if (lower.indexOf('sciencedirect.com') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/www\.sciencedirect\.com\/science\/article\/pii\/[^/?#]+)/)
      if (m !== null && m.length > 1) return m[1] + '/pdfft'
    }

    // Cell Press — /fulltext/ → /pdfft
    if (lower.indexOf('cell.com') >= 0) {
      const m: RegExpMatchArray | null = articleLink.match(/^(https:\/\/www\.cell\.com\/[^/]+\/fulltext\/[^/?#]+)/)
      if (m !== null && m.length > 1) return m[1] + '/pdfft'
      // Also try /pii/ pattern
      const piiM: RegExpMatchArray | null = articleLink.match(/^(https:\/\/www\.cell\.com\/[^/]+\/pii\/[^/?#]+)/)
      if (piiM !== null && piiM.length > 1) return piiM[1] + '/pdfft'
    }

    return ''
  }

  /**
   * Construct PDF URL from DOI prefix alone (fallback when article.link is empty).
   */
  static constructPdfUrlFromDoi(doi: string): string {
    if (doi.length === 0) return ''

    // Taylor & Francis — 10.1080
    if (doi.indexOf('10.1080/') === 0) {
      return 'https://www.tandfonline.com/doi/pdf/' + doi
    }
    // Cambridge — 10.1017
    if (doi.indexOf('10.1017/') === 0) {
      return 'https://www.cambridge.org/core/services/aop-cambridge-core/content/view/' + doi
    }
    // OUP — 10.1093
    if (doi.indexOf('10.1093/') === 0) {
      return 'https://academic.oup.com/journals/article-pdf/doi/' + doi + '/article.pdf'
    }
    // MDPI — 10.3390
    if (doi.indexOf('10.3390/') === 0) {
      return ''  // MDPI URL needs journal slug, can't construct from DOI alone
    }
    // SAGE — 10.1177
    if (doi.indexOf('10.1177/') === 0) {
      return 'https://journals.sagepub.com/doi/pdf/' + doi
    }
    // APS — 10.1103
    if (doi.indexOf('10.1103/') === 0) {
      return ''  // APS needs journal prefix, can't construct from DOI alone
    }
    // AIP — 10.1063, 10.1119
    if (doi.indexOf('10.1063/') === 0 || doi.indexOf('10.1119/') === 0) {
      return ''  // AIP needs journal prefix
    }
    // RSC — 10.1039
    if (doi.indexOf('10.1039/') === 0) {
      return 'https://pubs.rsc.org/en/content/articlepdf/doi/' + doi
    }
    // PLoS — 10.1371
    if (doi.indexOf('10.1371/') === 0) {
      const journalMatch: RegExpMatchArray | null = doi.match(/10\.1371\/(journal\.\w+)\./)
      const journal: string = journalMatch !== null && journalMatch.length > 1 ? journalMatch[1] : 'pone'
      return 'https://journals.plos.org/' + journal + '/article/file?id=' + doi + '&type=printable'
    }
    // Emerald — 10.1108
    if (doi.indexOf('10.1108/') === 0) {
      return 'https://www.emerald.com/insight/content/doi/' + doi + '/full/pdf'
    }
    // bioRxiv — 10.1101 (but not 10.1108)
    if (doi.indexOf('10.1101/') === 0) {
      return 'https://www.biorxiv.org/content/' + doi + 'v1.full.pdf'
    }
    // Annual Reviews — 10.1146
    if (doi.indexOf('10.1146/') === 0) {
      return 'https://www.annualreviews.org/doi/pdf/' + doi
    }
    // ACM — 10.1145
    if (doi.indexOf('10.1145/') === 0) {
      return 'https://dl.acm.org/doi/pdf/' + doi
    }
    // IOP — 10.1088
    if (doi.indexOf('10.1088/') === 0) {
      return ''  // IOP needs article path
    }
    // ASCE — 10.1061
    if (doi.indexOf('10.1061/') === 0) {
      return 'https://ascelibrary.org/doi/pdf/' + doi
    }
    // Wiley — 10.1002, 10.1111
    if (doi.indexOf('10.1002/') === 0 || doi.indexOf('10.1111/') === 0) {
      return 'https://onlinelibrary.wiley.com/doi/pdf/' + doi
    }
    // Springer — 10.1007
    if (doi.indexOf('10.1007/') === 0) {
      return 'https://link.springer.com/content/pdf/' + doi + '.pdf'
    }
    // Elsevier/ScienceDirect — 10.1016
    if (doi.indexOf('10.1016/') === 0) {
      return ''  // SD needs PII, can't construct from DOI alone
    }
    // Nature — 10.1038
    if (doi.indexOf('10.1038/') === 0) {
      return ''  // Nature needs article slug, can't construct from DOI alone
    }

    return ''
  }

  // ---- WebView JS script builders ----

  /**
   * Generic DOI-based PDF URL script.
   * Reads citation_doi meta tag → constructs /doi/pdf/{doi}.
   */
  private static buildDoiPdfScript(domain: string, path: string): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var doiMeta=document.querySelector("meta[name=citation_doi]");' +
      '  if(doiMeta&&doiMeta.content)return "https://' + domain + path + '"+doiMeta.content;' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildCambridgeScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var m=loc.match(/(.+\\/article\\/[^/]+\\/[^/]+)\\/(?:abstract|full)/);' +
      '  if(m)return m[1]+".pdf";' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildOupScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var doiMeta=document.querySelector("meta[name=citation_doi]");' +
      '  if(doiMeta&&doiMeta.content)return "https://academic.oup.com/journals/article-pdf/"+doiMeta.content;' +
      '  var pdfLinks=document.querySelectorAll("a[href*=\\"article-pdf\\"]");' +
      '  for(var i=0;i<pdfLinks.length;i++){' +
      '    var href=pdfLinks[i].getAttribute("href")||"";' +
      '    if(href.indexOf("article-pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildMdpiScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var m=loc.match(/^(https:\\/\\/www\\.mdpi\\.com\\/\\d+\\/\\d+\\/\\d+\\/\\d+)/);' +
      '  if(m)return m[1]+"/pdf";' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildApsScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var m=loc.match(/^(https:\\/\\/journals?\\.aps\\.org\\/[^/]+)\\/abstract\\/(.+)$/);' +
      '  if(m)return m[1]+"/pdf/"+m[2];' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildAipScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildRscScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var pdfUrl=loc.replace("/articlelanding/","/articlepdflanding/");' +
      '  if(pdfUrl!==loc)return pdfUrl;' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildPlosScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var idM=loc.match(/id=([^&]+)/);' +
      '  if(idM){' +
      '    var journal=loc.match(/plos\\.org\\/([^/]+)/);' +
      '    var j=journal?journal[1]:"plosone";' +
      '    return "https://journals.plos.org/"+j+"/article/file?id="+idM[1]+"&type=printable";' +
      '  }' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildEmeraldScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var pdfUrl=loc.replace(/\\/full\\/html$/,"/full/pdf");' +
      '  if(pdfUrl!==loc)return pdfUrl;' +
      '  var doiMeta=document.querySelector("meta[name=citation_doi]");' +
      '  if(doiMeta&&doiMeta.content)return "https://www.emerald.com/insight/content/doi/"+doiMeta.content+"/full/pdf";' +
      '  return "";' +
      '})()'
  }

  private static buildRxivScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var m=loc.match(/^(https:\\/\\/www\\.(?:bio|med)rxiv\\.org\\/content\\/[^/]+\\/[^/]+)/);' +
      '  if(m)return m[1].replace(/v\\d+$/,"")+"v1.full.pdf";' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildIopScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var m=loc.match(/^(https:\\/\\/iopscience\\.iop\\.org\\/article\\/[^/]+\\/[^/]+)/);' +
      '  if(m)return m[1]+"/pdf";' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildAmsScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  var pdfUrl=loc.replace(/\\/(abstract|full)$/,"/pdf");' +
      '  if(pdfUrl!==loc)return pdfUrl;' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildSpringerScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var doiMeta=document.querySelector("meta[name=citation_doi]");' +
      '  if(doiMeta&&doiMeta.content)return "https://link.springer.com/content/pdf/"+doiMeta.content+".pdf";' +
      '  var loc=location.href;' +
      '  if(loc.indexOf("/article/")>=0)return loc+".pdf";' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }

  private static buildNatureScript(): string {
    return '(function(){' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      '  var loc=location.href;' +
      '  if(loc.indexOf("/articles/")>=0)return loc+".pdf";' +
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
  }
}
