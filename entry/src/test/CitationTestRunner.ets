/**
 * CitationTestRunner — Developer test runner for verifying citation output.
 *
 * Contains sample LiteratureItem objects covering various scenarios and
 * validates that each formatter produces correct output.
 *
 * Call CitationTestRunner.runAll() from a test to execute; returns the
 * number of failed assertions (0 = all formatters passed).
 */
import { LiteratureItem } from '../main/ets/model/LiteratureItem'
import { CitationService } from '../main/ets/services/CitationService'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'CitationTest'

export class CitationTestRunner {

  static runAll(): number {
    hilog.info(DOMAIN, TAG, '═══════════════════════════════════════════')
    hilog.info(DOMAIN, TAG, '  Citation Test Runner — Starting...')
    hilog.info(DOMAIN, TAG, '═══════════════════════════════════════════')

    const samples: Array<LiteratureItem> = CitationTestRunner.createSamples()
    let passCount: number = 0
    let failCount: number = 0

    for (let i: number = 0; i < samples.length; i++) {
      const item: LiteratureItem = samples[i]
      hilog.info(DOMAIN, TAG, `--- Sample ${i + 1}: ${item.itemType} | "${item.title}" | author="${item.author}" ---`)

      const formats: string[] = [
        'BibTeX', 'APA', 'MLA', 'Chicago', 'Harvard',
        'Vancouver', 'IEEE', 'ACS', 'GB/T', 'RIS', 'EndNoteXML',
        'CSL JSON', 'Refer', 'RefWorks', 'MODS', 'COinS', 'PlainText',
        'Nature', 'AIP', 'AMA', 'ChicagoNotes', 'GBTAuthorDate'
      ]
      const formatters: Array<(a: LiteratureItem, useAbbrev?: boolean) => string> = [
        CitationService.toBibtex, CitationService.toApa, CitationService.toMla,
        CitationService.toChicago, CitationService.toHarvard, CitationService.toVancouver,
        CitationService.toIeee, CitationService.toAcs, CitationService.toGbt7714,
        CitationService.toRis, CitationService.toEndnoteXml,
        CitationService.toCslJson, CitationService.toRefer, CitationService.toRefWorks,
        CitationService.toMods, CitationService.toCoins, CitationService.toPlainTextSingle,
        CitationService.toNatureSingle, CitationService.toAipSingle, CitationService.toAmaSingle,
        CitationService.toChicagoNotesSingle, CitationService.toGbtAuthorDate
      ]

      for (let f: number = 0; f < formats.length; f++) {
        const output: string = formatters[f](item)
        const errors: string[] = CitationTestRunner.validate(output, f, item)

        if (errors.length === 0) {
          passCount++
          hilog.info(DOMAIN, TAG, `  ✓ ${formats[f]}`)
        } else {
          failCount++
          hilog.error(DOMAIN, TAG, `  ✗ ${formats[f]}: ${errors.join('; ')}`)
        }
        hilog.info(DOMAIN, TAG, `    Output: ${output.substring(0, 200)}`)
      }
    }

    // Batch export test
    hilog.info(DOMAIN, TAG, '--- Batch Export Test ---')
    const batchItems: Array<LiteratureItem> = [samples[0], samples[1], samples[4]] // 3 items
    const batchOutput: string = CitationService.formatArticles(batchItems, 1) // APA
    const batchErrors: string[] = CitationTestRunner.validateBatch(batchOutput, 3)
    if (batchErrors.length === 0) {
      passCount++
      hilog.info(DOMAIN, TAG, '  ✓ Batch APA export')
    } else {
      failCount++
      hilog.error(DOMAIN, TAG, `  ✗ Batch APA export: ${batchErrors.join('; ')}`)
    }

    // In-text citation tests
    hilog.info(DOMAIN, TAG, '--- In-Text Citation Test ---')
    const testArticle: LiteratureItem = samples[0] // English journal article
    const inTextFormats: string[] = [
      'APA', 'MLA', 'Chicago', 'Harvard', 'Vancouver',
      'IEEE', 'ACS', 'GB/T', 'Nature', 'AIP', 'AMA',
      'ChicagoNotes', 'GBTAuthorDate'
    ]
    const inTextIndices: number[] = [1, 2, 3, 4, 5, 6, 7, 8, 17, 18, 19, 20, 21]
    const inTextExpected: string[] = [
      '(Smith, 2024)',           // APA
      '(Smith 421)',             // MLA
      '(Smith 2024)',            // Chicago AD
      '(Smith, 2024)',           // Harvard
      '(1)',                     // Vancouver
      '[1]',                     // IEEE
      '(1)',                     // ACS
      '[1]',                     // GB/T
      '[1]',                     // Nature
      '[1]',                     // AIP
      '[1]',                     // AMA
      '1.',                      // Chicago Notes
      '(SMITH, 2024)',           // GB/T Author-Date
    ]

    for (let f: number = 0; f < inTextFormats.length; f++) {
      const actual: string = CitationService.formatInTextCitation(testArticle, inTextIndices[f], 0)
      const expected: string = inTextExpected[f]
      if (actual === expected) {
        passCount++
        hilog.info(DOMAIN, TAG, `  ✓ In-text ${inTextFormats[f]}: ${actual}`)
      } else {
        failCount++
        hilog.error(DOMAIN, TAG, `  ✗ In-text ${inTextFormats[f]}: expected "${expected}", got "${actual}"`)
      }
    }

    // Multi-item in-text citation test
    const multiInText: string = CitationService.formatInTextCitations([samples[0], samples[1]], 1) // APA
    const multiExpected: string = '(Smith, 2024; Doe & Lee, 2023)' // APA multi
    if (multiInText === multiExpected) {
      passCount++
      hilog.info(DOMAIN, TAG, `  ✓ In-text multi-item APA: ${multiInText}`)
    } else {
      failCount++
      hilog.error(DOMAIN, TAG, `  ✗ In-text multi-item APA: expected "${multiExpected}", got "${multiInText}"`)
    }

    // Numeric multi-item test
    const multiNumeric: string = CitationService.formatInTextCitations([samples[0], samples[1]], 6) // IEEE
    const multiNumericExpected: string = '[1, 2]'
    if (multiNumeric === multiNumericExpected) {
      passCount++
      hilog.info(DOMAIN, TAG, `  ✓ In-text multi-item IEEE: ${multiNumeric}`)
    } else {
      failCount++
      hilog.error(DOMAIN, TAG, `  ✗ In-text multi-item IEEE: expected "${multiNumericExpected}", got "${multiNumeric}"`)
    }

    hilog.info(DOMAIN, TAG, '═══════════════════════════════════════════')
    hilog.info(DOMAIN, TAG, `  Results: ${passCount} passed, ${failCount} failed`)
    hilog.info(DOMAIN, TAG, '═══════════════════════════════════════════')
    return failCount
  }

