import { describe, expect, it } from '@ohos/hypium'
import { CitationTestRunner } from './CitationTestRunner'
import { LiteratureItem } from '../main/ets/model/LiteratureItem'
import { CitationService } from '../main/ets/services/CitationService'

export default function citationServiceTest() {
  describe('citationServiceTest', () => {
    it('imported book sections keep chapter types in all exports', 0, () => {
      const chapter: LiteratureItem = new LiteratureItem()
      chapter.itemType = 'bookChapter'
      chapter.title = 'Algorithms'
      chapter.author = 'Alice Smith'
      chapter.year = 2023
      chapter.publication = 'Computer Science'
      const section: LiteratureItem = chapter.clone()
      section.itemType = 'bookSection'
      for (let i: number = 0; i < 22; i++) {
        expect(CitationService.formatArticles([section], i))
          .assertEqual(CitationService.formatArticles([chapter], i))
      }
      expect(CitationService.toRis(section).includes('TY  - CHAP')).assertTrue()
      expect(CitationService.toBibtex(section).startsWith('@incollection')).assertTrue()
    })

    it('online patent and journal locators survive missing volume and pages', 0, () => {
      const paper: LiteratureItem = new LiteratureItem()
      paper.title = 'Sample'
      paper.year = 2024
      paper.publication = 'Test Journal'
      paper.link = 'https://example.org/paper'
      expect(CitationService.toGbtAuthorDate(paper)).assertEqual('2024. Sample[J/OL]. Test Journal. ' + paper.link + '.')
      expect(CitationService.toAmaSingle(paper).includes(';.')).assertFalse()
      expect(CitationService.toPlainTextSingle(paper).includes(',.')).assertFalse()
      paper.itemType = 'patent'
      paper.publication = 'US12345'
      expect(CitationService.toGbt7714(paper)).assertEqual('Sample: US12345[P/OL]. 2024. ' + paper.link + '.')
    })

    it('missing years and punctuated journals keep a single terminator', 0, () => {
      const chapter: LiteratureItem = new LiteratureItem()
      chapter.itemType = 'bookSection'
      chapter.title = 'Chapter'
      chapter.publication = 'Handbook'
      chapter.publisher = 'MIT Press'
      expect(CitationService.formatSingle(chapter, 18, 0)).assertEqual('1. "Chapter", Handbook, (MIT Press).')
      const journal: LiteratureItem = new LiteratureItem()
      journal.title = 'Test'
      journal.publication = 'Phys. Rev.'
      journal.year = 2023
      journal.doi = '10.1000/test'
      expect(CitationService.formatSingle(journal, 21, 0)).assertEqual('2023. Test[J]. Phys. Rev. DOI:10.1000/test.')
    })

    it('all_formatters_valid_output', 0, () => {
      // Runs every citation format × 20 sample items (journal/book/thesis/webpage/
      // patent/special chars/missing fields) plus in-text citation checks.
      const failures: number = CitationTestRunner.runAll()
      expect(failures).assertEqual(0)
    })

    it('AMA reports retain institution and year in single and numbered exports', 0, () => {
      const report: LiteratureItem = new LiteratureItem()
      report.itemType = 'report'
      report.author = 'Researcher, Jane'
      report.title = 'Technical report on AI safety'
      report.publisher = 'NIST'
      report.year = 2023
      const expected: string = 'Researcher J. Technical report on AI safety. NIST; 2023.'
      expect(CitationService.toAmaSingle(report)).assertEqual(expected)
      const linked: LiteratureItem = report.clone()
      linked.publisher = ''
      linked.publication = 'NIST'
      linked.link = 'https://example.org/report'
      expect(CitationService.formatArticles([report, linked], 19))
        .assertEqual('1. ' + expected + '\n\n2. ' + expected + ' ' + linked.link)
      linked.doi = '10.1234/report'
      expect(CitationService.toAmaSingle(linked)).assertEqual(expected + ' doi:10.1234/report')
    })

    it('AMA reports handle absent institution or year without dangling punctuation', 0, () => {
      const report: LiteratureItem = new LiteratureItem()
      report.itemType = 'report'
      report.title = 'Annual report'
      report.year = 2023
      expect(CitationService.toAmaSingle(report)).assertEqual('Annual report. 2023.')
      report.year = 0
      report.publisher = 'NIST'
      expect(CitationService.toAmaSingle(report)).assertEqual('Annual report. NIST.')
      report.publisher = ''
      expect(CitationService.toAmaSingle(report)).assertEqual('Annual report.')
    })

    it('punctuated titles retain one terminal mark', 0, () => {
      const journal: LiteratureItem = new LiteratureItem()
      journal.title = 'Does it work?'
      expect(CitationService.formatSingle(journal, 1, 0)).assertEqual('(n.d.). Does it work?')
      expect(CitationService.formatSingle(journal, 2, 0)).assertEqual('"Does it work?"')
      journal.title = 'Study.'
      expect(CitationService.formatSingle(journal, 5, 0)).assertEqual('Study.')
      expect(CitationService.formatSingle(journal, 17, 0)).assertEqual('1. Study.')
    })

    it('issue and pages without a journal have no leading delimiter', 0, () => {
      const journal: LiteratureItem = new LiteratureItem()
      journal.title = 'Study'
      journal.issue = '3'
      journal.pages = '10-14'
      expect(CitationService.formatSingle(journal, 3, 0)).assertEqual('"Study." no. 3: 10-14.')
      expect(CitationService.formatSingle(journal, 5, 0)).assertEqual('Study. (3):10-14.')
      expect(CitationService.formatSingle(journal, 20, 0)).assertEqual('1. "Study," no. 3: 10-14.')
    })

    it('book titles, chapter pages and missing thesis institutions retain clean punctuation', 0, () => {
      const work: LiteratureItem = new LiteratureItem()
      work.title = 'Does it work?'
      work.itemType = 'book'
      work.year = 2020
      expect(CitationService.formatSingle(work, 18, 0)).assertEqual('1. Does it work? (2020).')
      expect(CitationService.formatSingle(work, 20, 0)).assertEqual('1. Does it work? (2020).')
      work.itemType = 'thesis'
      expect(CitationService.formatSingle(work, 1, 0)).assertEqual('(2020). Does it work? [Doctoral dissertation].')
      work.itemType = 'bookSection'
      work.publication = 'Handbook Vol.'
      work.pages = '10-14'
      expect(CitationService.formatSingle(work, 5, 0)).assertEqual('Does it work? In: Handbook Vol. p. 10-14. 2020.')
    })

    it('AMA omits an absent year separator and Chicago quotes a chapter once', 0, () => {
      const work: LiteratureItem = new LiteratureItem()
      work.itemType = 'bookSection'
      work.title = 'Study'
      work.publisher = 'Press Inc.  '
      work.publication = 'Book'
      expect(CitationService.formatSingle(work, 19, 0)).assertEqual('1. Study. In: Book. Press Inc.')
      work.year = 2020
      expect(CitationService.formatSingle(work, 19, 0)).assertEqual('1. Study. In: Book. Press Inc.; 2020.')
      expect(CitationService.formatSingle(work, 20, 0)).assertEqual('1. "Study," In Book, (Press Inc., 2020).')
    })

    it('publisher abbreviations have a single sentence ending with or without year', 0, () => {
      const book: LiteratureItem = new LiteratureItem()
      book.itemType = 'book'
      book.title = 'Study'
      book.publisher = 'Press Inc.'
      book.year = 2020
      expect(CitationService.toApa(book)).assertEqual('(2020). Study. Press Inc.')
      book.year = 0
      const formats: number[] = [1, 2, 3, 4, 6, 7]
      for (let i: number = 0; i < formats.length; i++) {
        const text: string = CitationService.formatSingle(book, formats[i], 0)
        expect(text.endsWith('Press Inc.')).assertTrue()
      }
    })

    it('book checks reject missing publisher, wrong year and quoted book titles', 0, () => {
      const book: LiteratureItem = new LiteratureItem()
      book.itemType = 'book'
      book.title = 'Algorithms'
      book.publisher = 'MIT Press'
      book.year = 2022
      expect(CitationTestRunner.validate('Algorithms (2022).', 17, book).length).assertEqual(1)
      expect(CitationTestRunner.validate('Algorithms (MIT Press, 2021).', 18, book).length).assertEqual(1)
      const quoted: string = '"Algorithms" (MIT Press, 2022).'
      expect(CitationTestRunner.validate(quoted, 18, book).length).assertEqual(1)
      expect(CitationTestRunner.validate(quoted, 20, book).length).assertEqual(1)
      book.itemType = 'bookChapter'
      const unquoted: string = 'Algorithms (MIT Press, 2022).'
      expect(CitationTestRunner.validate(unquoted, 18, book).length).assertEqual(1)
      expect(CitationTestRunner.validate(unquoted, 20, book).length).assertEqual(1)
    })

    it('GB/T distinguishes journal URL from DOI alone and rejects wrong type markers', 0, () => {
      const journal: LiteratureItem = new LiteratureItem()
      journal.title = 'Paper'
      journal.doi = '10.1234/paper'
      expect(CitationService.toGbt7714(journal)).assertEqual('Paper[J].')
      journal.link = 'https://example.org/article'
      expect(CitationService.toGbt7714(journal)).assertEqual('Paper[J/OL]. https://example.org/article.')
      expect(CitationTestRunner.validate('Paper[J].', 8, journal).length).assertEqual(1)
      expect(CitationTestRunner.validate('Paper[M/OL].', 8, journal).length).assertEqual(1)
    })
  })
}
