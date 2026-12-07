import { webview } from '@kit.ArkWeb'
import { PublisherPdfService } from './PublisherPdfService'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfUrlExtractor'

/**
 * Per-site PDF URL extraction logic, inspired by Zotero's translator architecture.
 *
 * Key design decisions:
 * 1. All extraction runs inside the WebView's JS context via runJavaScript,
 *    because CF-protected sites (Nature, Science, Cell) require CF cookies
 *    that only the WebView has after passing Turnstile verification.
 * 2. Each site has its own extraction strategy based on its DOM structure.
 * 3. Falls back to generic heuristics for unrecognized sites.
 *
 * Zotero reference:
 * - IEEE Xplore.js: two-hop via stamp.jsp iframe
 * - ScienceDirect.js: five-level fallback (#pdfLink → citation_pdf_url → JSON data)
 * - Cell Press.js: reuses ScienceDirect logic + download=true param
 * - ACS Publications.js: simple /doi/pdf/ URL construction
 */
export class PdfUrlExtractor {
  /**
   * Extract PDF URL from the current page loaded in the WebView.
   * Returns the PDF URL or '' if not found.
   */
  static async extractFromCurrentPage(url: string, controller: webview.WebviewController): Promise<string> {
    const lower: string = url.toLowerCase()

    // IEEE — already handled by IeeeService, but add WebView-based extraction
    // for stamp.jsp pages where we can extract directly from the DOM
    if (lower.indexOf('ieeexplore.ieee.org') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractIEEE(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // ScienceDirect (sciencedirect.com)
    if (lower.indexOf('sciencedirect.com') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractScienceDirect(controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Cell Press (cell.com, etc.) — uses ScienceDirect backend
    if (lower.indexOf('cell.com/') >= 0 ||
        lower.indexOf('biophysj.org/') >= 0 ||
        lower.indexOf('ajhg.org/') >= 0 ||
        lower.indexOf('structurejournal.org/') >= 0 ||
        lower.indexOf('molecular-cell.org/') >= 0 ||
        lower.indexOf('developmental-cell.org/') >= 0 ||
        lower.indexOf('cancer-cell.org/') >= 0 ||
        lower.indexOf('immunity.com/') >= 0 ||
        lower.indexOf('neuron.org/') >= 0 ||
        lower.indexOf('current-biology.com/') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractCellPress(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Nature (nature.com)
    if (lower.indexOf('nature.com/') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractNature(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Science/AAAS (science.org)
    if (lower.indexOf('science.org/') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractScience(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // ACS Publications (pubs.acs.org)
    if (lower.indexOf('pubs.acs.org') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractACS(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Springer (link.springer.com)
    if (lower.indexOf('springer.com/') >= 0 || lower.indexOf('link.springer.com') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractSpringer(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Wiley (onlinelibrary.wiley.com)
    if (lower.indexOf('wiley.com/') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractWiley(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // arXiv (arxiv.org) — /abs/ → /pdf/ URL replacement
    if (lower.indexOf('arxiv.org') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractArxiv(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // JSTOR (jstor.org)
    if (lower.indexOf('jstor.org') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractJstor(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // CNKI (cnki.net / cnki.com.cn)
    if (lower.indexOf('cnki.net') >= 0 || lower.indexOf('cnki.com.cn') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractCnki(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Wanfang (wanfangdata.com.cn)
    if (lower.indexOf('wanfangdata.com.cn') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractWanfang(controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // CQVIP (cqvip.com)
    if (lower.indexOf('cqvip.com') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractCqvip(url, controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // PubMed/PMC (ncbi.nlm.nih.gov)
    if (lower.indexOf('ncbi.nlm.nih.gov') >= 0) {
      const pdfUrl: string = await PdfUrlExtractor.extractPubmed(controller)
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // New publisher sites (Taylor & Francis, Cambridge, OUP, MDPI, etc.)
    const publisherScript: string = PublisherPdfService.getPdfExtractorScript(url)
    if (publisherScript.length > 0) {
      const pdfUrl: string = await PdfUrlExtractor.runScript(publisherScript, controller, 'Publisher')
      if (pdfUrl.length > 0) {
        return pdfUrl
      }
    }

    // Generic fallback: try all standard methods
    const genericUrl: string = await PdfUrlExtractor.extractGeneric(controller)
    if (genericUrl.length > 0) {
      return genericUrl
    }

    hilog.warn(DOMAIN, TAG, `extractFromCurrentPage: no PDF URL found for ${url}`)
    return ''
  }

  /**
   * IEEE: Extract from stamp.jsp iframe or construct getPDF.jsp URL.
   * Zotero: <iframe src="xxx.pdf"> / <iframe src="getPDF.jsp"> / <meta REFRESH>
   */
  private static async extractIEEE(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      '  var m;' +
      // 1. citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. iframe/frame with .pdf or getPDF.jsp
      '  var frames=document.querySelectorAll("iframe,frame");' +
      '  for(var i=0;i<frames.length;i++){' +
      '    var src=frames[i].getAttribute("src")||"";' +
      '    if(src.indexOf(".pdf")>=0||src.indexOf("getPDF.jsp")>=0||src.indexOf("stampPDF")>=0)' +
      '      return src.startsWith("http")?src:"https://ieeexplore.ieee.org"+(src.startsWith("/")?"":"/")+src;' +
      '  }' +
      // 3. <meta HTTP-EQUIV="REFRESH">
      '  var metas=document.querySelectorAll("meta[http-equiv=refresh]");' +
      '  for(var j=0;j<metas.length;j++){' +
      '    var c=metas[j].getAttribute("content")||"";' +
      '    m=c.match(/url=([^\s"]+)/i);' +
      '    if(m&&(m[1].indexOf(".pdf")>=0||m[1].indexOf("getPDF.jsp")>=0))' +
      '      return m[1].startsWith("http")?m[1]:"https://ieeexplore.ieee.org"+m[1];' +
      '  }' +
      // 4. embed src
      '  var embeds=document.querySelectorAll("embed");' +
      '  for(var k=0;k<embeds.length;k++){' +
      '    var es=embeds[k].getAttribute("src")||"";' +
      '    if(es.indexOf(".pdf")>=0||es.indexOf("getPDF.jsp")>=0)' +
      '      return es.startsWith("http")?es:"https://ieeexplore.ieee.org"+(es.startsWith("/")?"":"/")+es;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'IEEE')
  }

  /**
   * ScienceDirect: Zotero-aligned 6-level fallback strategy.
   *
   * KEY INSIGHT: /pdfft?md5=...&pid=... URLs are INTERMEDIATE pages that
   * redirect via 302 to the CDN PDF URL. The WebView's startDownload() does
   * NOT follow 302 redirects, so it captures the HTML intermediate page
   * instead of the real PDF. We must prioritize strategies that produce
   * direct CDN PDF URLs.
   *
   * Priority order (aligned with Zotero ScienceDirect.js):
   * 1. Access check — skip if no PDF access
   * 2. .PdfEmbed > object[data] with isDTMRedir=Y → already a final URL
   * 3. JSON metadata URL construction → direct CDN URL (MOST RELIABLE)
   * 4. Canonical URL + /pdfft?download=true → may bypass intermediate page
   * 5. #pdfLink / citation_pdf_url → intermediate page URL (needs redirect)
   * 6. Intermediate page parsing (meta refresh / redirect link)
   */
  private static async extractScienceDirect(controller: webview.WebviewController): Promise<string> {
    // Phase 1: Extract the actual PDF URL from the page's JS context
    // ScienceDirect's PDF viewer already knows the CDN URL — we can intercept it
    const script: string =
      '(function(){' +
      // Level 1: Check for "No PDF access" markers
      '  if(document.querySelector(".no-access"))return "";' +
      '  if(document.querySelector(".accessContent"))return "";' +
      '  if(document.querySelector(".access-options-link-text"))return "";' +
      '  if(document.querySelector("#check-access-popover"))return "";' +
      // Level 2: .PdfEmbed > object[data] — check isDTMRedir=Y (final URL)
      '  var embedObj=document.querySelector(".PdfEmbed>object");' +
      '  if(embedObj){' +
      '    var data=embedObj.getAttribute("data")||"";' +
      '    if(data.indexOf("isDTMRedir=Y")>=0&&data.indexOf(".pdf")>=0)return data;' +
      '  }' +
      // Level 3: JSON metadata URL construction — try multiple nested structures
      '  try{' +
      '    var scripts=document.querySelectorAll("script[type=application/json]");' +
      '    for(var j=0;j<scripts.length;j++){' +
      '      var txt=scripts[j].textContent||"";' +
      '      if(txt.indexOf("pdfDownload")<0&&txt.indexOf("pdfDownload")<0&&txt.indexOf("PdfEmbed")<0&&txt.indexOf("pdfUrl")<0)continue;' +
      '      try{' +
      '        var parsed=JSON.parse(txt);' +
      '        var um=null;' +
      // Zotero format: json.article.pdfDownload.urlMetadata
      '        if(parsed&&parsed.article&&parsed.article.pdfDownload&&parsed.article.pdfDownload.urlMetadata)' +
      '          um=parsed.article.pdfDownload.urlMetadata;' +
      // Flat format
      '        else if(parsed&&parsed.pdfDownload&&parsed.pdfDownload.urlMetadata)' +
      '          um=parsed.pdfDownload.urlMetadata;' +
      // Search nested article structure
      '        else if(parsed&&parsed.article){' +
      '          var art=parsed.article;' +
      '          if(art.pdfDownload){' +
      '            if(art.pdfDownload.urlMetadata)um=art.pdfDownload.urlMetadata;' +
      '            else if(art.pdfDownload.pdfUrl)return art.pdfDownload.pdfUrl;' +
      '            else if(art.pdfDownload.url)return art.pdfDownload.url;' +
      '          }' +
      '        }' +
      '        if(um){' +
      '          var path=um.path||"";' +
      '          var pii=um.pii||"";' +
      '          var ext=um.pdfExtension||"/pdfft";' +
      '          var qp=um.queryParams||{};' +
      '          if(path&&pii){' +
      '            var url="/"+path+"/"+pii+ext;' +
      '            var first=true;' +
      '            var keys=["md5","pid","isDTMRedir"];' +
      '            for(var k=0;k<keys.length;k++){' +
      '              if(qp[keys[k]]){' +
      '                url+=(first?"?":"&")+keys[k]+"="+qp[keys[k]];' +
      '                first=false;' +
      '              }' +
      '            }' +
      '            return url;' +
      '          }' +
      '        }' +
      '      }catch(e2){}' +
      '    }' +
      '  }catch(e){}' +
      // Level 4: Try window.__NEXT_DATA__ (Next.js SSR data used by SD)
      '  try{' +
      '    if(window.__NEXT_DATA__&&window.__NEXT_DATA__.props&&window.__NEXT_DATA__.props.pageProps){' +
      '      var pp=window.__NEXT_DATA__.props.pageProps;' +
      '      if(pp.articlePdfUrl)return pp.articlePdfUrl;' +
      '      if(pp.pdfUrl)return pp.pdfUrl;' +
      '      if(pp.article&&pp.article.pdfDownload&&pp.article.pdfDownload.urlMetadata){' +
      '        var um2=pp.article.pdfDownload.urlMetadata;' +
      '        var path2=um2.path||"";var pii2=um2.pii||"";' +
      '        var ext2=um2.pdfExtension||"/pdfft";' +
      '        var qp2=um2.queryParams||{};' +
      '        if(path2&&pii2){' +
      '          var url2="/"+path2+"/"+pii2+ext2;' +
      '          var f2=true;' +
      '          var ks2=["md5","pid","isDTMRedir"];' +
      '          for(var k2=0;k2<ks2.length;k2++){' +
      '            if(qp2[ks2[k2]]){url2+=(f2?"?":"&")+ks2[k2]+"="+qp2[ks2[k2]];f2=false;}' +
      '          }' +
      '          return url2;' +
      '        }' +
      '      }' +
      '    }' +
      '  }catch(e3){}' +
      // Level 5: Try the embedded PDF viewer's known URL
      // SD uses react-pdf or an iframe — the actual CDN URL is often in a data attribute or JS state
      '  try{' +
      '    var pdfIframe=document.querySelector("iframe[src*=pdf],iframe[src*=sciencedirectassets]");' +
      '    if(pdfIframe){' +
      '      var src=pdfIframe.getAttribute("src")||"";' +
      '      if(src.indexOf(".pdf")>=0||src.indexOf("sciencedirectassets")>=0)return src;' +
      '    }' +
      '  }catch(e4){}' +
      // Level 6: Canonical URL + /pdfft?download=true
      '  var loc=location.href;' +
      '  var piiMatch=loc.match(/\\/science\\/article\\/(?:pii|abs)\\/([^/?#]+)/);' +
      '  if(piiMatch)return "/science/article/pii/"+piiMatch[1]+"/pdfft?download=true";' +
      // Level 7: #pdfLink / citation_pdf_url — intermediate page URLs (last resort)
      '  var pdfLink=document.querySelector("#pdfLink");' +
      '  if(pdfLink){' +
      '    var href=pdfLink.getAttribute("href")||"";' +
      '    if(href&&href!=="#")return href.startsWith("http")?href:href;' +
      '  }' +
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // Level 8: Intermediate page parsing
      '  var refreshMeta=document.querySelector("meta[http-equiv=REFRESH],meta[http-equiv=refresh]");' +
      '  if(refreshMeta){' +
      '    var c=refreshMeta.getAttribute("content")||"";' +
      '    var m=c.match(/url=([^"\\s]+)/i);' +
      '    if(m)return m[1];' +
      '  }' +
      '  var redirectLink=document.querySelector("#redirect-message a");' +
      '  if(redirectLink){' +
      '    var rhref=redirectLink.getAttribute("href")||"";' +
      '    if(rhref)return rhref;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'ScienceDirect')
  }

  /**
   * Cell Press: citation_pdf_url → Cell PDF button + download=true →
   * ScienceDirect intermediate page handling → download=true on final URL
   * Zotero: Extract from attachments + check for redirect page + append download=true
   */
  private static async extractCellPress(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // Helper: append download=true if not already present
      '  function withDownload(u){' +
      '    if(!u)return u;' +
      '    if(u.indexOf("download=true")>=0)return u;' +
      '    return u+(u.indexOf("?")>=0?"&":"?")+"download=true";' +
      '  }' +
      // Level 1: citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return withDownload(cpm.content);' +
      // Level 2: Cell PDF button (Cell Press specific selectors)
      '  var pdfBtn=document.querySelector("a.article-pdf-link,a[data-download-pdf],.pdf-download a");' +
      '  if(pdfBtn){' +
      '    var ph=pdfBtn.getAttribute("href")||"";' +
      '    if(ph)return withDownload(ph);' +
      '  }' +
      // Level 3: Generic PDF links with download=true
      '  var links=document.querySelectorAll("a[href*=\\.pdf],a[href*=\\"/pdf/\\"]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0||href.indexOf("/pdf/")>=0)' +
      '      return withDownload(href);' +
      '  }' +
      // Level 4: ScienceDirect intermediate page handling
      // Check for redirectToScienceURL() function (Cell Press redirect to SD)
      '  if(typeof redirectToScienceURL==="function"){' +
      '    try{' +
      '      var form=document.querySelector("form[name=RedirectForm]");' +
      '      if(form){' +
      '        var inputs=form.querySelectorAll("input");' +
      '        for(var j=0;j<inputs.length;j++){' +
      '          var v=inputs[j].value||"";' +
      '          if(v.indexOf("sciencedirect.com")>=0&&v.indexOf("pdf")>=0)' +
      '            return withDownload(v);' +
      '        }' +
      '      }' +
      '    }catch(e){}' +
      '  }' +
      // Level 5: meta HTTP-EQUIV=REFRESH redirect tracking
      '  var refreshMeta=document.querySelector("meta[http-equiv=REFRESH],meta[http-equiv=refresh]");' +
      '  if(refreshMeta){' +
      '    var c=refreshMeta.getAttribute("content")||"";' +
      '    var m=c.match(/url=([^"\\s]+)/i);' +
      '    if(m)return withDownload(m[1]);' +
      '  }' +
      // Level 6: #redirect-message a link
      '  var redirectLink=document.querySelector("#redirect-message a");' +
      '  if(redirectLink){' +
      '    var rhref=redirectLink.getAttribute("href")||"";' +
      '    if(rhref)return withDownload(rhref);' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'CellPress')
  }

  /**
   * Nature: /articles/ID → /articles/ID.pdf
   * Also checks for citation_pdf_url and page PDF links.
   */
  private static async extractNature(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. PDF link on page (Nature uses data-track-label or specific classes)
      '  var links=document.querySelectorAll("a[href*=\\.pdf],a[data-track-label*=pdf],a.c-pdf-download-link");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      // 3. Construct from URL: /articles/s41586-024-07744 → /articles/s41586-024-07744.pdf
      '  var loc=location.href;' +
      '  if(loc.indexOf("nature.com/articles/")>=0&&loc.indexOf(".pdf")<0){' +
      '    var base=loc.replace(/[?#].*$/,"");' +
      '    return base+".pdf";' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'Nature')
  }

  /**
   * Science/AAAS: .full. → .pdf. URL replacement + HighWire platform detection.
   * Also checks citation_pdf_url and page PDF links.
   */
  private static async extractScience(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // Level 1: citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // Level 2: data-track-action="download pdf" link (HighWire specific)
      '  var trackPdf=document.querySelector("a[data-track-action=\\"download pdf\\"]");' +
      '  if(trackPdf){' +
      '    var th=trackPdf.getAttribute("href")||"";' +
      '    if(th)return th;' +
      '  }' +
      // Level 3: PDF link on page
      '  var links=document.querySelectorAll("a[href*=\\.pdf],a[href*=\\"/pdf/\\"]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0||href.indexOf("/pdf/")>=0)return href;' +
      '  }' +
      // Level 4: HighWire .full. → .pdf. URL replacement
      '  var loc=location.href;' +
      // Check for HighWire page features
      '  var isHighWire=document.querySelector(".highwire-article-citation")||document.querySelector("meta[name=citation_publisher][content*=HighWire]");' +
      '  if(loc.indexOf(".full.")>=0){' +
      '    return loc.replace(".full.",".pdf.").replace(/[?#].*$/,"");' +
      '  }' +
      // Level 5: Construct from URL: /doi/10.1126/... → /doi/pdf/10.1126/...
      '  if(loc.indexOf("science.org/doi/")>=0&&loc.indexOf("/pdf/")<0){' +
      '    var base=loc.replace(/[?#].*$/,"");' +
      '    return base.replace("/doi/","/doi/pdf/");' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'Science')
  }

  /**
   * ACS Publications: /doi/abs/10.1021/... or /doi/full/10.1021/... → /doi/pdf/10.1021/...
   */
  private static async extractACS(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. If on epdf viewer, extract DOI and construct /doi/pdf/
      '  var loc=location.href;' +
      '  if(loc.indexOf("/doi/epdf/")>=0||loc.indexOf("/doi/abs/")>=0||loc.indexOf("/doi/full/")>=0){' +
      '    var m=loc.match(/\\/doi\\/(?:epdf|abs|full)\\/(10\\.[^/?]+)/);' +
      '    if(m)return "https://pubs.acs.org/doi/pdf/"+m[1];' +
      '  }' +
      // 3. PDF link on page
      '  var links=document.querySelectorAll("a[href*=\\"/doi/pdf/\\"]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf("/doi/pdf/")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'ACS')
  }

  /**
   * Springer: citation_pdf_url → PDF link → /content/pdf/{DOI}.pdf construction
   * Also attempts to extract DOI from page if citation_doi is missing.
   */
  private static async extractSpringer(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // Level 1: citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // Level 2: PDF download link
      '  var links=document.querySelectorAll("a[href*=\\.pdf],a[data-track-action*=pdf],a.c-pdf-download-link");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      // Level 3: Construct from DOI in meta tag → /content/pdf/{DOI}.pdf
      '  var doiMeta=document.querySelector("meta[name=citation_doi]");' +
      '  if(doiMeta&&doiMeta.content)return "https://link.springer.com/content/pdf/"+doiMeta.content+".pdf";' +
      // Level 4: Construct from URL: /article/10.1007/xxx → /content/pdf/10.1007/xxx.pdf
      '  var loc=location.href;' +
      '  var m=loc.match(/\\/article\\/(10\\.[^/?]+)/);' +
      '  if(m)return "https://link.springer.com/content/pdf/"+m[1]+".pdf";' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'Springer')
  }

  /**
   * Wiley: /pdf/ → /pdfdirect/ replacement + DOI fallback construction.
   * Wiley's /pdf/ URL returns an HTML viewer, not the actual PDF.
   * Must replace with /pdfdirect/ for direct PDF download.
   */
  private static async extractWiley(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // Helper: replace /pdf/ with /pdfdirect/ in path, but only if not already /pdfdirect/
      '  function fixPdfDirect(u){' +
      '    if(!u)return u;' +
      '    if(u.indexOf("/pdfdirect/")>=0)return u;' +
      '    if(u.indexOf("/pdf/")>=0){' +
      '      return u.replace("/pdf/","/pdfdirect/");' +
      '    }' +
      '    return u;' +
      '  }' +
      // Level 1: citation_pdf_url with /pdf/ → /pdfdirect/ replacement
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return fixPdfDirect(cpm.content);' +
      // Level 2: PDF download links (a[href*=pdfdirect], a[href*="/pdf/"]) with replacement
      '  var links=document.querySelectorAll("a[href*=pdfdirect],a[href*=\\"/pdf/\\"]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf("pdfdirect")>=0)return href;' +
      '    if(href.indexOf("/pdf/")>=0)return fixPdfDirect(href);' +
      '  }' +
      // Level 3: Construct from URL using DOI — /doi/pdfdirect/{DOI}
      '  var loc=location.href;' +
      '  var m=loc.match(/\\/doi\\/(?:abs|full|epdf)\\/(10\\.[^/?]+)/);' +
      '  if(m)return "https://onlinelibrary.wiley.com/doi/pdfdirect/"+m[1];' +
      // Level 4: Try extracting DOI from page and construct /doi/pdfdirect/
      '  var doiMeta=document.querySelector("meta[name=citation_doi]");' +
      '  if(doiMeta&&doiMeta.content){' +
      '    var doi=doiMeta.content;' +
      '    if(doi.indexOf("10.")===0)return "https://onlinelibrary.wiley.com/doi/pdfdirect/"+doi;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'Wiley')
  }

  /**
   * arXiv: /abs/ → /pdf/ URL replacement. Preserves version number.
   */
  private static async extractArxiv(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // Level 1: citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // Level 2: Replace /abs/ with /pdf/ in current URL
      '  var loc=location.href;' +
      '  if(loc.indexOf("/abs/")>=0){' +
      '    var pdfUrl=loc.replace("/abs/","/pdf/");' +
      '    if(pdfUrl.indexOf(".pdf")<0)pdfUrl+=".pdf";' +
      '    return pdfUrl;' +
      '  }' +
      // Level 3: Already on /pdf/ page — use current URL
      '  if(loc.indexOf("/pdf/")>=0){' +
      '    if(loc.indexOf(".pdf")>=0)return loc;' +
      '    return loc+".pdf";' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'arXiv')
  }

  /**
   * JSTOR: construct pdfplus URL from JSTOR ID.
   * /stable/ID → /stable/pdfplus/ID.pdf?acceptTC=true
   */
  private static async extractJstor(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // Level 1: citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // Level 2: JSTOR PDF download link on page
      '  var pdfLinks=document.querySelectorAll("a[href*=\\"pdfplus\\"],a[href*=\\"/pdf/\\"]");' +
      '  for(var i=0;i<pdfLinks.length;i++){' +
      '    var href=pdfLinks[i].getAttribute("href")||"";' +
      '    if(href.indexOf("pdfplus")>=0||href.indexOf("/pdf/")>=0)return href;' +
      '  }' +
      // Level 3: Construct from URL — /stable/ID → /stable/pdfplus/ID.pdf?acceptTC=true
      '  var loc=location.href;' +
      '  var m=loc.match(/\\/stable\\/(\\d+)/);' +
      '  if(m)return "https://www.jstor.org/stable/pdfplus/"+m[1]+".pdf?acceptTC=true";' +
      // Level 4: Also try /pss/ path
      '  var m2=loc.match(/\\/pss\\/(\\d+)/);' +
      '  if(m2)return "https://www.jstor.org/stable/pdfplus/"+m2[1]+".pdf?acceptTC=true";' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'JSTOR')
  }

  /**
   * CNKI: Extract PDF download URL from article page.
   * CNKI uses download.aspx with dbcode/filename params.
   */
  private static async extractCnki(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. PDF download link on page
      '  var links=document.querySelectorAll("a[href*=download],a[href*=pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf("download.aspx")>=0||href.indexOf(".pdf")>=0)' +
      '      return href.startsWith("http")?href:"https://kns.cnki.net"+(href.startsWith("/")?"":"/")+href;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'CNKI')
  }

  /**
   * Wanfang: Extract PDF URL from article page.
   * Wanfang may have pdfUrl JS variable or citation_pdf_url.
   */
  private static async extractWanfang(controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. JS variable pdfUrl / downloadUrl
      '  try{' +
      '    if(typeof pdfUrl!=="undefined"&&pdfUrl)return pdfUrl;' +
      '    if(typeof downloadUrl!=="undefined"&&downloadUrl)return downloadUrl;' +
      '  }catch(e){}' +
      // 3. PDF download link
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'Wanfang')
  }

  /**
   * CQVIP: Extract PDF download URL.
   * CQVIP uses /Qikan/Article/Download?id={id}&type=pdf
   */
  private static async extractCqvip(url: string, controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. PDF download link
      '  var links=document.querySelectorAll("a[href*=Download],a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf("Download")>=0||href.indexOf(".pdf")>=0)' +
      '      return href.startsWith("http")?href:"http://qikan.cqvip.com"+(href.startsWith("/")?"":"/")+href;' +
      '  }' +
      // 3. Construct from URL id parameter
      '  var loc=location.href;' +
      '  var m=loc.match(/[?&]id=([^&]+)/);' +
      '  if(m)return "http://qikan.cqvip.com/Qikan/Article/Download?id="+m[1]+"&type=pdf";' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'CQVIP')
  }

  /**
   * PubMed/PMC: Extract PDF URL from PMC article page.
   * PMC articles have citation_pdf_url or direct PDF links.
   */
  private static async extractPubmed(controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url (PMC pages have this)
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. PDF link on page
      '  var links=document.querySelectorAll("a[href*=\\.pdf],a[href*=pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0||href.indexOf("/pdf/")>=0)return href;' +
      '  }' +
      // 3. PMC format: /articles/PMC123456/ → /articles/PMC123456/pdf/
      '  var loc=location.href;' +
      '  var m=loc.match(/\\/articles\\/PMC(\\d+)/);' +
      '  if(m)return "https://www.ncbi.nlm.nih.gov/pmc/articles/PMC"+m[1]+"/pdf/";' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'PubMed')
  }

  /**
   * Generic fallback: citation_pdf_url → HighWire URL replacement → PDF link search → URL pattern construction
   */
  private static async extractGeneric(controller: webview.WebviewController): Promise<string> {
    const script: string =
      '(function(){' +
      // 1. citation_pdf_url (most reliable)
      '  var cpm=document.querySelector("meta[name=citation_pdf_url]");' +
      '  if(cpm&&cpm.content)return cpm.content;' +
      // 2. dc.identifier pointing to PDF
      '  var dcPdf=document.querySelector("meta[name=dc.identifier][content*=pdf]");' +
      '  if(dcPdf&&dcPdf.content)return dcPdf.content;' +
      // 3. HighWire .full. → .pdf. URL replacement pattern
      '  var loc=location.href;' +
      '  var isHighWire=document.querySelector(".highwire-article-citation")||document.querySelector("meta[name=citation_publisher][content*=HighWire]");' +
      '  if(isHighWire&&loc.indexOf(".full.")>=0){' +
      '    return loc.replace(".full.",".pdf.").replace(/[?#].*$/,"");' +
      '  }' +
      // 4. HighWire /content/ URL → /content/ .pdf. pattern
      '  if(isHighWire&&loc.indexOf("/content/")>=0&&loc.indexOf(".pdf")<0){' +
      '    return loc.replace(/[?#].*$/,"")+".full.pdf";' +
      '  }' +
      // 5. data-track-action="download pdf" link (common on HighWire sites)
      '  var trackPdf=document.querySelector("a[data-track-action=\\"download pdf\\"]");' +
      '  if(trackPdf){' +
      '    var th=trackPdf.getAttribute("href")||"";' +
      '    if(th)return th;' +
      '  }' +
      // 6. Links with .pdf in href
      '  var links=document.querySelectorAll("a[href*=\\.pdf]");' +
      '  for(var i=0;i<links.length;i++){' +
      '    var href=links[i].getAttribute("href")||"";' +
      '    if(href.indexOf(".pdf")>=0)return href;' +
      '  }' +
      // 7. Links with /pdf/ in href
      '  var pdfLinks=document.querySelectorAll("a[href*=\\"/pdf/\\"]");' +
      '  for(var j=0;j<pdfLinks.length;j++){' +
      '    var ph=pdfLinks[j].getAttribute("href")||"";' +
      '    if(ph.indexOf("/pdf/")>=0)return ph;' +
      '  }' +
      '  return "";' +
      '})()'
    return PdfUrlExtractor.runScript(script, controller, 'Generic')
  }

  private static async runScript(script: string, controller: webview.WebviewController,
    siteName: string): Promise<string> {
    try {
      // runJavaScript may hang if the page has JS errors; we add logging for diagnostics
      const rawResult: string = await controller.runJavaScript(script)
      // runJavaScript may return "null" when the JS function returns null or undefined.
      // Normalize: treat "null" and "undefined" strings as empty.
      let result: string = (rawResult === 'null' || rawResult === 'undefined') ? '' : rawResult
      // runJavaScript serializes JS string return values with surrounding quotes.
      // E.g. JS returns 'https://example.com/paper.pdf' → rawResult is '"https://example.com/paper.pdf"'
      // Strip leading/trailing double quotes if present.
      if (result.length >= 2 && result.charAt(0) === '"' && result.charAt(result.length - 1) === '"') {
        result = result.substring(1, result.length - 1)
      }
      // Also strip single-quote wrapping (less common but possible)
      if (result.length >= 2 && result.charAt(0) === '\'' && result.charAt(result.length - 1) === '\'') {
        result = result.substring(1, result.length - 1)
      }
      if (result.length === 0) {
        hilog.info(DOMAIN, TAG, `extractFromCurrentPage[${siteName}]: result=(empty)`)
      } else {
        hilog.info(DOMAIN, TAG, `extractFromCurrentPage[${siteName}]: result=${result}`)
      }
      // Resolve relative URLs
      if (result.length > 0 && result.indexOf('http://') !== 0 && result.indexOf('https://') !== 0) {
        if (result.charAt(0) === '/') {
          // Try to determine the base URL from the current page
          try {
            const rawOrigin: string = await controller.runJavaScript('location.origin')
            // runJavaScript wraps JS string return values in double quotes
            let origin: string = rawOrigin
            if (origin.length >= 2 && origin.charAt(0) === '"' && origin.charAt(origin.length - 1) === '"') {
              origin = origin.substring(1, origin.length - 1)
            }
            return origin + result
          } catch (_e) {
            hilog.warn(DOMAIN, TAG, `extractFromCurrentPage[${siteName}]: failed to resolve relative URL, returning as-is`)
            return result
          }
        }
      }
      return result
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `extractFromCurrentPage[${siteName}] script execution failed: ${errMsg}`)
      // Log script length for diagnostics — very long scripts may timeout
      hilog.info(DOMAIN, TAG, `extractFromCurrentPage[${siteName}] script length: ${script.length} chars`)
      return ''
    }
  }
}