  /**
   * Validate a single citation output string.
   */
  static validate(output: string, formatIndex: number, item: LiteratureItem): string[] {
    const errors: string[] = []

    // Check for null/undefined/NaN in output
    if (output.indexOf('null') >= 0) {
      errors.push('contains "null"')
    }
    if (output.indexOf('undefined') >= 0) {
      errors.push('contains "undefined"')
    }
    if (output.indexOf('NaN') >= 0) {
      errors.push('contains "NaN"')
    }

    // Check for empty punctuation
    if (output.indexOf(', ,') >= 0) {
      errors.push('double comma ", ,"')
    }
    if (output.indexOf('()') >= 0 && output.indexOf('(n.d.)') < 0 && output.indexOf('(Ph.D.') < 0 && output.indexOf('(dissertation)') < 0) {
      // Empty parentheses (but not "(n.d.)")
      const parenContext: string = output.substring(Math.max(0, output.indexOf('()') - 10), output.indexOf('()') + 10)
      if (parenContext.indexOf('n.d.') < 0 && parenContext.indexOf('Ph.D') < 0) {
        errors.push('empty parentheses "()"')
      }
    }
    if (output.indexOf('vol. ,') >= 0) {
      errors.push('"vol. ,"')
    }
    if (output.indexOf('no. ,') >= 0) {
      errors.push('"no. ,"')
    }
    if (output.indexOf('pp. ,') >= 0) {
      errors.push('"pp. ,"')
    }

    // BibTeX-specific checks
    if (formatIndex === 0) {
      // Check escaping of special chars if title contains them
      if (item.title.indexOf('&') >= 0 && output.indexOf('\\&') < 0) {
        errors.push('BibTeX: & not escaped')
      }
      if (item.title.indexOf('%') >= 0 && output.indexOf('\\%') < 0) {
        errors.push('BibTeX: % not escaped')
      }
      // Check double braces for title
      if (item.title.length > 0 && output.indexOf('{{') < 0) {
        errors.push('BibTeX: title not wrapped in double braces')
      }
      // Check pages double dash
      if (item.pages.indexOf('-') >= 0 && output.indexOf('--') < 0) {
        // Only flag if the pages field actually has a range
        const pagesParts: string[] = item.pages.split('-')
        if (pagesParts.length >= 2 && pagesParts[0].trim().length > 0 && pagesParts[1].trim().length > 0) {
          errors.push('BibTeX: pages not using double dash')
        }
      }
    }

    // A URL changes the carrier marker. A DOI by itself does not.
    if (formatIndex === 8) {
      const codes: Record<string, string> = {
        'journalArticle': 'J', 'book': 'M', 'bookChapter': 'M', 'bookSection': 'M', 'conferencePaper': 'C',
        'thesis': 'D', 'report': 'R', 'standard': 'S', 'patent': 'P', 'webpage': 'EB'
      }
      const online: boolean = item.itemType === 'webpage' || item.link.length > 0
      const marker: string = '[' + codes[item.itemType] + (online ? '/OL]' : ']')
      const patentNumber: string = item.itemType === 'patent' && item.publication.length > 0 ?
        ': ' + item.publication : ''
      if (!output.includes(item.title + patentNumber + marker)) {
        errors.push('GB/T: expected ' + marker + ' after title or patent number')
      }
    }

    // RIS checks
    if (formatIndex === 9) {
      if (output.indexOf('TY  -') < 0) {
        errors.push('RIS: missing TY field')
      }
      if (output.indexOf('ER  -') < 0) {
        errors.push('RIS: missing ER field')
      }
      // Check type is not always JOUR
      if (item.itemType !== 'journalArticle' && output.indexOf('TY  - JOUR') >= 0) {
        errors.push('RIS: incorrect TY for non-journal type')
      }
    }

    // EndNote XML checks
    if (formatIndex === 10) {
      if (output.indexOf('<record>') < 0) {
        errors.push('EndNote XML: missing <record>')
      }
      if (output.indexOf('<ref-type') < 0) {
        errors.push('EndNote XML: missing <ref-type>')
      }
      // Check XML escaping
      if (item.title.indexOf('&') >= 0 && output.indexOf('&amp;') < 0) {
        errors.push('EndNote XML: & not escaped')
      }
      if (item.title.indexOf('<') >= 0 && output.indexOf('&lt;') < 0) {
        errors.push('EndNote XML: < not escaped')
      }
      // Check ref-type is not always Journal Article
      if (item.itemType !== 'journalArticle' && output.indexOf('name="Journal Article"') >= 0) {
        errors.push('EndNote XML: incorrect ref-type for non-journal')
      }
    }

    // CSL JSON checks
    if (formatIndex === 11) {
      if (output.indexOf('"type"') < 0) {
        errors.push('CSL JSON: missing type field')
      }
      if (output.indexOf('"id"') < 0) {
        errors.push('CSL JSON: missing id field')
      }
      if (item.author.length > 0 && output.indexOf('"author"') < 0) {
        errors.push('CSL JSON: missing author field')
      }
      if (item.itemType !== 'journalArticle' && output.indexOf('"article-journal"') >= 0) {
        errors.push('CSL JSON: incorrect type for non-journal')
      }
    }

    // Refer/BibIX checks
    if (formatIndex === 12) {
      if (output.indexOf('%0') < 0) {
        errors.push('Refer: missing %0 type tag')
      }
      if (item.author.length > 0 && output.indexOf('%A') < 0) {
        errors.push('Refer: missing %A author tag')
      }
      if (item.title.length > 0 && output.indexOf('%T') < 0) {
        errors.push('Refer: missing %T title tag')
      }
    }

    // RefWorks checks
    if (formatIndex === 13) {
      if (output.indexOf('RT ') < 0) {
        errors.push('RefWorks: missing RT tag')
      }
      if (output.indexOf('SR Electronic(1)') < 0) {
        errors.push('RefWorks: missing SR tag')
      }
      if (item.author.length > 0 && output.indexOf('A1') < 0) {
        errors.push('RefWorks: missing A1 author tag')
      }
    }

    // MODS XML checks
    if (formatIndex === 14) {
      if (output.indexOf('<mods') < 0) {
        errors.push('MODS: missing <mods> root')
      }
      if (output.indexOf('version="3.7"') < 0) {
        errors.push('MODS: missing version attribute')
      }
      if (item.title.length > 0 && output.indexOf('<titleInfo>') < 0) {
        errors.push('MODS: missing <titleInfo>')
      }
    }

    // COinS checks
    if (formatIndex === 15) {
      if (output.indexOf('Z3988') < 0) {
        errors.push('COinS: missing Z3988 class')
      }
      if (output.indexOf('ctx_ver=Z39.88-2004') < 0) {
        errors.push('COinS: missing ctx_ver')
      }
      if (output.indexOf('rft_val_fmt') < 0) {
        errors.push('COinS: missing rft_val_fmt')
      }
    }

    // Plain Text checks
    if (formatIndex === 16) {
      if (item.author.length > 0 && output.indexOf('undefined') >= 0) {
        errors.push('PlainText: contains undefined in author')
      }
      if (item.year > 0 && output.indexOf(item.year.toString()) < 0) {
        errors.push('PlainText: missing year')
      }
    }

    // Books and chapters include the publisher in the year parentheses.
    // Nature also puts the degree-granting institution there for theses.
    if ((formatIndex === 17 || formatIndex === 18) && item.year > 0) {
      let institution: string = ''
      if (item.itemType === 'book' || item.itemType === 'bookChapter' || item.itemType === 'bookSection') {
        institution = item.publisher
      } else if (formatIndex === 17 && item.itemType === 'thesis') {
        institution = item.publisher.length > 0 ? item.publisher : item.publication
      }
      const suffix: string = '(' + (institution.length > 0 ? institution + ', ' : '') +
        item.year.toString() + ').'
      if (!output.endsWith(suffix)) {
        errors.push((formatIndex === 17 ? 'Nature' : 'AIP') + ': expected ending ' + suffix)
      }
    }

    // Check the entire title so that an embedded quote cannot mask missing delimiters.
    if ((formatIndex === 18 || formatIndex === 20) && item.title.length > 0) {
      const style: string = formatIndex === 18 ? 'AIP' : 'ChicagoNotes'
      if (item.itemType === 'book') {
        if (!output.includes(item.title) || output.includes('"' + item.title)) {
          errors.push(style + ': expected unquoted book title')
        }
      } else {
        const quoted: string = '"' + item.title + (formatIndex === 18 ? '"' : ',"')
        if (!output.includes(quoted)) errors.push(style + ': missing quoted title')
      }
    }

    // AMA checks
    if (formatIndex === 19) {
      if (item.year > 0 && output.indexOf(item.year.toString() + ';') < 0 &&
          output.indexOf(item.year.toString() + '.') < 0) {
        errors.push('AMA: missing year')
      }
    }

    // GB/T Author-Date checks
    if (formatIndex === 21) {
      const typeMarkers: string[] = ['[J]', '[M]', '[C]', '[D]', '[R]', '[S]', '[P]', '[EB/OL]',
        '[J/OL]', '[P/OL]', '[S/OL]']
      if (item.itemType === 'journalArticle' && item.link.length > 0 &&
        (!output.includes('[J/OL]') || !output.includes(item.link))) {
        errors.push('GB/T Author-Date: missing online marker or URL')
      }
      let hasMarker: boolean = false
      for (let i: number = 0; i < typeMarkers.length; i++) {
        if (output.indexOf(typeMarkers[i]) >= 0) {
          hasMarker = true
          break
        }
      }
      if (!hasMarker) {
        errors.push('GB/T Author-Date: missing type marker')
      }
      // Year should come after author, before title
      if (item.year > 0 && item.author.length > 0) {
        const yearPos: number = output.indexOf(item.year.toString())
        if (yearPos < 0) {
          errors.push('GB/T Author-Date: missing year')
        }
      }
    }

    return errors
  }

  /**
   * Validate batch export output.
   */
  private static validateBatch(output: string, expectedCount: number): string[] {
    const errors: string[] = []
    if (output.length === 0) {
      errors.push('empty output')
    }
    // For APA, entries should be separated by double newline
    const entries: string[] = output.split('\n\n')
    if (entries.length < expectedCount) {
      errors.push(`expected ${expectedCount} entries, found ${entries.length}`)
    }
    return errors
  }

  /**
   * Create sample LiteratureItem objects for testing.
   */
  private static createSamples(): Array<LiteratureItem> {
    const samples: Array<LiteratureItem> = []

    // 1. Single-author English journal article
    const s1: LiteratureItem = new LiteratureItem()
    s1.id = 1; s1.itemType = 'journalArticle'
    s1.title = 'Deep learning for natural language processing'; s1.author = 'Smith, John'
    s1.year = 2024; s1.publication = 'Journal of Computational Linguistics'
    s1.volume = '42'; s1.issue = '3'; s1.pages = '421-438'
    s1.doi = '10.1234/jcl.2024.042'; s1.keywords = 'deep learning, NLP, transformers'
    s1.summary = 'A survey of deep learning methods for NLP.'
    samples.push(s1)

    // 2. Two-author English journal article
    const s2: LiteratureItem = new LiteratureItem()
    s2.id = 2; s2.itemType = 'journalArticle'
    s2.title = 'Quantum computing algorithms'; s2.author = 'Doe, Jane and Lee, Robert'
    s2.year = 2023; s2.publication = 'Physical Review A'
    s2.volume = '108'; s2.issue = '2'; s2.pages = '012345'
    s2.doi = '10.1103/physreva.108.012345'
    samples.push(s2)

    // 3. Many-author journal article (8 authors for testing)
    const s3: LiteratureItem = new LiteratureItem()
    s3.id = 3; s3.itemType = 'journalArticle'
    s3.title = 'Large-scale neural network training'
    s3.author = 'Brown, Tom; Mann, Benjamin; Ryder, Nick; Subbiah, Melanie; Kaplan, Jared; Dhariwal, Prafulla; Neelakantan, Arvind; Shyam, Pranav'
    s3.year = 2022; s3.publication = 'Advances in Neural Information Processing Systems'
    s3.volume = '35'; s3.pages = '1-15'
    samples.push(s3)

    // 4. Chinese author Chinese journal article
    const s4: LiteratureItem = new LiteratureItem()
    s4.id = 4; s4.itemType = 'journalArticle'
    s4.title = '基于深度学习的中文文本分类方法研究'; s4.author = '张伟, 李明, 王芳'
    s4.year = 2023; s4.publication = '计算机学报'
    s4.volume = '46'; s4.issue = '5'; s4.pages = '1023-1035'
    samples.push(s4)

    // 5. Book
    const s5: LiteratureItem = new LiteratureItem()
    s5.id = 5; s5.itemType = 'book'
    s5.title = 'Introduction to Algorithms'; s5.author = 'Cormen, Thomas and Leiserson, Charles and Rivest, Ronald and Stein, Clifford'
    s5.year = 2022; s5.publisher = 'MIT Press'
    s5.doi = '10.1234/mitpress.2022'
    samples.push(s5)

    // 6. Book chapter
    const s6: LiteratureItem = new LiteratureItem()
    s6.id = 6; s6.itemType = 'bookChapter'
    s6.title = 'Graph algorithms in practice'; s6.author = 'Johnson, Alice'
    s6.year = 2023; s6.publication = 'Introduction to Algorithms'
    s6.pages = '345-367'; s6.publisher = 'MIT Press'
    samples.push(s6)

    // 7. Conference paper
    const s7: LiteratureItem = new LiteratureItem()
    s7.id = 7; s7.itemType = 'conferencePaper'
    s7.title = 'Attention is all you need'; s7.author = 'Vaswani, Ashish and Shazeer, Noam and Parmar, Niki'
    s7.year = 2017; s7.conference = 'Advances in Neural Information Processing Systems'
    s7.pages = '5998-6008'
    samples.push(s7)

    // 8. Thesis
    const s8: LiteratureItem = new LiteratureItem()
    s8.id = 8; s8.itemType = 'thesis'
    s8.title = 'Efficient methods for large-scale machine learning'; s8.author = 'Wilson, Sarah'
    s8.year = 2021; s8.publisher = 'Stanford University'
    samples.push(s8)

    // 9. Web page
    const s9: LiteratureItem = new LiteratureItem()
    s9.id = 9; s9.itemType = 'webpage'
    s9.title = 'HarmonyOS Developer Documentation'; s9.author = 'Huawei'
    s9.year = 2024; s9.publication = 'HarmonyOS'
    s9.link = 'https://developer.harmonyos.com'
    samples.push(s9)

    // 10. Standard
    const s10: LiteratureItem = new LiteratureItem()
    s10.id = 10; s10.itemType = 'standard'
    s10.title = 'Information technology — Programming languages — C++'
    s10.year = 2020; s10.publication = 'ISO/IEC 14882:2020'
    s10.publisher = 'ISO'
    samples.push(s10)

    // 11. Patent
    const s11: LiteratureItem = new LiteratureItem()
    s11.id = 11; s11.itemType = 'patent'
    s11.title = 'Method for efficient data compression'
    s11.author = 'Chen, Wei'
    s11.year = 2023; s11.publication = 'US12345678'
    samples.push(s11)

    // 12. Article with DOI but no URL
    const s12: LiteratureItem = new LiteratureItem()
    s12.id = 12; s12.itemType = 'journalArticle'
    s12.title = 'DOI-only article'; s12.author = 'Test, Author'
    s12.year = 2024; s12.publication = 'Test Journal'
    s12.doi = '10.1234/test.2024'
    samples.push(s12)

    // 13. Article with URL but no DOI
    const s13: LiteratureItem = new LiteratureItem()
    s13.id = 13; s13.itemType = 'journalArticle'
    s13.title = 'URL-only article'; s13.author = 'Test, Author'
    s13.year = 2024; s13.publication = 'Test Journal'
    s13.link = 'https://example.com/article'
    samples.push(s13)

    // 14. Article with both DOI and URL
    const s14: LiteratureItem = new LiteratureItem()
    s14.id = 14; s14.itemType = 'journalArticle'
    s14.title = 'DOI-and-URL article'; s14.author = 'Test, Author'
    s14.year = 2024; s14.publication = 'Test Journal'
    s14.doi = '10.1234/both.2024'; s14.link = 'https://example.com/both'
    samples.push(s14)

    // 15. No author
    const s15: LiteratureItem = new LiteratureItem()
    s15.id = 15; s15.itemType = 'journalArticle'
    s15.title = 'Authorless article'; s15.author = ''
    s15.year = 2024; s15.publication = 'Test Journal'
    samples.push(s15)

    // 16. No year
    const s16: LiteratureItem = new LiteratureItem()
    s16.id = 16; s16.itemType = 'journalArticle'
    s16.title = 'Yearless article'; s16.author = 'Test, Author'
    s16.year = 0; s16.publication = 'Test Journal'
    samples.push(s16)

    // 17. No issue number
    const s17: LiteratureItem = new LiteratureItem()
    s17.id = 17; s17.itemType = 'journalArticle'
    s17.title = 'No-issue article'; s17.author = 'Test, Author'
    s17.year = 2024; s17.publication = 'Test Journal'; s17.volume = '10'
    samples.push(s17)

    // 18. Article number instead of pages
    const s18: LiteratureItem = new LiteratureItem()
    s18.id = 18; s18.itemType = 'journalArticle'
    s18.title = 'Article number test'; s18.author = 'Test, Author'
    s18.year = 2024; s18.publication = 'Test Journal'; s18.pages = 'e12345'
    samples.push(s18)

    // 19. Title with special characters: &, <, >, ", %
    const s19: LiteratureItem = new LiteratureItem()
    s19.id = 19; s19.itemType = 'journalArticle'
    s19.title = 'Analysis of A&B <C> "D" with 100% accuracy'
    s19.author = 'Special, Chars'; s19.year = 2024
    s19.publication = 'Test Journal'
    samples.push(s19)

    // 20. Report type
    const s20: LiteratureItem = new LiteratureItem()
    s20.id = 20; s20.itemType = 'report'
    s20.title = 'Technical report on AI safety'; s20.author = 'Researcher, Jane'
    s20.year = 2023; s20.publisher = 'NIST'
    samples.push(s20)

    return samples
  }
}
